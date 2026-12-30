# frozen_string_literal: true

require "securerandom"
require "uri"

module SupervisedAgents
  # Fachada de execução: cria runs, registra supervisores, retoma runs
  # persistidos, aguarda conclusão e traduz sinais Unix em eventos de
  # supervisão.
  #
  # Árvore de atores por execução:
  #
  #   Runtime (supervisão de topo em Ruby)
  #     └── RunSupervisor (Actor)          <- reinicia o SupervisorAgent
  #           └── SupervisorAgent (Actor)  <- agente LLM + supervisor dos subagentes
  #                 ├── Subagent (Actor)   <- "pesquisador"
  #                 └── Subagent (Actor)   <- "redator"
  #
  # O Runtime abre sua própria conexão (SQLite ou PostgreSQL); cada ator abre
  # a sua.
  class Runtime
    class Error < StandardError; end
    class TimeoutError < Error; end

    # Lançada por start_run(on_conflict: :reject) quando já existe um run não
    # terminal com a mesma idempotency_key. O run existente fica em #run.
    class RunAlreadyExists < Error
      attr_reader :run

      def initialize(run)
        @run = run
        super("já existe run ativo com idempotency_key=#{run[:idempotency_key].inspect} (run #{run[:id]}, status=#{run[:status]})")
      end
    end

    ON_CONFLICT_POLICIES = %i[skip reject replace].freeze
    NUMERIC_KEYS = %w[latency_ms max_restarts max_steps base_backoff_ms max_backoff_ms llm_timeout_ms].freeze

    DEFAULT_CONFIG = {
      "provider" => "mock",
      "scenario" => "demo",
      "latency_ms" => 0,
      "model" => "gpt-4o-mini",
      "base_url" => nil,
      "max_restarts" => 3,
      "max_steps" => 12,
      "base_backoff_ms" => 100,
      "max_backoff_ms" => 2_000,
      "llm_timeout_ms" => 120_000,
      "capabilities" => [].freeze
    }.freeze

    attr_reader :database, :db_path

    # Aceita db_path: (compatível com o nome antigo) ou database:, ambos
    # podendo ser caminho SQLite, URL PostgreSQL, hash ou símbolo do ActiveRecord.
    # Sem argumento, usa SupervisedAgents.default_database (config do gem/Rails
    # ou variáveis SUPERVISED_AGENTS_DATABASE_URL / SUPERVISED_AGENTS_DB).
    def initialize(db_path: nil, database: nil, config: {})
      raw_database = database || db_path || SupervisedAgents.default_database
      raise Error, "informe o banco de dados: caminho SQLite ou URL PostgreSQL" if raw_database.nil?

      @database = Database.resolve(raw_database)
      @db_path = @database.sqlite? ? @database.path : @database.to_s
      @auto_migrate = SupervisedAgents.config.auto_migrate
      @default_config = normalize_config(config, base: DEFAULT_CONFIG)
      @store = Store.new(@database, migrate: @auto_migrate)
      @mutex = Mutex.new
      @runs = {}
      @top_restarts = Hash.new(0)
      @shutdown_signal = nil
      @stopped = false
    rescue Database::Error => e
      raise Error, e.message
    end

    def default_config
      @default_config.dup
    end

    # Cria um run e faz spawn do supervisor. Retorna o run_id.
    #
    # idempotency_key + on_conflict (inspirado no unique_by do ajdc):
    # - :skip (default) — se existe run não-terminal com a mesma chave, retorna
    #   o id desse run sem criar/spawnar outro;
    # - :reject — levanta Runtime::RunAlreadyExists (com #run);
    # - :replace — cancela o run existente e cria um novo com a mesma chave.
    def start_run(goal, config: {}, idempotency_key: nil, on_conflict: :skip)
      raise ArgumentError, "goal não pode ser vazio" if goal.nil? || goal.to_s.strip.empty?

      policy = normalize_on_conflict(on_conflict)
      key = normalize_idempotency_key(idempotency_key)
      if key.nil? && policy != :skip
        raise ArgumentError, "on_conflict=#{policy.inspect} exige idempotency_key"
      end

      effective = normalize_config(config, base: @default_config)
      effective["session_id"] ||= "ses_#{SecureRandom.hex(12)}"
      validate_provider!(effective)

      run_id, created = create_run_with_policy(goal.to_s, effective, key, policy)
      if created
        @mutex.synchronize { @top_restarts.delete(run_id) }
        start_run_actor(run_id, fresh: true)
      end
      run_id
    end

    # Pausa um run (status "halted", retomável via resume). Os atores locais
    # são interrompidos e os de outros processos param no próximo checkpoint.
    def halt(run_id, reason: nil)
      run = @store.halt_run!(run_id, reason: reason)
      stop_local_run(run_id, :halted)
      run
    end

    # Cancela um run (status "cancelled", terminal). Os atores locais são
    # interrompidos e os de outros processos param no próximo checkpoint.
    def cancel(run_id, reason: nil)
      run = @store.cancel_run!(run_id, reason: reason)
      stop_local_run(run_id, :cancelled)
      run
    end

    # Remove runs terminais mais antigos que older_than (segundos ou Time).
    def cleanup(older_than:)
      @store.cleanup_terminal_runs!(older_than: older_than)
    end

    # Retoma um run específico ou todos os runs ativos/interrompidos no banco.
    # Retorna a lista de run_ids efetivamente (re)iniciados neste processo.
    def resume(run_id = nil)
      ids = if run_id
              run = @store.get_run(run_id)
              run && Store.live_run?(run[:status]) ? [run_id] : []
            else
              @store.list_pending_run_ids
            end

      started = []
      ids.each do |id|
        run = @store.get_run(id)
        next if run.nil? || !Store.live_run?(run[:status])
        next if active_run?(id)

        @store.reopen_run!(id, event: { "type" => "run_resumed", "payload" => { "run_id" => id } })
        @mutex.synchronize { @top_restarts.delete(id) }
        started << id if start_run_actor(id, fresh: false)
      end
      started
    end

    def await(run_id, timeout: 120, poll_interval: 0.02)
      deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + timeout.to_f
      loop do
        run = @store.get_run(run_id)
        raise Error, "run inexistente: #{run_id}" if run.nil?
        return run if Store.terminal_run?(run[:status])
        return run if shutdown_requested?
        # halted/interrupted: o run parou de avançar; não adianta aguardar.
        return run unless Store.running_run?(run[:status])

        if Process.clock_gettime(Process::CLOCK_MONOTONIC) >= deadline
          raise TimeoutError, "timeout (#{timeout}s) aguardando o run #{run_id} (status=#{run[:status]})"
        end

        sleep(poll_interval)
      end
    end

    def await_all(run_ids, timeout: 120, poll_interval: 0.02)
      deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + timeout.to_f
      results = {}
      run_ids.each do |run_id|
        remaining = deadline - Process.clock_gettime(Process::CLOCK_MONOTONIC)
        raise TimeoutError, "timeout (#{timeout}s) aguardando runs" if remaining <= 0

        results[run_id] = await(run_id, timeout: remaining, poll_interval: poll_interval)
      end
      results
    end

    def active_run?(run_id)
      @mutex.synchronize do
        supervisor = @runs[run_id]
        !supervisor.nil? && supervisor.alive?
      end
    end

    def run_supervisor(run_id)
      @mutex.synchronize { @runs[run_id] }
    end

    def active_run_ids
      @mutex.synchronize { @runs.select { |_id, sup| sup.alive? }.keys }
    end

    def shutdown_requested?
      @mutex.synchronize { !@shutdown_signal.nil? }
    end

    def shutdown_signal
      @mutex.synchronize { @shutdown_signal }
    end

    # ------------------------------------------------------------------
    # Sinais Unix (chamados pelo Signals::Dispatcher)
    # ------------------------------------------------------------------

    def handle_os_signal(signal)
      case signal
      when "SIGUSR1"
        interrupt_subagents(signal)
      when "SIGUSR2"
        interrupt_supervisors(signal)
      when "SIGTERM", "SIGINT", "SIGHUP"
        graceful_shutdown!(signal)
      end
    end

    # SIGUSR1: interrompe os subagentes vivos; o SupervisorAgent percebe a
    # morte de cada ator e faz spawn de uma nova geração a partir do SQLite.
    def interrupt_subagents(signal = "SIGUSR1")
      snapshot_runs.each do |supervisor|
        supervisor.cast({ type: :interrupt_subagents, signal: signal })
      rescue DeadActor
        nil
      end
    end

    # SIGUSR2: interrompe o agente supervisor; o RunSupervisor o reinicia e o
    # novo processo recarrega contexto + subagentes pendentes do SQLite.
    def interrupt_supervisors(signal = "SIGUSR2")
      snapshot_runs.each do |supervisor|
        supervisor.cast({ type: :interrupt_supervisor, signal: signal })
      rescue DeadActor
        nil
      end
    end

    # SIGTERM/SIGINT/SIGHUP: marca runs/agentes ativos como interrupted no
    # SQLite (checkpoint já commitado é preservado) e sinaliza o await para
    # que o CLI encerre os atores e o processo. O próximo `resume` continua.
    def graceful_shutdown!(signal = "SIGTERM")
      return if shutdown_requested?

      Store.open(@database, migrate: @auto_migrate) { |store| store.interrupt_active_runs!(signal) }
      @mutex.synchronize { @shutdown_signal ||= signal }
    end

    # Encerra todos os atores locais e fecha a conexão de banco do Runtime.
    def shutdown
      supervisors = @mutex.synchronize do
        @stopped = true
        @runs.values.dup
      end
      supervisors.each do |supervisor|
        supervisor.shutdown! if supervisor.alive?
      rescue StandardError
        nil
      end
      supervisors.each do |supervisor|
        next unless supervisor.thread

        unless supervisor.join(2.0)
          supervisor.thread.kill
          supervisor.join(0.5)
        end
      end
      @mutex.synchronize { @runs.clear }
      @store.close
      nil
    rescue Store::Error
      nil
    end

    # Callback do RunSupervisor ao terminar. É a supervisão de topo: se o
    # RunSupervisor morrer de forma anormal com o run ainda ativo, agenda um
    # novo RunSupervisor com backoff; se o orçamento acabar, falha o run.
    def handle_run_supervisor_exit(run_id, actor, reason)
      attempt = nil
      @mutex.synchronize do
        current = @runs[run_id]
        return unless current.equal?(actor)

        @runs.delete(run_id)
        return if @stopped || @shutdown_signal
        return if reason == :shutdown || reason == "shutdown"

        @top_restarts[run_id] += 1
        attempt = @top_restarts[run_id]
      end

      Store.open(@database, migrate: @auto_migrate) do |store|
        run = store.get_run(run_id)
        unless run && Store.running_run?(run[:status])
          @mutex.synchronize { @top_restarts.delete(run_id) }
          next
        end

        error_text = describe_reason(reason)
        max_restarts = (run[:config]["max_restarts"] || 3).to_i
        store.add_event(run_id, nil, "run_supervisor_crashed", {
          "reason" => error_text, "attempt" => attempt, "max_restarts" => max_restarts
        })

        if attempt <= max_restarts
          delay = backoff_for(run[:config], attempt)
          store.add_event(run_id, nil, "run_supervisor_restart_scheduled", {
            "attempt" => attempt, "backoff_ms" => delay, "reason" => error_text
          })
          schedule_run_restart(run_id, delay)
        else
          error = "orçamento de reinícios do supervisor de execução esgotado (max_restarts=#{max_restarts}): #{error_text}"
          store.fail_run_system!(run_id, error)
        end
      end
    rescue StandardError => e
      warn "[supervised_agents] falha na supervisão de topo do run #{run_id}: #{e.class}: #{e.message}"
      nil
    end

    private

    def create_run_with_policy(goal, config, key, policy)
      attempts = 0
      loop do
        attempts += 1
        existing = key && @store.find_live_run_by_key(key)
        if existing
          case policy
          when :skip
            return [existing[:id], false]
          when :reject
            raise RunAlreadyExists.new(existing)
          when :replace
            begin
              @store.cancel_run!(existing[:id], reason: "substituído por novo run com idempotency_key=#{key}")
            rescue Store::NotCancellable
              # o run terminou entre a busca e o cancelamento: a chave está livre
            end
            stop_local_run(existing[:id], :cancelled)
          end
        end

        begin
          run = @store.create_run!(
            goal: goal,
            config: config,
            system_prompt: Prompts.supervisor_system(capabilities: config["capabilities"]),
            user_prompt: Prompts.supervisor_user(goal),
            idempotency_key: key
          )
          return [run[:id], true]
        rescue Store::Conflict
          # Corrida entre processos: outro run live com a mesma chave foi
          # inserido primeiro. Reavalia a política (até 3 tentativas).
          raise if key.nil? || attempts >= 3
        end
      end
    end

    def normalize_on_conflict(value)
      policy = value.to_sym
      unless ON_CONFLICT_POLICIES.include?(policy)
        raise ArgumentError,
              "on_conflict inválido: #{value.inspect} (use: #{ON_CONFLICT_POLICIES.join(", ")})"
      end
      policy
    rescue NoMethodError
      raise ArgumentError, "on_conflict inválido: #{value.inspect}"
    end

    def normalize_idempotency_key(key)
      return nil if key.nil?

      value = key.to_s.strip
      value.empty? ? nil : value
    end

    def stop_local_run(run_id, reason)
      supervisor = @mutex.synchronize { @runs[run_id] }
      return unless supervisor

      case reason
      when :cancelled
        supervisor.cancel! if supervisor.respond_to?(:cancel!)
      when :halted
        supervisor.halt! if supervisor.respond_to?(:halt!)
      end
      # Espera os atores locais encerrarem para que resume/await logo em
      # seguida não encontre o supervisor antigo ainda vivo.
      supervisor.join(3.0) if supervisor.respond_to?(:join)
    rescue StandardError
      nil
    end

    def start_run_actor(run_id, fresh:)
      supervisor = nil
      @mutex.synchronize do
        return false if @stopped || @shutdown_signal

        existing = @runs[run_id]
        return false if existing&.alive?

        supervisor = RunSupervisor.new(
          runtime: self, run_id: run_id, fresh: fresh,
          database: @database, migrate: @auto_migrate
        )
        @runs[run_id] = supervisor
      end
      supervisor.start
      true
    end

    def snapshot_runs
      @mutex.synchronize { @runs.values.select(&:alive?) }
    end

    def schedule_run_restart(run_id, delay_ms)
      Thread.new do
        Thread.current.name = "top_restart"
        sleep(delay_ms / 1000.0)
        restart_run_after_crash(run_id)
      end
    end

    def restart_run_after_crash(run_id)
      run = Store.open(@database, migrate: @auto_migrate) { |store| store.get_run(run_id) }
      return if run.nil? || !Store.running_run?(run[:status])

      supervisor = nil
      @mutex.synchronize do
        return if @stopped || @shutdown_signal
        return if @runs[run_id]&.alive?

        supervisor = RunSupervisor.new(
          runtime: self, run_id: run_id, fresh: false,
          database: @database, migrate: @auto_migrate
        )
        @runs[run_id] = supervisor
      end
      supervisor&.start
    rescue StandardError => e
      warn "[supervised_agents] falha ao reiniciar RunSupervisor do run #{run_id}: #{e.class}: #{e.message}"
      nil
    end

    def normalize_config(config, base:)
      raw = {}
      (config || {}).each { |key, value| raw[key.to_s] = value }
      raw.delete("api_key")
      merged = base.merge(raw)

      NUMERIC_KEYS.each do |key|
        value = merged[key]
        merged[key] = begin
          Integer(value)
        rescue ArgumentError, TypeError
          raise ArgumentError, "config inválida para #{key}: #{value.inspect}"
        end
      end

      merged["provider"] = (merged["provider"] || "mock").to_s
      merged["scenario"] = (merged["scenario"] || "demo").to_s
      merged["model"] = (merged["model"] || "gpt-4o-mini").to_s
      merged["base_url"] = merged["base_url"]&.to_s
      merged["session_id"] = merged["session_id"].to_s if merged["session_id"]
      merged["capabilities"] = normalize_capabilities(merged["capabilities"])

      unless LLM::PROVIDERS.include?(merged["provider"])
        raise ArgumentError, "provedor inválido: #{merged["provider"].inspect} (use: #{LLM::PROVIDERS.join(", ")})"
      end
      raise ArgumentError, "max_restarts deve ser >= 0" if merged["max_restarts"].negative?
      raise ArgumentError, "max_steps deve ser >= 1" if merged["max_steps"] < 1
      raise ArgumentError, "latency_ms deve ser >= 0" if merged["latency_ms"].negative?
      raise ArgumentError, "base_backoff_ms deve ser >= 1" if merged["base_backoff_ms"] < 1
      raise ArgumentError, "max_backoff_ms deve ser >= 1" if merged["max_backoff_ms"] < 1
      raise ArgumentError, "llm_timeout_ms deve ser >= 100" if merged["llm_timeout_ms"] < 100

      merged
    end

    def normalize_capabilities(raw)
      list = case raw
             when nil then []
             when String then raw.split(",")
             when Array then raw
             else raise ArgumentError, "capabilities deve ser uma lista de nomes: #{raw.inspect}"
             end
      names = list.map { |name| name.to_s.strip }.reject(&:empty?).uniq
      unknown = names.reject { |name| Tools.capability(name) }
      unless unknown.empty?
        available = Tools.capabilities
        raise ArgumentError,
              "capacidade(s) desconhecida(s): #{unknown.join(", ")} " \
              "(disponíveis: #{available.empty? ? "nenhuma" : available.join(", ")})"
      end
      names
    end

    def validate_provider!(config)
      return unless config["provider"] == "openai"

      base_url = config["base_url"] || ENV["OPENAI_BASE_URL"] || LLM::OpenAI::DEFAULT_BASE_URL
      host = URI.parse(base_url.to_s).host
      return unless host == "api.openai.com"

      return unless ENV["OPENAI_API_KEY"].to_s.strip.empty?

      raise ArgumentError, "OPENAI_API_KEY é obrigatória para usar api.openai.com (ou aponte --base-url para um endpoint local)"
    rescue URI::InvalidURIError
      raise ArgumentError, "base_url inválida: #{base_url.inspect}"
    end

    def backoff_for(config, attempt)
      base = (config["base_backoff_ms"] || 100).to_i
      cap = (config["max_backoff_ms"] || 2_000).to_i
      exponent = [attempt - 1, 0].max
      [base * (2**exponent), cap].min
    end

    def describe_reason(reason)
      case reason
      when Exception
        "#{reason.class}: #{reason.message}"
      when nil
        "motivo desconhecido"
      else
        reason.to_s
      end
    end
  end
end
