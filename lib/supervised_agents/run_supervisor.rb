# frozen_string_literal: true

module SupervisedAgents
  # Supervisor OTP-like de uma execução.
  #
  # Fica acima do SupervisorAgent: se o agente supervisor morrer (exceção ou
  # SIGUSR2), este ator registra o crash, agenda um backoff e faz spawn de um
  # novo SupervisorAgent, que recarrega o contexto do SQLite. O orçamento de
  # reinícios é persistido no agente raiz (restart_count), então sobrevive até
  # a um restart do processo SO.
  class RunSupervisor < Actor
    attr_reader :run_id

    def initialize(runtime:, run_id:, fresh:, database: nil, migrate: true, db_path: nil)
      super(name: "run_sup:#{run_id}", on_exit: method(:run_exited))
      @runtime = runtime
      @run_id = run_id
      @fresh = fresh
      @database = database || db_path || runtime.database || runtime.db_path
      @auto_migrate = migrate
      @store = nil
      @config = {}
      @root_id = nil
      @supervisor_agent = nil
      @restart_pending = false
      @shutdown = false
    end

    # Parada graciosa solicitada pelo Runtime (SIGTERM/SIGINT/SIGHUP).
    def shutdown!
      @shutdown = true
      agent = @supervisor_agent
      agent&.interrupt!(Actor::Stopped.new(:shutdown)) if agent&.alive?
      interrupt!(Actor::Stopped.new(:shutdown)) if alive?
    end

    # Interrupção cooperativa após cancelamento no banco (status "cancelled").
    def cancel!
      @shutdown = true
      agent = @supervisor_agent
      agent&.interrupt!(Actor::Stopped.new(:cancelled)) if agent&.alive?
      interrupt!(Actor::Stopped.new(:cancelled)) if alive?
    end

    # Interrupção cooperativa após pausa no banco (status "halted").
    def halt!
      @shutdown = true
      agent = @supervisor_agent
      agent&.interrupt!(Actor::Stopped.new(:halted)) if agent&.alive?
      interrupt!(Actor::Stopped.new(:halted)) if alive?
    end

    private

    def init_actor(_args)
      @store = Store.new(@database, migrate: @auto_migrate)
      run = @store.get_run(@run_id) or raise Store::Error, "run inexistente: #{@run_id}"
      @config = run[:config]
      root = @store.get_agent_by_name(@run_id, "supervisor") or raise Store::Error, "agente supervisor ausente: #{@run_id}"
      @root_id = root[:id]
      stop(:normal) unless Store.running_run?(run[:status])

      spawn_supervisor_agent(fresh: @fresh)
    end

    def terminate_actor(_reason)
      @shutdown = true
      agent = @supervisor_agent
      if agent&.alive?
        agent.interrupt!(Actor::Stopped.new(:shutdown))
        agent.join(1.5) || agent.thread&.kill
      end
      @store&.close
    rescue StandardError
      nil
    end

    def handle_cast(message)
      unless message.is_a?(Hash)
        raise Error, "mensagem inesperada para RunSupervisor: #{message.inspect}"
      end

      case message[:type]
      when :child_exit
        handle_child_exit(message[:actor], message[:reason])
      when :restart_supervisor
        handle_restart_supervisor
      when :interrupt_subagents
        handle_interrupt_subagents(message[:signal])
      when :interrupt_supervisor
        handle_interrupt_supervisor(message[:signal])
      else
        raise Error, "mensagem inesperada para RunSupervisor: #{message.inspect}"
      end
    end

    def spawn_supervisor_agent(fresh:)
      agent = SupervisorAgent.new(
        run_id: @run_id,
        database: @database,
        migrate: @auto_migrate,
        fresh: fresh,
        on_exit: method(:supervisor_exited)
      )
      @supervisor_agent = agent
      agent.start
    end

    def supervisor_exited(actor, reason)
      cast({ type: :child_exit, actor: actor, reason: reason })
    rescue DeadActor
      nil
    end

    def run_exited(actor, reason)
      @runtime.handle_run_supervisor_exit(@run_id, actor, reason)
    rescue StandardError
      nil
    end

    def handle_child_exit(actor, reason)
      return unless @supervisor_agent.equal?(actor)

      @supervisor_agent = nil
      return if @shutdown

      run = @store.get_run(@run_id)
      # Só reinicia se o run continua "running"; halted/cancelled/terminal
      # encerram o supervisor sem gerar crash nem restart.
      stop(:normal) unless run && Store.running_run?(run[:status])

      if reason == :normal || reason == :shutdown || reason == "shutdown" ||
         reason == :cancelled || reason == :halted
        stop(:normal)
      end

      root = @store.get_agent(@root_id)
      stop(:normal) if root.nil? || Store.terminal_agent?(root[:status])

      reason_text = describe_reason(reason)
      next_attempt = root[:restart_count] + 1
      delay = backoff_ms(next_attempt)

      @store.add_event(@run_id, @root_id, "supervisor_crashed", {
        "generation" => root[:generation],
        "restart_count" => root[:restart_count],
        "reason" => reason_text
      })

      allowed, _updated = @store.schedule_supervisor_restart!(
        @root_id,
        reason: reason_text,
        max_restarts: max_restarts,
        backoff_ms: delay
      )

      if allowed
        @restart_pending = true
        schedule_restart_timer(delay)
      else
        # Store já marcou o run como failed.
        stop(:normal)
      end
    end

    def schedule_restart_timer(delay_ms)
      Thread.new do
        Thread.current.name = "sup_restart"
        sleep(delay_ms / 1000.0)
        begin
          cast({ type: :restart_supervisor })
        rescue DeadActor
          nil
        end
      end
    end

    def handle_restart_supervisor
      return unless @restart_pending

      @restart_pending = false
      return if @shutdown

      run = @store.get_run(@run_id)
      stop(:normal) unless run && Store.running_run?(run[:status])

      spawn_supervisor_agent(fresh: false)
    end

    def handle_interrupt_subagents(signal)
      agent = @supervisor_agent
      return unless agent&.alive?

      agent.cast({ type: :interrupt_subagents, signal: signal })
    rescue DeadActor
      nil
    end

    def handle_interrupt_supervisor(signal)
      @store.add_event(@run_id, @root_id, "signal_received", {
        "signal" => signal, "target" => "supervisor"
      })
      agent = @supervisor_agent
      return unless agent&.alive?

      agent.interrupt!(Signals::Interrupted.new(signal))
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
