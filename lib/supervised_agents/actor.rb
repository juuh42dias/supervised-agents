# frozen_string_literal: true

module SupervisedAgents
  # Ator GenServer-like: estado privado, mailbox sequencial e callbacks.
  #
  # Cada ator roda em uma thread própria e só altera seu estado ao processar
  # uma mensagem da mailbox. Chamadas externas usam #call (síncrono) ou #cast
  # (assíncrono). Falhas escapam do loop e são registradas em #exit_reason;
  # o pai (supervisor) decide o que fazer no callback on_exit.
  class Actor
    class Error < StandardError; end
    class DeadActor < Error; end
    class CallTimeout < Error; end

    class RemoteError < Error
      attr_reader :original

      def initialize(original)
        @original = original
        super("#{original.class}: #{original.message}")
      end
    end

    # Exceção interna para encerramento solicitado pelo próprio ator.
    class Stop < Exception
      attr_reader :reason

      def initialize(reason = :normal)
        @reason = reason
        super("actor stop: #{reason}")
      end
    end

    # Exceção lançada de fora (ex.: SIGTERM/SIGUSR2, shutdown do runtime).
    class Stopped < Exception
      attr_reader :reason

      def initialize(reason = :shutdown)
        @reason = reason
        super("actor stopped: #{reason}")
      end
    end

    attr_reader :name, :thread, :exit_reason

    def initialize(name:, args: {}, on_exit: nil, &block)
      @name = name.to_s
      @args = args
      @on_exit = on_exit || block
      @mailbox = Thread::Queue.new
      @thread = nil
      @exit_reason = nil
      @current_reply = nil
    end

    def start
      raise Error, "ator #{@name} já foi iniciado" if @thread

      @thread = Thread.new { run_actor }
      self
    end

    def alive?
      !@thread.nil? && @thread.alive?
    end

    def cast(message)
      raise DeadActor, "ator #{@name} não está vivo" unless alive?

      @mailbox << [:cast, message]
      self
    end

    def call(message, timeout: 5)
      raise DeadActor, "ator #{@name} não está vivo" unless alive?

      reply = Thread::Queue.new
      @mailbox << [:call, message, reply]
      response = reply.pop(timeout: timeout)
      raise CallTimeout, "timeout (#{timeout}s) aguardando resposta de #{@name}" if response.nil?

      status, value = response
      raise RemoteError, value if status == :error

      value
    end

    # Interrompe o ator lançando uma exceção dentro da thread dele.
    # Funciona mesmo se o ator estiver bloqueado em sleep/IO.
    def interrupt!(exception)
      return false unless alive?

      @thread.raise(exception)
      true
    rescue ThreadError
      false
    end

    def join(timeout = nil)
      @thread&.join(timeout)
    end

    protected

    def stop(reason = :normal)
      raise Stop.new(reason)
    end

    private

    def run_actor
      Thread.current.name = "actor:#{@name}"[0, 15]
      Thread.current.report_on_exception = false
      reason = nil

      begin
        init_actor(@args)
        actor_loop
      rescue Stop, Stopped => e
        reason = e.reason
      rescue Exception => e # rubocop:disable Lint/RescueException
        reason = e
      ensure
        finalize_actor(reason)
      end
    end

    def actor_loop
      loop do
        kind, *payload = @mailbox.pop
        case kind
        when :cast
          handle_cast(payload.first)
        when :call
          message, reply = payload
          @current_reply = reply
          begin
            result = handle_call(message)
            reply << [:ok, result]
          rescue Exception => e # rubocop:disable Lint/RescueException
            reply << [:error, e]
            raise
          ensure
            @current_reply = nil
          end
        end
      end
    end

    def finalize_actor(reason)
      @exit_reason = reason
      if @current_reply && reason.is_a?(Exception)
        begin
          @current_reply << [:error, reason]
        rescue StandardError
          nil
        end
      end
      drain_pending_calls(reason)

      begin
        terminate_actor(reason)
      rescue Exception => e # rubocop:disable Lint/RescueException
        @exit_reason = e
      end

      begin
        @on_exit&.call(self, @exit_reason)
      rescue StandardError
        nil
      end
    end

    def drain_pending_calls(reason)
      loop do
        kind, payload = @mailbox.pop(true)
        next unless kind == :call

        _message, reply = payload
        reply << [:error, DeadActor.new("ator #{@name} encerrado (#{reason.inspect})")]
      end
    rescue ThreadError
      nil
    end

    # Callbacks para subclasses.
    def init_actor(_args); end
    def handle_cast(_message); end
    def handle_call(_message)
      raise NotImplementedError, "#{self.class} não implementou #handle_call"
    end

    def terminate_actor(_reason); end
  end
end
