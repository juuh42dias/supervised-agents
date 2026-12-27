# frozen_string_literal: true

module SupervisedAgents
  # Traduz sinais Unix do processo SO em eventos de supervisão dos atores.
  #
  # O handler de Signal.trap apenas escreve no pipe (self-pipe trick); uma
  # thread dedicada lê o pipe e chama Runtime#handle_os_signal fora do
  # contexto de trap, onde é seguro usar SQLite, filas e locks.
  #
  # Mapa:
  #   SIGUSR1 -> interrompe subagentes vivos; supervisor faz spawn do contexto
  #   SIGUSR2 -> interrompe o agente supervisor; RunSupervisor faz spawn
  #   SIGTERM/SIGINT/SIGHUP -> shutdown gracioso (marca interrupted e sai)
  #   SIGKILL -> morte abrupta do SO; o próximo `resume` retoma do SQLite
  module Signals
    class Error < StandardError; end

    # Exceção injetada em um ator quando um sinal Unix o interrompe.
    class Interrupted < Exception
      attr_reader :signal

      def initialize(signal)
        @signal = signal.to_s.upcase
        super("ator interrompido por #{@signal}")
      end
    end

    class Dispatcher
      SIGNALS = %w[USR1 USR2 TERM INT HUP].freeze
      SIGNAL_NAMES = {
        "USR1" => "SIGUSR1",
        "USR2" => "SIGUSR2",
        "TERM" => "SIGTERM",
        "INT" => "SIGINT",
        "HUP" => "SIGHUP"
      }.freeze

      attr_reader :thread

      def initialize(runtime, err: $stderr)
        @runtime = runtime
        @err = err
        @installed = false
        @read_io = nil
        @write_io = nil
        @thread = nil
      end

      def installed?
        @installed
      end

      def install!
        raise Error, "dispatcher de sinais já instalado" if @installed

        @read_io, @write_io = IO.pipe
        write_io = @write_io

        SIGNALS.each do |name|
          Signal.trap(name) do
            begin
              write_io.write_nonblock("#{name}\n")
            rescue IO::WaitWritable, Errno::EPIPE, IOError
              nil
            end
          end
        end

        @installed = true
        @thread = Thread.new do
          Thread.current.name = "signals"
          Thread.current.report_on_exception = false
          dispatch_loop
        end
        self
      end

      def uninstall!
        return unless @installed

        @installed = false
        SIGNALS.each do |name|
          Signal.trap(name, "DEFAULT")
        rescue StandardError
          nil
        end
        begin
          @write_io&.close unless @write_io&.closed?
        rescue IOError
          nil
        end
        @thread&.join(0.5)
        begin
          @read_io&.close unless @read_io&.closed?
        rescue IOError
          nil
        end
        nil
      end

      private

      def dispatch_loop
        loop do
          line = @read_io.gets
          break unless line

          code = line.strip
          next if code.empty?

          signal = SIGNAL_NAMES[code] || "SIG#{code}"
          begin
            @runtime.handle_os_signal(signal)
          rescue StandardError => e
            @err.puts("[signals] erro ao tratar #{signal}: #{e.class}: #{e.message}")
          end
        end
      rescue IOError
        nil
      end
    end

    module_function

    def install!(runtime, err: $stderr)
      Dispatcher.new(runtime, err: err).install!
    end
  end
end
