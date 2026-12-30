# frozen_string_literal: true

require "fileutils"
require "json"
require "optparse"
require "tmpdir"

module SupervisedAgents
  # Interface de linha de comando do orquestrador.
  class CLI
    DEFAULT_GOAL = "Planeje o lançamento de um café gelado para uma cafeteria de bairro."

    def self.run(argv, out: $stdout, err: $stderr, install_signals: true)
      new(out: out, err: err, install_signals: install_signals).run(argv.dup)
    end

    def initialize(out: $stdout, err: $stderr, install_signals: true)
      @out = out
      @err = err
      @install_signals = install_signals
    end

    def run(argv)
      command = argv.shift
      case command
      when "run" then cmd_run(argv)
      when "resume" then cmd_resume(argv)
      when "cancel" then cmd_cancel(argv)
      when "halt" then cmd_halt(argv)
      when "cleanup" then cmd_cleanup(argv)
      when "status" then cmd_status(argv)
      when "inspect" then cmd_inspect(argv)
      when "demo" then cmd_demo(argv)
      when "version", "--version", "-v"
        @out.puts VERSION
        0
      when "help", "--help", "-h", nil
        print_help
        0
      else
        @err.puts "comando desconhecido: #{command.inspect}"
        print_help(@err)
        1
      end
    rescue OptionParser::ParseError, ArgumentError, Store::Error, Runtime::Error, Database::Error, LLM::Error => e
      @err.puts "erro: #{e.message}"
      1
    rescue Runtime::TimeoutError => e
      @err.puts "timeout: #{e.message}"
      1
    rescue StandardError => e
      raise if ENV["SUPERVISED_AGENTS_DEBUG"] == "1"

      @err.puts "erro inesperado: #{e.class}: #{e.message}"
      1
    end

    private

    # ------------------------------------------------------------------
    # run / demo
    # ------------------------------------------------------------------

    def cmd_run(argv)
      options = { db: default_db, timeout: 120.0, json: false, help: false }
      config = {}
      parser = OptionParser.new do |o|
        o.banner = "Uso: supervised-agents run \"OBJETIVO\" [opções]"
        o.on("--db PATH_OU_URL", "--database PATH_OU_URL",
             "Arquivo SQLite ou URL PostgreSQL (default: ./supervised_agents.db ou $SUPERVISED_AGENTS_DB/$SUPERVISED_AGENTS_DATABASE_URL)") do |v|
          options[:db] = v
        end
        o.on("--idempotency-key CHAVE", "--key CHAVE",
             "Chave de idempotência: reutiliza/decide conflito com runs ativos de mesma chave") do |v|
          options[:idempotency_key] = v
        end
        o.on("--on-conflict POLITICA", %w[skip reject replace],
             "skip | reject | replace (default: skip; exige --idempotency-key)") do |v|
          options[:on_conflict] = v.to_sym
        end
        o.on("--provider NOME", "Provedor: mock | openai (default: mock)") { |v| config["provider"] = v }
        o.on("--model NOME", "Modelo (provedor openai; default: gpt-4o-mini)") { |v| config["model"] = v }
        o.on("--base-url URL", "Base URL OpenAI-compatible (default: $OPENAI_BASE_URL ou api.openai.com/v1)") { |v| config["base_url"] = v }
        o.on("--scenario NOME", "Cenário do provedor mock: demo | fault | fast | slow | always_fail | capability") { |v| config["scenario"] = v }
        o.on("--capability NOME", "Ativa uma capacidade registrada (pode repetir; ex.: web_search)") do |v|
          (config["capabilities"] ||= []) << v
        end
        o.on("--latency-ms N", Integer, "Latência simulada por chamada de LLM no mock") { |v| config["latency_ms"] = v }
        o.on("--max-restarts N", Integer, "Orçamento de reinícios por subagente/supervisor (default: 3)") { |v| config["max_restarts"] = v }
        o.on("--max-steps N", Integer, "Limite de passos de LLM por agente (default: 12)") { |v| config["max_steps"] = v }
        o.on("--base-backoff-ms N", Integer, "Backoff inicial em ms (default: 100)") { |v| config["base_backoff_ms"] = v }
        o.on("--max-backoff-ms N", Integer, "Backoff máximo em ms (default: 2000)") { |v| config["max_backoff_ms"] = v }
        o.on("--timeout SEGUNDOS", Float, "Timeout total aguardando o run (default: 120)") { |v| options[:timeout] = v }
        o.on("--json", "Imprime o snapshot final em JSON (stdout limpo)") { options[:json] = true }
        o.on("-h", "--help", "Mostra esta ajuda") { options[:help] = true }
      end
      parser.parse!(argv)
      if options[:help]
        @out.puts parser
        return 0
      end

      goal = argv.join(" ").strip
      raise ArgumentError, "informe o objetivo do run: supervised-agents run \"seu objetivo\"" if goal.empty?

      execute_new_run(
        goal, config, options[:db], options[:timeout], options[:json],
        idempotency_key: options[:idempotency_key], on_conflict: options[:on_conflict] || :skip
      )
    end

    def cmd_demo(argv)
      options = { db: nil, latency_ms: 40, scenario: "demo", timeout: 60.0, help: false }
      parser = OptionParser.new do |o|
        o.banner = "Uso: supervised-agents demo [OBJETIVO] [opções]"
        o.on("--db PATH_OU_URL", "--database PATH_OU_URL",
             "Persiste o banco da demo neste arquivo/URL (default: SQLite temporário removido no fim)") { |v| options[:db] = v }
        o.on("--latency-ms N", Integer, "Latência simulada por chamada de LLM (default: 40)") { |v| options[:latency_ms] = v }
        o.on("--scenario NOME", "Cenário mock (default: demo, com falha simulada no pesquisador)") { |v| options[:scenario] = v }
        o.on("--timeout SEGUNDOS", Float, "Timeout total (default: 60)") { |v| options[:timeout] = v }
        o.on("-h", "--help", "Mostra esta ajuda") { options[:help] = true }
      end
      parser.parse!(argv)
      if options[:help]
        @out.puts parser
        return 0
      end

      goal = argv.join(" ").strip
      goal = DEFAULT_GOAL if goal.empty?
      ephemeral = options[:db].nil?
      temp_dir = ephemeral ? Dir.mktmpdir("supervised-agents-demo-") : nil
      db = options[:db] || File.join(temp_dir, "demo.db")
      database = Database.resolve(db)
      display_db = database.to_s

      @out.puts "supervised-agents demo — Actor Model + GenServer-like + SQLite/PostgreSQL"
      @out.puts "Objetivo: #{goal}"
      scenario_note = %w[demo fault].include?(options[:scenario]) ? " (o subagente 'pesquisador' falha de propósito na geração 1)" : ""
      @out.puts "Cenário: mock/#{options[:scenario]}#{scenario_note}"
      @out.puts "#{database.label}: #{display_db}"
      @out.puts

      config = { "provider" => "mock", "scenario" => options[:scenario], "latency_ms" => options[:latency_ms] }
      code = execute_new_run(goal, config, db, options[:timeout], false)
      @out.puts "\nBanco preservado em: #{display_db}" unless ephemeral
      code
    ensure
      FileUtils.remove_entry(temp_dir) if defined?(temp_dir) && temp_dir && Dir.exist?(temp_dir)
    end

    def execute_new_run(goal, config, db, timeout, json, idempotency_key: nil, on_conflict: :skip)
      with_runtime(db) do |runtime|
        run_id = runtime.start_run(
          goal, config: config, idempotency_key: idempotency_key, on_conflict: on_conflict
        )
        @out.puts "run_id=#{run_id}" unless json
        @out.flush
        runtime.await(run_id, timeout: timeout)

        if runtime.shutdown_requested?
          next report_interrupted(db, [run_id], runtime.shutdown_signal, json: json)
        end

        report_run(db, run_id, json: json)
      end
    end

    # ------------------------------------------------------------------
    # resume
    # ------------------------------------------------------------------

    def cmd_resume(argv)
      options = { db: default_db, timeout: 120.0, json: false, help: false }
      parser = OptionParser.new do |o|
        o.banner = "Uso: supervised-agents resume [RUN_ID] [opções]"
        o.on("--db PATH_OU_URL", "--database PATH_OU_URL", "Arquivo SQLite ou URL PostgreSQL") { |v| options[:db] = v }
        o.on("--timeout SEGUNDOS", Float, "Timeout total aguardando os runs (default: 120)") { |v| options[:timeout] = v }
        o.on("--json", "Imprime os snapshots finais em JSON") { options[:json] = true }
        o.on("-h", "--help", "Mostra esta ajuda") { options[:help] = true }
      end
      parser.parse!(argv)
      if options[:help]
        @out.puts parser
        return 0
      end

      run_id = argv.shift
      with_runtime(options[:db]) do |runtime|
        ids = runtime.resume(run_id)
        if ids.empty?
          if options[:json]
            @out.puts JSON.pretty_generate({ "resumed" => [], "runs" => [] })
          elsif run_id
            @out.puts "Nada a retomar para #{run_id} (run inexistente ou já está em estado terminal)."
          else
            @out.puts "Nenhuma execução pendente."
          end
          next 0
        end

        @out.puts "Retomando: #{ids.join(", ")}" unless options[:json]
        @out.flush

        deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + options[:timeout]
        results = {}
        ids.each do |id|
          remaining = deadline - Process.clock_gettime(Process::CLOCK_MONOTONIC)
          raise Runtime::TimeoutError, "timeout (#{options[:timeout]}s) aguardando runs" if remaining <= 0

          results[id] = runtime.await(id, timeout: remaining)
          break if runtime.shutdown_requested?
        end

        if runtime.shutdown_requested?
          next report_interrupted(options[:db], ids, runtime.shutdown_signal, json: options[:json], precomputed: results)
        end

        if options[:json]
          snapshots = ids.map { |id| Store.open(options[:db]) { |store| store.snapshot(id) } }
          @out.puts JSON.pretty_generate({ "resumed" => ids, "runs" => snapshots })
        else
          ids.each { |id| report_run(options[:db], id, json: false) }
        end
        ids.all? { |id| results[id] && results[id][:status] == "completed" } ? 0 : 1
      end
    end

    # ------------------------------------------------------------------
    # cancel / halt / cleanup
    # ------------------------------------------------------------------

    def cmd_cancel(argv)
      options = { db: default_db, reason: nil, json: false, help: false }
      parser = OptionParser.new do |o|
        o.banner = "Uso: supervised-agents cancel RUN_ID [opções]"
        o.on("--db PATH_OU_URL", "--database PATH_OU_URL", "Arquivo SQLite ou URL PostgreSQL") { |v| options[:db] = v }
        o.on("--reason MOTIVO", "Motivo gravado no evento run_cancelled") { |v| options[:reason] = v }
        o.on("--json", "Saída em JSON") { options[:json] = true }
        o.on("-h", "--help", "Mostra esta ajuda") { options[:help] = true }
      end
      parser.parse!(argv)
      if options[:help]
        @out.puts parser
        return 0
      end

      run_id = argv.shift
      raise ArgumentError, "informe o RUN_ID: supervised-agents cancel RUN_ID" if run_id.nil? || run_id.empty?

      ensure_db_exists!(options[:db])
      run = Store.open(options[:db], migrate: false) do |store|
        store.cancel_run!(run_id, reason: options[:reason])
      end
      if options[:json]
        @out.puts JSON.pretty_generate(run)
      else
        @out.puts "Run #{run[:id]} cancelado (status=#{run[:status]})."
      end
      0
    end

    def cmd_halt(argv)
      options = { db: default_db, reason: nil, json: false, help: false }
      parser = OptionParser.new do |o|
        o.banner = "Uso: supervised-agents halt RUN_ID [opções]"
        o.on("--db PATH_OU_URL", "--database PATH_OU_URL", "Arquivo SQLite ou URL PostgreSQL") { |v| options[:db] = v }
        o.on("--reason MOTIVO", "Motivo gravado no evento run_halted") { |v| options[:reason] = v }
        o.on("--json", "Saída em JSON") { options[:json] = true }
        o.on("-h", "--help", "Mostra esta ajuda") { options[:help] = true }
      end
      parser.parse!(argv)
      if options[:help]
        @out.puts parser
        return 0
      end

      run_id = argv.shift
      raise ArgumentError, "informe o RUN_ID: supervised-agents halt RUN_ID" if run_id.nil? || run_id.empty?

      ensure_db_exists!(options[:db])
      run = Store.open(options[:db], migrate: false) do |store|
        store.halt_run!(run_id, reason: options[:reason])
      end
      if options[:json]
        @out.puts JSON.pretty_generate(run)
      else
        @out.puts "Run #{run[:id]} pausado (status=#{run[:status]}). Para retomar: supervised-agents resume #{run[:id]}"
      end
      0
    end

    def cmd_cleanup(argv)
      options = { db: default_db, days: 14.0, json: false, help: false }
      parser = OptionParser.new do |o|
        o.banner = "Uso: supervised-agents cleanup [opções]"
        o.on("--db PATH_OU_URL", "--database PATH_OU_URL", "Arquivo SQLite ou URL PostgreSQL") { |v| options[:db] = v }
        o.on("--older-than-days N", Float, "Remove runs terminais concluídos há mais de N dias (default: 14)") do |v|
          options[:days] = v
        end
        o.on("--json", "Saída em JSON") { options[:json] = true }
        o.on("-h", "--help", "Mostra esta ajuda") { options[:help] = true }
      end
      parser.parse!(argv)
      if options[:help]
        @out.puts parser
        return 0
      end

      raise ArgumentError, "older-than-days deve ser >= 0" if options[:days].negative?

      ensure_db_exists!(options[:db])
      deleted = Store.open(options[:db], migrate: false) do |store|
        store.cleanup_terminal_runs!(older_than: options[:days] * 86_400)
      end
      if options[:json]
        @out.puts JSON.pretty_generate({ "deleted" => deleted, "older_than_days" => options[:days] })
      else
        @out.puts "Runs terminais removidos: #{deleted}"
      end
      0
    end

    # ------------------------------------------------------------------
    # status / inspect
    # ------------------------------------------------------------------

    def cmd_status(argv)
      options = { db: default_db, json: false, help: false }
      parser = OptionParser.new do |o|
        o.banner = "Uso: supervised-agents status [RUN_ID] [opções]"
        o.on("--db PATH_OU_URL", "--database PATH_OU_URL", "Arquivo SQLite ou URL PostgreSQL") { |v| options[:db] = v }
        o.on("--json", "Saída em JSON") { options[:json] = true }
        o.on("-h", "--help", "Mostra esta ajuda") { options[:help] = true }
      end
      parser.parse!(argv)
      if options[:help]
        @out.puts parser
        return 0
      end

      ensure_db_exists!(options[:db])
      run_id = argv.shift
      Store.open(options[:db], migrate: false) do |store|
        if run_id
          snapshot = store.snapshot(run_id)
          raise Store::Error, "run inexistente: #{run_id}" unless snapshot

          if options[:json]
            @out.puts JSON.pretty_generate(snapshot)
          else
            print_status(snapshot)
          end
        else
          runs = store.list_runs
          if options[:json]
            @out.puts JSON.pretty_generate(runs)
          elsif runs.empty?
            @out.puts "Nenhum run registrado."
          else
            runs.each do |run|
              goal = run[:goal].to_s.gsub(/\s+/, " ")
              goal = "#{goal[0, 70]}…" if goal.length > 70
              @out.puts format("%-22s %-12s %s  %s", run[:id], run[:status], run[:created_at], goal)
            end
          end
        end
      end
      0
    end

    def cmd_inspect(argv)
      options = { db: default_db, json: false, help: false }
      parser = OptionParser.new do |o|
        o.banner = "Uso: supervised-agents inspect RUN_ID [opções]"
        o.on("--db PATH_OU_URL", "--database PATH_OU_URL", "Arquivo SQLite ou URL PostgreSQL") { |v| options[:db] = v }
        o.on("--json", "Saída em JSON (snapshot completo, incluindo contextos e eventos)") { options[:json] = true }
        o.on("-h", "--help", "Mostra esta ajuda") { options[:help] = true }
      end
      parser.parse!(argv)
      if options[:help]
        @out.puts parser
        return 0
      end

      run_id = argv.shift
      raise ArgumentError, "informe o RUN_ID: supervised-agents inspect RUN_ID" if run_id.nil? || run_id.empty?

      ensure_db_exists!(options[:db])
      Store.open(options[:db], migrate: false) do |store|
        snapshot = store.snapshot(run_id)
        raise Store::Error, "run inexistente: #{run_id}" unless snapshot

        if options[:json]
          @out.puts JSON.pretty_generate(snapshot)
        else
          print_inspect(snapshot)
        end
      end
      0
    end

    # ------------------------------------------------------------------
    # Helpers de saída
    # ------------------------------------------------------------------

    def with_runtime(db)
      runtime = Runtime.new(database: db)
      dispatcher = nil
      begin
        dispatcher = Signals.install!(runtime, err: @err) if @install_signals
        yield runtime
      ensure
        begin
          runtime.shutdown
        rescue StandardError
          nil
        end
        dispatcher&.uninstall!
      end
    end

    def report_run(db, run_id, json:)
      snapshot = Store.open(db) { |store| store.snapshot(run_id) }
      raise Store::Error, "run inexistente: #{run_id}" unless snapshot

      if json
        @out.puts JSON.pretty_generate(snapshot)
      else
        print_timeline(snapshot)
        print_outcome(snapshot)
      end
      snapshot[:run][:status] == "completed" ? 0 : 1
    end

    def report_interrupted(db, run_ids, signal, json:, precomputed: {})
      if json
        snapshots = run_ids.map { |id| Store.open(db) { |store| store.snapshot(id) } }.compact
        @out.puts JSON.pretty_generate({
          "resumed" => run_ids,
          "interrupted_by" => signal,
          "runs" => snapshots
        })
      else
        @out.puts
        @out.puts "Execução interrompida por #{signal}. O progresso já commitado está no banco de dados."
        pending = precomputed.select { |_id, run| run[:status] == "interrupted" }.keys
        pending = run_ids if pending.empty?
        pending.each do |id|
          @out.puts "Para continuar: supervised-agents resume #{id} --db #{db}"
        end
      end
      0
    end

    def print_outcome(snapshot)
      run = snapshot[:run]
      @out.puts
      case run[:status]
      when "completed"
        @out.puts "Resultado final:"
        @out.puts run[:result].to_s
        @out.puts
        @out.puts "Subagentes:"
        subagents = snapshot[:agents].reject { |agent| agent[:role] == "supervisor" }
        if subagents.empty?
          @out.puts "  (nenhum)"
        else
          subagents.each do |agent|
            @out.puts "  - #{agent[:name]}: status=#{agent[:status]} geração=#{agent[:generation]} " \
                      "reinícios=#{agent[:restart_count]}"
          end
        end
      when "cancelled"
        @out.puts "Execução cancelada."
      when "halted"
        @out.puts "Execução pausada (halted). Para retomar: supervised-agents resume #{run[:id]}"
      else
        @out.puts "Execução falhou (#{run[:status]}): #{run[:error]}"
      end
    end

    def print_timeline(snapshot)
      names = snapshot[:agents].each_with_object({}) { |agent, acc| acc[agent[:id]] = agent[:name] }
      @out.puts "Linha do tempo (#{snapshot[:events].length} eventos):"
      snapshot[:events].each do |event|
        time = event[:created_at].to_s[11, 12]
        agent_name = event[:agent_id] ? (names[event[:agent_id]] || event[:agent_id]) : "-"
        payload = summarize_payload(event[:payload])
        @out.puts format("  #%03d %s  %-30s %-12s %s", event[:id], time, event[:type], agent_name, payload)
      end
    end

    def print_status(snapshot)
      run = snapshot[:run]
      @out.puts "Run #{run[:id]} — #{run[:status]}"
      @out.puts "  objetivo: #{run[:goal]}"
      @out.puts "  criado: #{run[:created_at]}  atualizado: #{run[:updated_at]}"
      @out.puts "  provedor: #{run[:config]["provider"]}  cenário: #{run[:config]["scenario"]}" \
                "  max_restarts: #{run[:config]["max_restarts"]}" \
                "  capacidades: #{(run[:config]["capabilities"] || []).empty? ? "(nenhuma)" : run[:config]["capabilities"].join(", ")}"
      @out.puts "  resultado: #{run[:result]}" if run[:result]
      @out.puts "  erro: #{run[:error]}" if run[:error]
      @out.puts "Agentes:"
      snapshot[:agents].each do |agent|
        context = agent[:context] || {}
        pending = (context.dig(:data, "pending") || []).map { |item| item["name"] }.join(",")
        @out.puts "  - #{agent[:name]} [#{agent[:role]}] status=#{agent[:status]} " \
                  "geração=#{agent[:generation]} reinícios=#{agent[:restart_count]} " \
                  "passo=#{context[:step]} mensagens=#{(context.dig(:data, "messages") || []).length}" \
                  "#{pending.empty? ? "" : " pendentes=[#{pending}]"}"
        @out.puts "      erro: #{agent[:error]}" if agent[:error]
      end
    end

    def print_inspect(snapshot)
      print_status(snapshot)
      @out.puts
      print_timeline(snapshot)
    end

    def summarize_payload(payload)
      return "-" if payload.nil? || payload.empty?

      compact = payload.dup
      compact["result"] = "#{compact["result"].to_s[0, 80]}…" if compact["result"].is_a?(String) && compact["result"].length > 80
      compact["reason"] = "#{compact["reason"].to_s[0, 100]}…" if compact["reason"].is_a?(String) && compact["reason"].length > 100
      compact["error"] = "#{compact["error"].to_s[0, 100]}…" if compact["error"].is_a?(String) && compact["error"].length > 100
      text = JSON.generate(compact)
      text.length > 190 ? "#{text[0, 187]}…" : text
    end

    def default_db
      raw = ENV["SUPERVISED_AGENTS_DATABASE_URL"] || ENV["SUPERVISED_AGENTS_DB"] || "supervised_agents.db"
      if raw.match?(%r{\A(?:postgres(?:ql)?|sqlite3?):}i)
        raw
      else
        File.expand_path(raw)
      end
    end

    def ensure_db_exists!(db)
      database = Database.resolve(db)
      return unless database.sqlite?
      raise Store::Error, "banco SQLite não encontrado: #{database.path}" unless File.exist?(database.path)
    rescue Database::Error => e
      raise Store::Error, e.message
    end

    def print_help(io = @out)
      io.puts <<~HELP
        supervised-agents #{VERSION} — projeto de estudos/PoC: orquestrador agentico supervisionado (Actor Model + SQLite/PostgreSQL)

        Uso:
          supervised-agents demo [OBJETIVO]        Executa a demo com falha simulada e retomada
          supervised-agents run "OBJETIVO"         Cria e executa um run (mock ou openai)
          supervised-agents resume [RUN_ID]        Retoma runs ativos/interrompidos/pausados
          supervised-agents cancel RUN_ID          Cancela um run (terminal, cooperativo)
          supervised-agents halt RUN_ID            Pausa um run (retomável com resume)
          supervised-agents cleanup                Remove runs terminais antigos
          supervised-agents status [RUN_ID]        Lista runs ou mostra o status de um run
          supervised-agents inspect RUN_ID         Mostra agentes, status e linha do tempo
          supervised-agents version                Mostra a versão
          supervised-agents help                   Mostra esta ajuda

        Banco de dados (--db PATH_OU_URL):
          SQLite:     ./supervised_agents.db, /caminho/state.db, sqlite:///caminho/state.db
          PostgreSQL: postgres://usuario:senha@host:5432/banco (exige a gem pg)
          Também aceita $SUPERVISED_AGENTS_DB ou $SUPERVISED_AGENTS_DATABASE_URL.

        Opções comuns: --db PATH_OU_URL, --json. Use `<comando> --help` para opções específicas.

        Exemplos:
          supervised-agents demo
          supervised-agents run "Criar plano de testes" --scenario fast --latency-ms 0
          supervised-agents run "Pesquisar tema" --provider openai --model gpt-4o-mini
          supervised-agents run "Planejar" --key plano-2026-12 --on-conflict skip
          supervised-agents run "Planejar" --db postgres://localhost/supervised_agents
          supervised-agents resume --db ./supervised_agents.db
          supervised-agents inspect run_abc123 --json

        Sinais Unix (processo em execução):
          kill -USR1 <pid>   interrompe subagentes vivos; o supervisor faz spawn do checkpoint
          kill -USR2 <pid>   interrompe o agente supervisor; o RunSupervisor o reinicia do checkpoint
          kill -TERM <pid>   shutdown gracioso: marca runs como interrupted e encerra; use resume depois
          kill -KILL <pid>   crash abrupto do SO; use resume para retomar do último checkpoint
      HELP
    end
  end
end
