# frozen_string_literal: true

require "json"

module SupervisedAgents
  # Agente supervisor (GenServer-like) de uma execução.
  #
  # Ele é simultaneamente:
  # - um agente LLM que planeja, delega e consolida o resultado final;
  # - o supervisor dos atores subagentes: links lógicos via callback on_exit,
  #   orçamento de reinícios, backoff exponencial e re-spawn a partir do
  #   checkpoint persistido em SQLite.
  #
  # Se este ator morrer, o RunSupervisor (supervisor OTP-like acima dele) o
  # reinicia; o novo processo recarrega contexto, chamadas pendentes e
  # subagentes do SQLite.
  class SupervisorAgent < Actor
    def initialize(run_id:, fresh:, on_exit:, database: nil, migrate: true, db_path: nil)
      super(name: "supervisor:#{run_id}", on_exit: on_exit)
      @run_id = run_id
      @database = database || db_path
      @auto_migrate = migrate
      @fresh = fresh
      @store = nil
      @workers = {}
      @restarting = {}
      @waiting_for_children = false
      @stopping = false
    end

    private

    def init_actor(_args)
      @store = Store.new(@database, migrate: @auto_migrate)
      @run = @store.get_run(@run_id) or raise Store::Error, "run inexistente: #{@run_id}"
      @root = @store.get_agent_by_name(@run_id, "supervisor") or raise Store::Error, "agente supervisor ausente no run #{@run_id}"

      if !Store.running_run?(@run[:status]) || Store.terminal_agent?(@root[:status])
        stop(:normal)
      end

      @config = @run[:config]
      @goal = @run[:goal]
      @root = @store.begin_root_attempt!(@root[:id], mode: @fresh ? "initial" : "respawn")
      @context = @store.get_context(@root[:id]) or raise Store::Error, "contexto do supervisor ausente"
      @data = @context[:data]
      @data["messages"] ||= []
      @data["pending"] ||= []
      @step = @context[:step].to_i

      cast(:advance)
    end

    def handle_cast(message)
      if message == :advance
        advance
        return
      end

      unless message.is_a?(Hash)
        raise Error, "mensagem inesperada para o supervisor: #{message.inspect}"
      end

      case message[:type]
      when :child_exit
        handle_child_exit(message[:actor], message[:reason])
      when :restart_subagent
        restart_subagent(message[:agent_id])
      when :interrupt_subagents
        handle_interrupt_subagents(message[:signal])
      else
        raise Error, "mensagem inesperada para o supervisor: #{message.inspect}"
      end
    end

    def terminate_actor(_reason)
      @stopping = true
      workers = @workers.values.map { |entry| entry[:actor] }
      workers.each do |worker|
        worker.interrupt!(Actor::Stopped.new(:shutdown)) if worker.alive?
      end
      workers.each do |worker|
        next if worker.join(1.0)

        worker.thread&.kill
      end
      @workers.clear
      @store&.close
    rescue StandardError
      nil
    end

    # ------------------------------------------------------------------
    # Loop do agente supervisor
    # ------------------------------------------------------------------

    def advance
      return if @stopping

      ensure_run_running!

      run = @store.get_run(@run_id)
      if run.nil? || Store.terminal_run?(run[:status]) || Store.terminal_agent?(@root[:status])
        stop(:normal)
      end

      pending = @data["pending"]
      @waiting_for_children = false

      until pending.empty?
        item = pending.first
        outcome = process_tool(item)
        if outcome == :waiting
          @waiting_for_children = true
          checkpoint_root!("waiting")
          return
        end
      end

      @waiting_for_children = false

      if @step >= max_steps
        fail_run_permanently!("limite de max_steps (#{max_steps}) atingido no agente supervisor")
      end

      request_supervisor_llm
    end

    def process_tool(item)
      case item["name"].to_s
      when "delegate"
        process_delegate(item)
      when "finish"
        process_finish(item)
      else
        process_capability(item)
      end
    end

    def process_capability(item)
      arguments = item["arguments"].is_a?(Hash) ? item["arguments"] : {}
      outcome = Tools.invoke_capability(
        item["name"], arguments,
        role: "supervisor",
        enabled: @config["capabilities"] || [],
        context: {
          run_id: @run_id, agent_id: @root[:id], agent_name: "supervisor", role: "supervisor",
          generation: @root[:generation], step: @step, config: @config, store: @store
        }
      )
      if outcome.nil?
        return resolve_tool(item, { "ok" => false, "error" => "ferramenta desconhecida ou não permitida: #{item["name"]}" },
                            event_type: "tool_rejected")
      end

      result = outcome[:result]
      resolve_tool(item, result, event_type: "capability_executed", extra: {
        "capability" => outcome[:capability].name,
        "ok" => result["ok"] == true,
        "duration_ms" => outcome[:duration_ms]
      })
    end

    def process_finish(item)
      args = item["arguments"].is_a?(Hash) ? item["arguments"] : {}
      answer = args["answer"].to_s
      if answer.strip.empty?
        return resolve_tool(item, { "ok" => false, "error" => "finish exige o campo 'answer' não vazio" },
                            event_type: "tool_rejected")
      end

      @data["messages"] << {
        "role" => "tool",
        "tool_call_id" => item["id"].to_s,
        "name" => "finish",
        "content" => JSON.generate({ "ok" => true, "finished" => true })
      }
      @data["pending"].shift
      finalize_run!(answer)
    end

    def process_delegate(item)
      args = item["arguments"].is_a?(Hash) ? item["arguments"] : {}
      name = Tools.normalize_name(args["name"])
      task = args["task"].to_s.strip

      if name.nil? || task.empty?
        return resolve_tool(item, { "ok" => false, "error" => "delegate exige 'name' (a-z, 0-9, _, -) e 'task' não vazia" },
                            event_type: "tool_rejected")
      end

      agent, created = @store.find_or_create_subagent!(
        run_id: @run_id,
        parent_id: @root[:id],
        name: name,
        task: task,
        system_prompt: Prompts.subagent_system(name, capabilities: @config["capabilities"] || []),
        user_prompt: Prompts.subagent_user(task)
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
      ensure_run_running!
      return if @workers.key?(agent[:id]) || @restarting.key?(agent[:id])

      # Um subagente existente sem worker vivo é retomado do checkpoint.
      # O modo "pending" (nunca iniciado) não incrementa geração; os demais
      # ganham uma nova geração e carregam o contexto persistido.
      mode = created || agent[:status] == "pending" ? "initial" : "respawn"
      attempt = @store.begin_agent_attempt!(agent[:id], mode: mode)
      spawn_subagent_actor(attempt)
    end

    def resolve_tool(item, payload, event_type:, extra: {})
      @data["messages"] << {
        "role" => "tool",
        "tool_call_id" => item["id"].to_s,
        "name" => item["name"].to_s,
        "content" => JSON.generate(payload)
      }
      @data["pending"].shift
      status = @data["pending"].empty? ? "running" : "waiting"
      event_payload = {
        "tool" => item["name"].to_s,
        "generation" => @root[:generation],
        "step" => @step,
        "subagent" => item["agent_name"]
      }.compact.merge(extra)

      checkpoint_root!(status, event: {
        "type" => event_type,
        "payload" => event_payload
      })
      :resolved
    end

    def request_supervisor_llm
      ensure_run_running!
      requested_step = @step + 1
      @store.add_event(@run_id, @root[:id], "llm_requested", {
        "role" => "supervisor", "name" => "supervisor",
        "step" => requested_step, "generation" => @root[:generation]
      })

      response = LLM.complete(@data["messages"], llm_opts)
      # Cancelado/pausado durante a chamada em voo: descarta a resposta e sai
      # sem sobrescrever o estado persistido.
      ensure_run_running!
      @step += 1

      content = response["content"].to_s
      calls = Array(response["tool_calls"])
      assistant = { "role" => "assistant", "content" => content, "tool_calls" => calls }
      @data["messages"] << assistant

      if calls.empty?
        @data["pending"] = []
        finalize_run!(content.strip.empty? ? "(supervisor concluiu sem texto)" : content)
      else
        @data["pending"] = calls.map do |call|
          {
            "id" => call["id"].to_s,
            "name" => call["name"].to_s,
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
      ensure_run_running!
      @root = @store.checkpoint_agent!(
        @root[:id],
        generation: @root[:generation],
        step: @step,
        data: @data,
        status: status,
        event: event
      )
    end

    def finalize_run!(answer)
      ensure_run_running!
      @stopping = true
      @data["pending"] = []
      @root = @store.complete_run!(
        run_id: @run_id,
        root_agent_id: @root[:id],
        generation: @root[:generation],
        step: @step,
        data: @data,
        result: answer
      )
      stop(:normal)
    end

    def fail_run_permanently!(error)
      ensure_run_running!
      @stopping = true
      @data["pending"] = []
      root_id = @root[:id]
      @root = @store.fail_run!(
        run_id: @run_id,
        root_agent_id: root_id,
        generation: @root[:generation],
        step: @step,
        data: @data,
        error: error
      )
      stop(:normal)
    end

    # ------------------------------------------------------------------
    # Supervisão dos subagentes
    # ------------------------------------------------------------------

    def spawn_subagent_actor(agent)
      ensure_run_running!
      child = Subagent.new(
        run_id: @run_id,
        agent_id: agent[:id],
        database: @database,
        migrate: @auto_migrate,
        on_exit: method(:subagent_exited)
      )
      @workers[agent[:id]] = { actor: child, generation: agent[:generation] }
      child.start
    end

    # Interrompe o ator (Actor::Stop) se o run deixou de estar "running"
    # (halted, cancelled ou terminal). Os atores checam isso nos checkpoints.
    def ensure_run_running!
      run = @store.get_run(@run_id)
      stop(:normal) unless run && Store.running_run?(run[:status])
    end

    # Callback executado na thread do filho ao terminar (normal ou crash).
    def subagent_exited(child, reason)
      cast({ type: :child_exit, actor: child, reason: reason })
    rescue DeadActor
      nil
    end

    def handle_child_exit(actor, reason)
      pair = @workers.find { |_agent_id, entry| entry[:actor].equal?(actor) }
      return unless pair

      agent_id, _entry = pair
      @workers.delete(agent_id)

      agent = @store.get_agent(agent_id)
      return unless agent

      if Store.terminal_agent?(agent[:status])
        advance if @waiting_for_children
        return
      end

      return if @stopping || reason == :shutdown || reason == "shutdown" ||
                reason == :cancelled || reason == :halted

      run = @store.get_run(@run_id)
      stop(:normal) unless run && Store.running_run?(run[:status])

      reason_text = describe_reason(reason)
      @store.add_event(@run_id, agent_id, "subagent_crashed", {
        "name" => agent[:name],
        "generation" => agent[:generation],
        "restart_count" => agent[:restart_count],
        "reason" => reason_text
      })

      next_attempt = agent[:restart_count] + 1
      delay = backoff_ms(next_attempt)
      allowed, _updated = @store.schedule_agent_restart!(
        agent_id,
        reason: reason_text,
        max_restarts: max_restarts,
        backoff_ms: delay
      )

      if allowed
        @restarting[agent_id] = true
        schedule_restart_timer(agent_id, delay)
      end

      advance if @waiting_for_children
    end

    def schedule_restart_timer(agent_id, delay_ms)
      Thread.new do
        Thread.current.name = "restart:#{agent_id}"[0, 15]
        sleep(delay_ms / 1000.0)
        begin
          cast({ type: :restart_subagent, agent_id: agent_id })
        rescue DeadActor
          nil
        end
      end
    end

    def restart_subagent(agent_id)
      @restarting.delete(agent_id)
      ensure_run_running!
      existing = @workers[agent_id]
      return if existing && existing[:actor].alive?

      agent = @store.get_agent(agent_id)
      return unless agent

      if Store.terminal_agent?(agent[:status])
        advance if @waiting_for_children
        return
      end

      attempt = @store.begin_agent_attempt!(agent_id, mode: "respawn")
      spawn_subagent_actor(attempt)
    end

    def handle_interrupt_subagents(signal)
      @store.add_event(@run_id, @root[:id], "signal_received", {
        "signal" => signal, "target" => "subagents", "generation" => @root[:generation]
      })

      targets = @workers.filter_map do |agent_id, entry|
        next unless entry[:actor].alive?

        agent = @store.get_agent(agent_id)
        next unless agent && Store::ACTIVE_AGENT_STATUSES.include?(agent[:status])

        [agent_id, agent[:name], entry[:actor]]
      end

      return if targets.empty?

      @store.add_event(@run_id, @root[:id], "signal_interrupt", {
        "signal" => signal,
        "target" => "subagents",
        "count" => targets.length,
        "agents" => targets.map { |_id, name, _actor| name }
      })

      targets.each do |_agent_id, _name, actor|
        actor.interrupt!(Signals::Interrupted.new(signal))
      end
    end

    # ------------------------------------------------------------------
    # Helpers
    # ------------------------------------------------------------------

    def llm_opts
      @config.merge(
        "role" => "supervisor",
        "agent_name" => "supervisor",
        "generation" => @root[:generation],
        "step" => @step,
        "goal" => @goal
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

    def describe_reason(reason)
      case reason
      when Signals::Interrupted
        "Interrupted por sinal #{reason.signal}"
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
