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
    # Herda de Exception (não StandardError) para não ser capturada por
    # `rescue StandardError` acidental em callbacks.
    class Stop < Exception # rubocop:disable Lint/InheritException
      attr_reader :reason

      def initialize(reason = :normal)
        @reason = reason
        super("actor stop: #{reason}")
      end
    end

    # Exceção lançada de fora (ex.: SIGTERM/SIGUSR2, shutdown do runtime).
    class Stopped < Exception # rubocop:disable Lint/InheritException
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
      @lifecycle_mutex = Mutex.new
      @started = false
      @finishing = false
      @pending_interrupt = nil
      @terminated = false
    end

    def start
      raise Error, "ator #{@name} já foi iniciado" if @thread

      @thread = Thread.new { thread_main }
      # Thread#raise pode atingir a thread antes de run_actor configurar isso.
      @thread.report_on_exception = false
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
    #
    # Cuidados de ciclo de vida:
    # - se o ator ainda não entrou no loop, a exceção fica pendente e é
    #   lançada dentro de run_actor (nunca "antes" do rescue/ensure);
    # - se o ator já está finalizando, a interrupção é ignorada;
    # - o wrapper externo (thread_main) captura uma exceção que eventualmente
    #   caia durante o ensure e conclui a finalização de forma idempotente.
    def interrupt!(exception)
      @lifecycle_mutex.synchronize do
        return false if @finishing || !@thread&.alive?

        unless @started
          @pending_interrupt ||= exception
          return true
        end

        @thread.raise(exception)
        true
      end
    rescue ThreadError
      false
    end

    # Thread#join re-lança exceções da thread; aqui a exceção já foi capturada
    # em exit_reason/on_exit, então queremos apenas aguardar o término.
    def join(timeout = nil)
      @thread&.join(timeout)
    rescue Exception # rubocop:disable Lint/RescueException
      @thread
    end

    protected

    def stop(reason = :normal)
      raise Stop.new(reason)
    end

    private

    # Última barreira: se uma interrupção assíncrona cair dentro do ensure de
    # run_actor (ou antes da primeira linha dele), capturamos aqui e
    # terminamos o que faltar sem deixar a exceção escapar da thread.
    def thread_main
      run_actor
    rescue Exception => e # rubocop:disable Lint/RescueException
      @exit_reason ||= e
      complete_finalization(e)
    end

    def run_actor
      Thread.current.name = "actor:#{@name}"[0, 15]
      Thread.current.report_on_exception = false
      reason = nil

      begin
        pending = @lifecycle_mutex.synchronize do
          @started = true
          @pending_interrupt
        end
        @pending_interrupt = nil
        raise pending if pending

        init_actor(@args)
        actor_loop
      rescue Stop, Stopped => e
        reason = e.reason
      rescue Exception => e # rubocop:disable Lint/RescueException
        reason = e
      ensure
        @lifecycle_mutex.synchronize { @finishing = true }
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

      terminate_safely(reason)
      notify_on_exit
    end

    # Usado pelo thread_main quando uma interrupção assíncrona escapa de
    # finalize_actor. Não há novas interrupções aqui (@finishing=true).
    # on_exit pode ser chamado de novo se a interrupção caiu no meio do
    # callback; os callbacks dos supervisores são idempotentes (o segundo
    # child_exit para o mesmo ator já removido é ignorado).
    def complete_finalization(reason)
      @exit_reason ||= reason
      drain_pending_calls(@exit_reason)
      terminate_safely(@exit_reason) unless @terminated
      notify_on_exit
    rescue Exception # rubocop:disable Lint/RescueException
      nil
    end

    def terminate_safely(reason)
      terminate_actor(reason)
      @terminated = true
    rescue Exception => e # rubocop:disable Lint/RescueException
      # Preserva a causa original do crash (se havia); :normal pode ser
      # substituído por uma falha real na finalização.
      @exit_reason = e unless @exit_reason.is_a?(Exception)
    end

    def notify_on_exit
      @on_exit&.call(self, @exit_reason)
    rescue StandardError
      nil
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
