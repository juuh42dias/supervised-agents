# frozen_string_literal: true

# Experimento: orquestrador agêntico supervisionado usando Ractors em vez de
# Threads como processos de ator. Reutiliza Store (SQLite), LLM (mock/OpenAI),
# Prompts e Tools do runtime principal, mas tem loops de ator próprios porque
# Ractors não compartilham objetos mutáveis nem Procs.
#
# Requisitos/limitações (ver docs/RACTOR_EXPERIMENT.md):
# - Ruby 4.0+ com Ractor::Port (API experimental);
# - sqlite3 >= 2.12 (a 2.10 não é Ractor-safe);
# - interrupções são cooperativas em pontos de checkpoint (sem Ractor#raise).

require_relative "../../../lib/supervised_agents"

module SupervisedAgents
  module RactorExperiment
    Warning[:experimental] = false if Warning.respond_to?(:[]=)

    class Error < StandardError; end
    class EngineError < Error; end
    class BootError < Error; end

    # Handle mantido pelo Ractor pai para se comunicar com um Ractor filho.
    # Contém apenas objetos shareable (Ractor, Ractor::Port, String).
    class EngineHandle
      attr_reader :ractor, :mailbox, :actor_id

      def initialize(ractor:, mailbox:, actor_id:)
        @ractor = ractor
        @mailbox = mailbox
        @actor_id = actor_id
      end

      def send_message(message)
        @mailbox.send(message)
        true
      rescue Ractor::ClosedError, Ractor::Error
        false
      end

      def join_safely
        @ractor.join
        true
      rescue Exception # rubocop:disable Lint/RescueException
        true
      end
    end

    # Cria Ractors de ator e implementa o "boot" comum:
    # - mailbox = Ractor::Port criada dentro do Ractor (só o criador recebe);
    # - thread leitora interna joga mensagens numa Thread::Queue local;
    # - mensagens :interrupt são capturadas pela leitora num flag pendente,
    #   permitindo interrupção cooperativa mesmo durante uma chamada de LLM;
    # - ao terminar, o Ractor acorda a leitora, fecha a mailbox e envia
    #   child_exit para a mailbox do pai (notify).
    module Launcher
      module_function

      def spawn(engine_class, args:, notify:, actor_id:, parent_kind:)
        ready = Ractor::Port.new
        exit_port = Ractor::Port.new
        ractor = Ractor.new(engine_class, args, notify, actor_id, parent_kind, ready) do |klass, engine_args, notify_port, aid, pkind, ready_port|
          RactorExperiment.run_engine(klass, engine_args, notify_port, aid, pkind, ready_port)
        end
        ractor.monitor(exit_port)

        port, message = Ractor.select(ready, exit_port)
        unless port.equal?(ready)
          begin
            ractor.join
          rescue Exception # rubocop:disable Lint/RescueException
            nil
          end
          raise BootError, "Ractor #{actor_id} terminou antes do ready (#{message.inspect})"
        end

        EngineHandle.new(ractor: ractor, mailbox: message, actor_id: actor_id)
      end
    end

    # Executado dentro de cada Ractor de ator. Tudo aqui é local ao Ractor.
    def self.run_engine(klass, args, notify, actor_id, parent_kind, ready_port)
      Thread.current.report_on_exception = false
      mailbox = Ractor::Port.new
      inbox = Thread::Queue.new
      interrupt_state = { pending: nil }
      interrupt_mutex = Mutex.new

      reader = Thread.new do
        loop do
          message = mailbox.receive
          break if message == :__wakeup__

          if message.is_a?(Hash) && message[:type] == :interrupt
            interrupt_mutex.synchronize { interrupt_state[:pending] ||= message }
            inbox << [:interrupt, message]
          else
            inbox << [:message, message]
          end
        end
      rescue Ractor::ClosedError
        nil
      end

      ready_port.send(mailbox)

      reason = { kind: :exception, class: "Unknown", message: "engine não retornou motivo" }
      begin
        context = {
          mailbox: mailbox,
          inbox: inbox,
          interrupt_state: interrupt_state,
          interrupt_mutex: interrupt_mutex,
          actor_id: actor_id
        }
        reason = klass.new(args, context).run
      rescue Exception => e # rubocop:disable Lint/RescueException
        reason = { kind: :exception, class: e.class.name, message: e.message.to_s[0, 500] }
      ensure
        begin
          mailbox.send(:__wakeup__)
          reader.join(0.5)
        rescue StandardError
          nil
        end
        begin
          mailbox.close
        rescue StandardError
          nil
        end
        begin
          notify.send({ type: :child_exit, actor_id: actor_id, parent_kind: parent_kind, reason: reason })
        rescue Ractor::ClosedError, Ractor::Error
          nil
        end
      end
      reason
    end

    # Base dos engines (rodam dentro de um Ractor). Fornece acesso à inbox,
    # checagem cooperativa de interrupção e timers internos.
    class BaseEngine
      def initialize(args, context)
        @args = args
        @mailbox = context[:mailbox]
        @inbox = context[:inbox]
        @interrupt_state = context[:interrupt_state]
        @interrupt_mutex = context[:interrupt_mutex]
        @actor_id = context[:actor_id]
        @store = nil
        @timers = []
      end

      private

      def check_interrupt!
        pending = @interrupt_mutex.synchronize { @interrupt_state[:pending] }
        return unless pending

        raise Signals::Interrupted.new(pending[:signal].to_s)
      end

      def next_message
        loop do
          check_interrupt!
          kind, message = @inbox.pop
          raise Signals::Interrupted.new(message[:signal].to_s) if kind == :interrupt

          check_interrupt!
          return message
        end
      end

      def send_to_self(message)
        @mailbox.send(message)
      rescue Ractor::ClosedError, Ractor::Error
        nil
      end

      def timer_after(delay_ms, message)
        timer = Thread.new do
          Thread.current.report_on_exception = false
          begin
            sleep(delay_ms / 1000.0)
            send_to_self(message)
          rescue StandardError
            nil
          end
        end
        @timers << timer
        timer
      end

      def stop_timers
        @timers.each do |timer|
          timer.kill if timer.alive?
          begin
            timer.join(0.2)
          rescue StandardError
            nil
          end
        end
        @timers.clear
      end

      def describe_reason(reason)
        case reason[:kind]
        when :signal then "Interrupted por sinal #{reason[:signal]}"
        when :exception then "#{reason[:class]}: #{reason[:message]}"
        else "normal"
        end
      end
    end

    # Engine do subagente: espelha Subagent (Thread), mas roda em Ractor.
    class SubagentEngine < BaseEngine
      def run
        boot
        advance
        { kind: :normal, message: "concluído" }
      rescue Signals::Interrupted => e
        { kind: :signal, signal: e.signal, message: e.message }
      rescue Exception => e # rubocop:disable Lint/RescueException
        { kind: :exception, class: e.class.name, message: e.message.to_s[0, 500] }
      ensure
        @store&.close
      end

      private

      def boot
        @store = Store.new(@args[:db_path])
        @run_id = @args[:run_id]
        @agent_id = @args[:agent_id]
        @agent = @store.get_agent(@agent_id) or raise Store::Error, "subagente inexistente: #{@agent_id}"
        @run = @store.get_run(@run_id) or raise Store::Error, "run inexistente: #{@run_id}"
        @context = @store.get_context(@agent_id) or raise Store::Error, "contexto inexistente: #{@agent_id}"

        @config = @run[:config]
        @data = @context[:data]
        @data["messages"] ||= []
        @data["pending"] ||= []
        @step = @context[:step].to_i
        @generation = @agent[:generation].to_i
        @agent_name = @agent[:name]
        @task = @agent[:task]
        @goal = @run[:goal]
        @finished = false
      end

      def advance
        check_interrupt!
        return if @finished

        run = @store.get_run(@run_id)
        if run.nil? || Store.terminal_run?(run[:status]) || Store.terminal_agent?(@agent[:status])
          @finished = true
          return
        end

        process_pending
        return if @finished

        check_interrupt!
        if @step >= max_steps
          fail_permanently!("limite de max_steps (#{max_steps}) atingido no subagente '#{@agent_name}'")
          return
        end
        request_llm
      end

      def process_pending
        until @finished
          item = @data["pending"].first
          break unless item

          case item["name"].to_s
          when "note"
            execute_note(item)
          when "finish"
            execute_finish(item)
          else
            resolve_tool(item, { "ok" => false, "error" => "ferramenta desconhecida ou não permitida: #{item["name"]}" },
                         event_type: "tool_rejected")
          end
        end
      end

      def execute_note(item)
        args = item["arguments"].is_a?(Hash) ? item["arguments"] : {}
        note = args["note"].to_s
        if note.strip.empty?
          resolve_tool(item, { "ok" => false, "error" => "note exige o campo 'note' não vazio" },
                       event_type: "tool_rejected")
        else
          resolve_tool(item, { "ok" => true, "noted" => true },
                       event_type: "tool_executed", extra: { "tool" => "note" })
        end
      end

      def execute_finish(item)
        args = item["arguments"].is_a?(Hash) ? item["arguments"] : {}
        raw = args.key?("result") ? args["result"] : args["answer"]
        result = raw.nil? ? "" : raw.to_s
        if result.strip.empty?
          resolve_tool(item, { "ok" => false, "error" => "finish exige o campo 'result' não vazio" },
                       event_type: "tool_rejected")
          return
        end

        check_interrupt!
        @data["messages"] << {
          "role" => "tool", "tool_call_id" => item["id"].to_s,
          "name" => "finish", "content" => JSON.generate({ "ok" => true, "finished" => true })
        }
        @data["pending"].shift
        complete_with_result(result)
      end

      def resolve_tool(item, payload, event_type:, extra: {})
        check_interrupt!
        @data["messages"] << {
          "role" => "tool", "tool_call_id" => item["id"].to_s,
          "name" => item["name"].to_s, "content" => JSON.generate(payload)
        }
        @data["pending"].shift
        @agent = @store.checkpoint_agent!(
          @agent_id,
          generation: @generation, step: @step, data: @data, status: "running",
          event: {
            "type" => event_type,
            "payload" => {
              "tool" => item["name"].to_s, "generation" => @generation, "step" => @step
            }.merge(extra)
          }
        )
      end

      def request_llm
        check_interrupt!
        requested_step = @step + 1
        @store.add_event(@run_id, @agent_id, "llm_requested", {
          "role" => "subagent", "name" => @agent_name,
          "step" => requested_step, "generation" => @generation
        })
        check_interrupt!

        response = LLM.complete(@data["messages"], llm_opts)
        # Ponto de interrupção cooperativa: um sinal recebido durante a chamada
        # real descarta a resposta em voo e encerra o Ractor sem commitá-la.
        check_interrupt!

        @step += 1
        content = response["content"].to_s
        calls = Array(response["tool_calls"])
        @data["messages"] << { "role" => "assistant", "content" => content, "tool_calls" => calls }

        if calls.empty?
          @data["pending"] = []
          result = content.strip.empty? ? "(subagente concluiu sem texto)" : content
          complete_with_result(result)
        else
          @data["pending"] = calls.map do |call|
            {
              "id" => call["id"].to_s, "name" => call["name"].to_s,
              "arguments" => call["arguments"].is_a?(Hash) ? call["arguments"] : {}
            }
          end
          @agent = @store.checkpoint_agent!(
            @agent_id,
            generation: @generation, step: @step, data: @data, status: "running",
            event: {
              "type" => "llm_responded",
              "payload" => {
                "role" => "subagent", "name" => @agent_name, "step" => @step,
                "generation" => @generation,
                "tool_calls" => @data["pending"].map { |pending| pending["name"] }
              }
            }
          )
          advance
        end
      end

      def complete_with_result(result)
        check_interrupt!
        @data["pending"] = []
        @agent = @store.complete_agent!(
          agent_id: @agent_id, generation: @generation, step: @step, data: @data, result: result
        )
        @finished = true
      end

      def fail_permanently!(error)
        check_interrupt!
        @store.fail_agent!(agent_id: @agent_id, generation: @generation, step: @step, data: @data, error: error)
        @finished = true
      end

      def llm_opts
        @config.merge(
          "role" => "subagent", "agent_name" => @agent_name,
          "generation" => @generation, "step" => @step, "task" => @task, "goal" => @goal
        )
      end

      def max_steps
        (@config["max_steps"] || 12).to_i
      end
    end

    # Engine do agente supervisor: espelha SupervisorAgent (Thread), mas roda
    # em Ractor, cria Ractors de subagente e recebe child_exit pela mailbox.
    class SupervisorEngine < BaseEngine
      def initialize(args, context)
        super
        @workers = {}
        @restarting = {}
        @waiting_for_children = false
        @done = false
        @stopping = false
        @spawn_seq = 0
      end

      def run
        begin
          boot
          unless @done
            advance
            until @done
              message = next_message
              handle_message(message)
            end
          end
          { kind: :normal, message: "concluído" }
        rescue Signals::Interrupted => e
          { kind: :signal, signal: e.signal, message: e.message }
        rescue Exception => e # rubocop:disable Lint/RescueException
          { kind: :exception, class: e.class.name, message: e.message.to_s[0, 500] }
        ensure
          stop_workers!
          stop_timers
          @store&.close
        end
      end

      private

      def boot
        @store = Store.new(@args[:db_path])
        @run_id = @args[:run_id]
        @fresh = @args[:fresh]
        @db_path = @args[:db_path]
        @run = @store.get_run(@run_id) or raise Store::Error, "run inexistente: #{@run_id}"
        @root = @store.get_agent_by_name(@run_id, "supervisor") or raise Store::Error, "agente supervisor ausente: #{@run_id}"

        if Store.terminal_run?(@run[:status]) || Store.terminal_agent?(@root[:status])
          @done = true
          return
        end

        @config = @run[:config]
        @goal = @run[:goal]
        @root = @store.begin_root_attempt!(@root[:id], mode: @fresh ? "initial" : "respawn")
        @context = @store.get_context(@root[:id]) or raise Store::Error, "contexto do supervisor ausente"
        @data = @context[:data]
        @data["messages"] ||= []
        @data["pending"] ||= []
        @step = @context[:step].to_i
      end

      def advance
        return if @done

        check_interrupt!
        run = @store.get_run(@run_id)
        if run.nil? || Store.terminal_run?(run[:status]) || Store.terminal_agent?(@root[:status])
          @done = true
          return
        end

        pending = @data["pending"]
        @waiting_for_children = false
        until pending.empty?
          item = pending.first
          outcome = process_tool(item)
          return if @done

          if outcome == :waiting
            @waiting_for_children = true
            checkpoint_root!("waiting")
            return
          end
        end

        @waiting_for_children = false
        if @step >= max_steps
          fail_run_permanently!("limite de max_steps (#{max_steps}) atingido no agente supervisor")
          return
        end
        request_supervisor_llm
      end

      def process_tool(item)
        case item["name"].to_s
        when "delegate" then process_delegate(item)
        when "finish" then process_finish(item)
        else
          resolve_tool(item, { "ok" => false, "error" => "ferramenta desconhecida ou não permitida: #{item["name"]}" },
                       event_type: "tool_rejected")
        end
      end

      def process_finish(item)
        args = item["arguments"].is_a?(Hash) ? item["arguments"] : {}
        answer = args["answer"].to_s
        if answer.strip.empty?
          return resolve_tool(item, { "ok" => false, "error" => "finish exige o campo 'answer' não vazio" },
                              event_type: "tool_rejected")
        end

        check_interrupt!
        @data["messages"] << {
          "role" => "tool", "tool_call_id" => item["id"].to_s,
          "name" => "finish", "content" => JSON.generate({ "ok" => true, "finished" => true })
        }
        @data["pending"].shift
        finalize_run!(answer)
        :resolved
      end

      def process_delegate(item)
        args = item["arguments"].is_a?(Hash) ? item["arguments"] : {}
        name = Tools.normalize_name(args["name"])
        task = args["task"].to_s.strip

        if name.nil? || task.empty?
          return resolve_tool(item, { "ok" => false, "error" => "delegate exige 'name' (a-z, 0-9, _, -) e 'task' não vazia" },
                              event_type: "tool_rejected")
        end

        check_interrupt!
        agent, created = @store.find_or_create_subagent!(
          run_id: @run_id, parent_id: @root[:id], name: name, task: task,
          system_prompt: Prompts.subagent_system(name), user_prompt: Prompts.subagent_user(task)
        )
        item["agent_id"] = agent[:id]
        item["agent_name"] = agent[:name]

        case agent[:status]
        when "completed"
          resolve_tool(item, { "ok" => true, "agent" => agent[:name], "result" => agent[:result] },
                       event_type: "delegate_resolved",
                       extra: { "subagent" => agent[:name], "from_store" => true })
        when "failed"
          resolve_tool(item, { "ok" => false, "agent" => agent[:name], "error" => agent[:error] },
                       event_type: "delegate_resolved",
                       extra: { "subagent" => agent[:name], "from_store" => true, "ok" => false })
        else
          ensure_subagent_worker(agent, created: created)
          :waiting
        end
      end

      def ensure_subagent_worker(agent, created:)
        return if @workers.key?(agent[:id]) || @restarting.key?(agent[:id])

        check_interrupt!
        mode = created || agent[:status] == "pending" ? "initial" : "respawn"
        attempt = @store.begin_agent_attempt!(agent[:id], mode: mode)
        spawn_subagent(attempt)
      end

      def spawn_subagent(agent)
        check_interrupt!
        @spawn_seq += 1
        actor_id = "subagent:#{agent[:id]}:#{agent[:generation]}:#{@spawn_seq}"
        handle = Launcher.spawn(
          SubagentEngine,
          args: { run_id: @run_id, agent_id: agent[:id], db_path: @db_path },
          notify: @mailbox,
          actor_id: actor_id,
          parent_kind: :supervisor
        )
        @workers[agent[:id]] = { actor_id: actor_id, handle: handle, generation: agent[:generation] }
      end

      def resolve_tool(item, payload, event_type:, extra: {})
        check_interrupt!
        @data["messages"] << {
          "role" => "tool", "tool_call_id" => item["id"].to_s,
          "name" => item["name"].to_s, "content" => JSON.generate(payload)
        }
        @data["pending"].shift
        status = @data["pending"].empty? ? "running" : "waiting"
        event_payload = {
          "tool" => item["name"].to_s, "generation" => @root[:generation],
          "step" => @step, "subagent" => item["agent_name"]
        }.compact.merge(extra)

        checkpoint_root!(status, event: { "type" => event_type, "payload" => event_payload })
        :resolved
      end

      def request_supervisor_llm
        check_interrupt!
        requested_step = @step + 1
        @store.add_event(@run_id, @root[:id], "llm_requested", {
          "role" => "supervisor", "name" => "supervisor",
          "step" => requested_step, "generation" => @root[:generation]
        })
        check_interrupt!

        response = LLM.complete(@data["messages"], llm_opts)
        check_interrupt!

        @step += 1
        content = response["content"].to_s
        calls = Array(response["tool_calls"])
        @data["messages"] << { "role" => "assistant", "content" => content, "tool_calls" => calls }

        if calls.empty?
          @data["pending"] = []
          finalize_run!(content.strip.empty? ? "(supervisor concluiu sem texto)" : content)
        else
          @data["pending"] = calls.map do |call|
            {
              "id" => call["id"].to_s, "name" => call["name"].to_s,
              "arguments" => call["arguments"].is_a?(Hash) ? call["arguments"] : {}
            }
          end
          checkpoint_root!("running", event: {
            "type" => "llm_responded",
            "payload" => {
              "role" => "supervisor", "name" => "supervisor",
              "step" => @step, "generation" => @root[:generation],
              "tool_calls" => @data["pending"].map { |pending| pending["name"] }
            }
          })
          advance
        end
      end

      def checkpoint_root!(status, event: nil)
        check_interrupt!
        @root = @store.checkpoint_agent!(
          @root[:id],
          generation: @root[:generation], step: @step, data: @data, status: status, event: event
        )
      end

      def finalize_run!(answer)
        check_interrupt!
        @stopping = true
        @data["pending"] = []
        @root = @store.complete_run!(
          run_id: @run_id, root_agent_id: @root[:id],
          generation: @root[:generation], step: @step, data: @data, result: answer
        )
        @done = true
      end

      def fail_run_permanently!(error)
        check_interrupt!
        @stopping = true
        @data["pending"] = []
        root_id = @root[:id]
        @root = @store.fail_run!(
          run_id: @run_id, root_agent_id: root_id, generation: @root[:generation],
          step: @step, data: @data, error: error
        )
        @done = true
      end

      # ------------------------------------------------------------------
      # Supervisão dos Ractors subagentes
      # ------------------------------------------------------------------

      def handle_message(message)
        case message[:type]
        when :child_exit
          handle_child_exit(message[:actor_id], message[:reason] || { kind: :exception, message: "sem motivo" })
        when :restart_subagent
          restart_subagent(message[:agent_id])
        when :interrupt_subagents
          handle_interrupt_subagents(message[:signal].to_s)
        when :interrupt
          raise Signals::Interrupted.new(message[:signal].to_s)
        else
          raise EngineError, "mensagem inesperada para supervisor: #{message.inspect}"
        end
      end

      def handle_child_exit(actor_id, reason)
        check_interrupt!
        pair = @workers.find { |_agent_id, entry| entry[:actor_id] == actor_id }
        return unless pair

        agent_id, entry = pair
        @workers.delete(agent_id)
        entry[:handle].join_safely

        agent = @store.get_agent(agent_id)
        return unless agent

        if Store.terminal_agent?(agent[:status])
          advance if @waiting_for_children && !@done
          return
        end
        return if @stopping || (reason[:kind] == :signal && reason[:signal] == "SHUTDOWN")

        check_interrupt!
        reason_text = describe_reason(reason)
        @store.add_event(@run_id, agent_id, "subagent_crashed", {
          "name" => agent[:name], "generation" => agent[:generation],
          "restart_count" => agent[:restart_count], "reason" => reason_text
        })

        next_attempt = agent[:restart_count] + 1
        delay = backoff_ms(next_attempt)
        allowed, _updated = @store.schedule_agent_restart!(
          agent_id, reason: reason_text, max_restarts: max_restarts, backoff_ms: delay
        )
        if allowed
          @restarting[agent_id] = true
          timer_after(delay, { type: :restart_subagent, agent_id: agent_id })
        end

        advance if @waiting_for_children && !@done
      end

      def restart_subagent(agent_id)
        @restarting.delete(agent_id)
        return if @workers.key?(agent_id)

        check_interrupt!
        agent = @store.get_agent(agent_id)
        return unless agent

        if Store.terminal_agent?(agent[:status])
          advance if @waiting_for_children && !@done
          return
        end

        attempt = @store.begin_agent_attempt!(agent_id, mode: "respawn")
        spawn_subagent(attempt)
      end

      def handle_interrupt_subagents(signal)
        check_interrupt!
        @store.add_event(@run_id, @root[:id], "signal_received", {
          "signal" => signal, "target" => "subagents", "generation" => @root[:generation]
        })

        targets = @workers.filter_map do |agent_id, entry|
          agent = @store.get_agent(agent_id)
          next unless agent && Store::ACTIVE_AGENT_STATUSES.include?(agent[:status])

          [agent_id, agent[:name], entry]
        end
        return if targets.empty?

        @store.add_event(@run_id, @root[:id], "signal_interrupt", {
          "signal" => signal, "target" => "subagents",
          "count" => targets.length, "agents" => targets.map { |_id, name, _entry| name }
        })
        targets.each do |_agent_id, _name, entry|
          entry[:handle].send_message({ type: :interrupt, signal: signal })
        end
      end

      # Interrompe Ractors filhos cooperativamente. Não bloqueia esperando a
      # chamada de LLM em voo terminar; eles saem no próximo checkpoint.
      def stop_workers!
        @stopping = true
        @workers.each_value do |entry|
          entry[:handle].send_message({ type: :interrupt, signal: "SHUTDOWN" })
        end
        @workers.clear
        @restarting.clear
      end

      def llm_opts
        @config.merge(
          "role" => "supervisor", "agent_name" => "supervisor",
          "generation" => @root[:generation], "step" => @step, "goal" => @goal
        )
      end

      def max_steps
        (@config["max_steps"] || 12).to_i
      end

      def max_restarts
        (@config["max_restarts"] || 3).to_i
      end

      def backoff_ms(attempt)
        base = (@config["base_backoff_ms"] || 100).to_i
        cap = (@config["max_backoff_ms"] || 2_000).to_i
        exponent = [attempt - 1, 0].max
        [base * (2**exponent), cap].min
      end
    end

    # Runtime experimental: coordena runs na Ractor principal, recebe exits
    # dos Ractors supervisores via Ractor::Port e faz a supervisão de topo.
    class Runtime
      class Error < StandardError; end
      class TimeoutError < Error; end

      attr_reader :db_path

      def initialize(db_path:, config: {})
        Warning[:experimental] = false if Warning.respond_to?(:[]=)
        @db_path = File.expand_path(db_path.to_s)
        @default_config = normalize_config(config, base: SupervisedAgents::Runtime::DEFAULT_CONFIG)
        @store = Store.new(@db_path)
        @mutex = Mutex.new
        @runs = {}
        @top_attempts = Hash.new(0)
        @shutdown_signal = nil
        @stopped = false
        @seq = 0
        @restart_timers = []
        @coord_port = Ractor::Port.new
        @coord_thread = Thread.new { coordinator_loop }
      end

      def start_run(goal, config: {})
        raise ArgumentError, "goal não pode ser vazio" if goal.nil? || goal.to_s.strip.empty?

        effective = normalize_config(config, base: @default_config)
        effective["session_id"] ||= "ses_#{SecureRandom.hex(12)}"
        validate_provider!(effective)

        run = @store.create_run!(
          goal: goal.to_s, config: effective,
          system_prompt: Prompts.supervisor_system, user_prompt: Prompts.supervisor_user(goal.to_s)
        )
        @mutex.synchronize { @top_attempts.delete(run[:id]) }
        start_supervisor(run[:id], fresh: true)
        run[:id]
      end

      def resume(run_id = nil)
        ids = if run_id
                run = @store.get_run(run_id)
                run && !Store.terminal_run?(run[:status]) ? [run_id] : []
              else
                @store.list_pending_run_ids
              end

        started = []
        ids.each do |id|
          run = @store.get_run(id)
          next if run.nil? || Store.terminal_run?(run[:status])
          next if active_run?(id)

          @store.reopen_run!(id, event: { "type" => "run_resumed", "payload" => { "run_id" => id } })
          @mutex.synchronize { @top_attempts.delete(id) }
          started << id if start_supervisor(id, fresh: false)
        end
        started
      end

      def await(run_id, timeout: 120, poll_interval: 0.02)
        deadline = monotonic + timeout.to_f
        loop do
          run = @store.get_run(run_id)
          raise Error, "run inexistente: #{run_id}" if run.nil?
          return run if Store.terminal_run?(run[:status])
          return run if shutdown_requested?

          raise TimeoutError, "timeout (#{timeout}s) aguardando o run #{run_id} (status=#{run[:status]})" if monotonic >= deadline

          sleep(poll_interval)
        end
      end

      def active_run?(run_id)
        @mutex.synchronize do
          entry = @runs[run_id]
          !entry.nil? && !entry[:exited]
        end
      end

      def active_run_ids
        @mutex.synchronize { @runs.reject { |_id, entry| entry[:exited] }.keys }
      end

      def supervisor_handle(run_id)
        @mutex.synchronize { @runs[run_id] && @runs[run_id][:handle] }
      end

      def shutdown_requested?
        @mutex.synchronize { !@shutdown_signal.nil? }
      end

      def shutdown_signal
        @mutex.synchronize { @shutdown_signal }
      end

      # ------------------------------------------------------------------
      # Sinais Unix (mesma interface do Runtime principal; Signals.install!
      # pode ser usado para testar sinais reais em processo)
      # ------------------------------------------------------------------

      def handle_os_signal(signal)
        case signal
        when "SIGUSR1" then interrupt_subagents(signal)
        when "SIGUSR2" then interrupt_supervisors(signal)
        when "SIGTERM", "SIGINT", "SIGHUP" then graceful_shutdown!(signal)
        end
      end

      # SIGUSR1: pede ao SupervisorEngine que interrompa os Ractors subagentes.
      def interrupt_subagents(signal = "SIGUSR1")
        active_entries.each do |entry|
          entry[:handle]&.send_message({ type: :interrupt_subagents, signal: signal })
        end
      end

      # SIGUSR2: interrompe cooperativamente o Ractor supervisor; o coordena-
      # dor (supervisão de topo) o reinicia após backoff.
      def interrupt_supervisors(signal = "SIGUSR2")
        active_entries.each do |entry|
          entry[:handle]&.send_message({ type: :interrupt, signal: signal })
        end
      end

      def graceful_shutdown!(signal = "SIGTERM")
        return if shutdown_requested?

        Store.open(@db_path) { |store| store.interrupt_active_runs!(signal) }
        @mutex.synchronize { @shutdown_signal ||= signal }
      end

      def shutdown(grace: 3.0)
        entries = @mutex.synchronize do
          @stopped = true
          @runs.values.dup
        end
        entries.each { |entry| entry[:handle]&.send_message({ type: :interrupt, signal: "SHUTDOWN" }) }

        deadline = monotonic + grace
        while monotonic < deadline
          break if @mutex.synchronize { @runs.empty? }

          sleep(0.02)
        end

        timers = @mutex.synchronize { @restart_timers.dup }
        timers.each do |timer|
          timer.kill if timer.alive?
          begin
            timer.join(0.2)
          rescue StandardError
            nil
          end
        end

        begin
          @coord_port.send(:__stop__)
        rescue Ractor::ClosedError, Ractor::Error
          nil
        end
        if @coord_thread
          @coord_thread.join(1.0) || @coord_thread.kill
        end
        begin
          @coord_port.close
        rescue StandardError
          nil
        end
        @store.close
        nil
      rescue SQLite3::Exception
        nil
      end

      private

      def coordinator_loop
        store = Store.new(@db_path, migrate: false)
        loop do
          message = @coord_port.receive
          break if message == :__stop__

          handle_supervisor_exit(store, message)
        end
      rescue Ractor::ClosedError, IOError
        nil
      ensure
        store&.close
      end

      def handle_supervisor_exit(store, message)
        return unless message.is_a?(Hash) && message[:type] == :child_exit

        actor_id = message[:actor_id]
        reason = message[:reason] || { kind: :exception, message: "sem motivo" }
        run_id = nil
        entry = nil
        attempt = nil

        @mutex.synchronize do
          pair = @runs.find { |_rid, candidate| candidate[:actor_id] == actor_id }
          return unless pair

          run_id, entry = pair
          entry[:exited] = true
          @runs.delete(run_id)
          return if @stopped || @shutdown_signal
          return if reason[:kind] == :signal && reason[:signal] == "SHUTDOWN"

          @top_attempts[run_id] += 1
          attempt = @top_attempts[run_id]
        end

        entry[:handle]&.join_safely
        run = store.get_run(run_id)
        if run.nil? || Store.terminal_run?(run[:status])
          @mutex.synchronize { @top_attempts.delete(run_id) }
          return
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
          timer = Thread.new do
            Thread.current.report_on_exception = false
            sleep(delay / 1000.0)
            restart_after_crash(run_id)
          end
          @mutex.synchronize { @restart_timers << timer }
        else
          error = "orçamento de reinícios do supervisor de execução esgotado (max_restarts=#{max_restarts}): #{error_text}"
          store.fail_run_system!(run_id, error)
        end
      rescue StandardError => e
        warn "[ractor-runtime] erro na supervisão de topo do run #{run_id}: #{e.class}: #{e.message}"
        nil
      end

      def restart_after_crash(run_id)
        run = Store.open(@db_path, migrate: false) { |store| store.get_run(run_id) }
        return if run.nil? || Store.terminal_run?(run[:status])

        start_supervisor(run_id, fresh: false)
      end

      def start_supervisor(run_id, fresh:)
        entry = nil
        @mutex.synchronize do
          return false if @stopped || @shutdown_signal

          existing = @runs[run_id]
          return false if existing && !existing[:exited]

          @seq += 1
          actor_id = "supervisor:#{run_id}:#{@seq}"
          entry = { actor_id: actor_id, handle: nil, exited: false }
          @runs[run_id] = entry
        end

        handle = Launcher.spawn(
          SupervisorEngine,
          args: { run_id: run_id, fresh: fresh, db_path: @db_path },
          notify: @coord_port,
          actor_id: entry[:actor_id],
          parent_kind: :runtime
        )
        @mutex.synchronize { entry[:handle] = handle if @runs[run_id].equal?(entry) }
        true
      rescue Exception => e # rubocop:disable Lint/RescueException
        @mutex.synchronize { @runs.delete(run_id) if @runs[run_id].equal?(entry) }
        begin
          Store.open(@db_path, migrate: false) do |store|
            store.add_event(run_id, nil, "ractor_spawn_failed", { "error" => "#{e.class}: #{e.message}" })
            store.fail_run_system!(run_id, "falha ao criar Ractor supervisor: #{e.class}: #{e.message}")
          end
        rescue StandardError
          nil
        end
        false
      end

      def active_entries
        @mutex.synchronize { @runs.values.select { |entry| !entry[:exited] && entry[:handle] } }
      end

      def normalize_config(config, base:)
        raw = {}
        (config || {}).each { |key, value| raw[key.to_s] = value }
        raw.delete("api_key")
        requested_capabilities = Array(raw["capabilities"]).map(&:to_s).reject(&:empty?)
        unless requested_capabilities.empty?
          raise ArgumentError, "capabilities ainda não são suportadas no experimento Ractor: #{requested_capabilities.join(", ")}"
        end
        merged = base.merge(raw)
        merged["capabilities"] = []

        SupervisedAgents::Runtime::NUMERIC_KEYS.each do |key|
          merged[key] = begin
            Integer(merged[key])
          rescue ArgumentError, TypeError
            raise ArgumentError, "config inválida para #{key}: #{merged[key].inspect}"
          end
        end

        merged["provider"] = (merged["provider"] || "mock").to_s
        merged["scenario"] = (merged["scenario"] || "demo").to_s
        merged["model"] = (merged["model"] || "gpt-4o-mini").to_s
        merged["base_url"] = merged["base_url"]&.to_s
        merged["session_id"] = merged["session_id"].to_s if merged["session_id"]

        unless LLM::PROVIDERS.include?(merged["provider"])
          raise ArgumentError, "provedor inválido: #{merged["provider"].inspect}"
        end
        raise ArgumentError, "max_restarts deve ser >= 0" if merged["max_restarts"].negative?
        raise ArgumentError, "max_steps deve ser >= 1" if merged["max_steps"] < 1
        raise ArgumentError, "latency_ms deve ser >= 0" if merged["latency_ms"].negative?
        raise ArgumentError, "base_backoff_ms deve ser >= 1" if merged["base_backoff_ms"] < 1
        raise ArgumentError, "max_backoff_ms deve ser >= 1" if merged["max_backoff_ms"] < 1
        raise ArgumentError, "llm_timeout_ms deve ser >= 100" if merged["llm_timeout_ms"] < 100

        merged
      end

      def validate_provider!(config)
        return unless config["provider"] == "openai"

        base_url = config["base_url"] || ENV["OPENAI_BASE_URL"] || LLM::OpenAI::DEFAULT_BASE_URL
        host = URI.parse(base_url.to_s).host
        return unless host == "api.openai.com"
        return unless ENV["OPENAI_API_KEY"].to_s.strip.empty?

        raise ArgumentError, "OPENAI_API_KEY é obrigatória para usar api.openai.com"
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
        case reason[:kind]
        when :signal then "Interrupted por sinal #{reason[:signal]}"
        when :exception then "#{reason[:class]}: #{reason[:message]}"
        else "normal"
        end
      end

      def monotonic
        Process.clock_gettime(Process::CLOCK_MONOTONIC)
      end
    end
  end
end
