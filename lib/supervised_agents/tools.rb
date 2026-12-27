# frozen_string_literal: true

require "json"

module SupervisedAgents
  # Ferramentas de controle (delegate/note/finish), validações compartilhadas e
  # um registro extensível de capacidades (Tools::Capability).
  module Tools
    NAME_PATTERN = /\A[a-z0-9][a-z0-9_-]{0,31}\z/.freeze

    # Transliteração simples e Ractor-safe (evita UnicodeNormalize, que usa
    # constantes não-shareable e falharia em Ractors não-main).
    ACCENT_FROM = "áàâãäåéèêëíìîïóòôõöúùûüçñýÿ".freeze
    ACCENT_TO = %w[aaaaaa eeee iiii ooooo uuuu c n yy].join.freeze

    RESERVED_TOOL_NAMES = %w[delegate finish note].freeze

    # Constantes precisam ser deep-shareable para poderem ser lidas de
    # Ractors não-main (ver docs/RACTOR_EXPERIMENT.md).
    SUPERVISOR_TOOLS = Ractor.make_shareable([
      {
        "name" => "delegate",
        "description" => "Cria (ou retoma) um subagente durável para executar uma tarefa. " \
                         "Use nomes curtos em minúsculas (a-z, 0-9, _, -).",
        "parameters" => {
          "type" => "object",
          "properties" => {
            "name" => { "type" => "string", "description" => "Identificador do subagente, ex.: pesquisador" },
            "task" => { "type" => "string", "description" => "Tarefa completa e autocontida para o subagente" }
          },
          "required" => %w[name task]
        }
      },
      {
        "name" => "finish",
        "description" => "Encerra a execução e devolve a resposta final ao usuário.",
        "parameters" => {
          "type" => "object",
          "properties" => {
            "answer" => { "type" => "string", "description" => "Resposta final consolidada" }
          },
          "required" => %w[answer]
        }
      }
    ].freeze)

    SUBAGENT_TOOLS = Ractor.make_shareable([
      {
        "name" => "note",
        "description" => "Registra uma nota no contexto durável. Use para preservar descobertas antes de concluir.",
        "parameters" => {
          "type" => "object",
          "properties" => {
            "note" => { "type" => "string", "description" => "Conteúdo da nota" }
          },
          "required" => %w[note]
        }
      },
      {
        "name" => "finish",
        "description" => "Conclui a tarefa do subagente e devolve o resultado ao supervisor.",
        "parameters" => {
          "type" => "object",
          "properties" => {
            "result" => { "type" => "string", "description" => "Resultado final da tarefa" }
          },
          "required" => %w[result]
        }
      }
    ].freeze)

    # Uma capacidade é uma ferramenta adicional registrável (ex.: web_search,
    # leitura de arquivos, APIs internas). O bloco handler recebe:
    #   (arguments_hash, context_hash) -> Hash JSON-serializável
    #
    # Convenção do resultado:
    #   { "ok" => true, ... }   sucesso (os campos ficam à vontade da capability)
    #   { "ok" => false, "error" => "..." } erro de negócio/transporte
    # Se o handler levantar exceção ou devolver algo não serializável em JSON,
    # a capacidade responde { "ok" => false, "error" => ... } e o erro volta
    # para o LLM como resultado de ferramenta (sem derrubar o ator).
    #
    # Importante para durabilidade: a chamada é feita antes do checkpoint da
    # mensagem tool. Se o ator morrer durante/depois da capability e antes do
    # commit, ela será executada de novo na retomada (at-least-once). Para
    # efeitos externos, use context[:run_id]/:agent_id/:step como base de uma
    # idempotency key ou implemente um outbox no handler.
    class Capability
      attr_reader :name, :description, :parameters, :roles

      def initialize(name:, description:, parameters: nil, roles: %i[supervisor subagent], &handler)
        raise ArgumentError, "capability exige um bloco handler" unless handler

        @name = name.to_s
        unless NAME_PATTERN.match?(@name)
          raise ArgumentError,
                "nome de capability inválido: #{@name.inspect} (use a-z, 0-9, _, -; até 32 caracteres)"
        end
        if RESERVED_TOOL_NAMES.include?(@name)
          raise ArgumentError, "nome de capability reservado para ferramenta de controle: #{@name.inspect}"
        end

        @description = description.to_s.strip
        raise ArgumentError, "capability #{@name.inspect} exige uma description" if @description.empty?

        @parameters = normalize_parameters(parameters)
        @roles = Array(roles).map(&:to_s).uniq
        if @roles.empty? || !(@roles - %w[supervisor subagent]).empty?
          raise ArgumentError,
                "roles inválidos para capability #{@name.inspect}: #{roles.inspect} (use supervisor e/ou subagent)"
        end

        @handler = handler
      end

      def allowed_for?(role)
        @roles.include?(role.to_s)
      end

      def schema
        {
          "name" => @name,
          "description" => @description,
          "parameters" => @parameters
        }
      end

      def openai_tool
        {
          "type" => "function",
          "function" => schema
        }
      end

      def call(arguments, context = {})
        args = arguments.is_a?(Hash) ? arguments : {}
        payload = @handler.call(args, context)
        payload = { "ok" => true, "result" => payload } unless payload.is_a?(Hash)
        JSON.generate(payload) # valida que o resultado pode virar conteúdo de tool message
        payload
      rescue StandardError => e
        { "ok" => false, "error" => "#{e.class}: #{e.message}" }
      end

      private

      def normalize_parameters(parameters)
        return { "type" => "object", "properties" => {}, "required" => [] } if parameters.nil?

        JSON.parse(JSON.generate(parameters))
      rescue JSON::GeneratorError, JSON::ParserError => e
        raise ArgumentError, "parameters inválidos para capability #{@name.inspect}: #{e.message}"
      end
    end

    # Registro thread-safe de capacidades. O runtime principal usa o registro
    # global (Tools.register / Tools.capabilities / Tools.capability); testes e
    # aplicações embutidas podem registrar capabilities antes de start_run.
    class Registry
      def initialize
        @capabilities = {}
        @mutex = Mutex.new
      end

      def register(capability)
        unless capability.is_a?(Capability)
          raise ArgumentError, "Tools::Registry#register espera um Tools::Capability"
        end

        @mutex.synchronize do
          if @capabilities.key?(capability.name)
            raise ArgumentError, "capability já registrada: #{capability.name.inspect}"
          end

          @capabilities[capability.name] = capability
        end
        capability
      end

      def unregister(name)
        @mutex.synchronize { @capabilities.delete(name.to_s) }
      end

      def fetch(name)
        @mutex.synchronize { @capabilities[name.to_s] }
      end

      def available
        @mutex.synchronize { @capabilities.keys.sort }
      end
    end

    DEFAULT_REGISTRY = Registry.new

    module_function

    def default_registry
      DEFAULT_REGISTRY
    end

    # Registra uma capability. Aceita uma instância de Capability ou os
    # keywords de Capability.new + bloco:
    #   Tools.register(name: "eco", description: "...") { |args, ctx| { "ok" => true, "eco" => args } }
    def register(capability = nil, **options, &handler)
      cap = capability || Capability.new(**options, &handler)
      default_registry.register(cap)
    end

    def unregister(name)
      default_registry.unregister(name)
    end

    def capability(name)
      default_registry.fetch(name)
    end

    def capabilities
      default_registry.available
    end

    # Resolve uma capability habilitada e permitida para o papel.
    # `enabled` é a lista de nomes em runs.config["capabilities"]; nil ou []
    # significa nenhuma capability habilitada.
    def resolve_capability(name, role:, enabled: [])
      enabled_names = Array(enabled).map(&:to_s)
      return nil unless enabled_names.include?(name.to_s)

      cap = default_registry.fetch(name)
      return nil unless cap&.allowed_for?(role)

      cap
    end

    # Executa uma capability resolvida, medindo a duração. Retorna nil quando
    # o nome não está habilitado ou não é permitido para o papel.
    # Retorno: { capability:, result:, duration_ms: }
    def invoke_capability(name, arguments, role:, enabled:, context:)
      cap = resolve_capability(name, role: role, enabled: enabled)
      return nil unless cap

      started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      result = cap.call(arguments, context)
      duration_ms = ((Process.clock_gettime(Process::CLOCK_MONOTONIC) - started) * 1000.0).round(1)
      { capability: cap, result: result, duration_ms: duration_ms }
    end

    def schemas_for(role, capabilities: nil)
      base = role.to_s == "supervisor" ? SUPERVISOR_TOOLS : SUBAGENT_TOOLS
      enabled = Array(capabilities).map(&:to_s).uniq
      return base if enabled.empty?

      extra = enabled.filter_map do |name|
        cap = default_registry.fetch(name)
        cap.schema if cap&.allowed_for?(role)
      end
      base + extra
    end

    def openai_tools(role, capabilities: nil)
      schemas_for(role, capabilities: capabilities).map do |tool|
        {
          "type" => "function",
          "function" => {
            "name" => tool["name"],
            "description" => tool["description"],
            "parameters" => tool["parameters"]
          }
        }
      end
    end

    # Normaliza nomes de subagentes para algo estável no SQLite e na Registry.
    # Retorna nil quando não sobra um nome válido.
    def normalize_name(raw)
      ascii = raw.to_s.strip.downcase.tr(ACCENT_FROM, ACCENT_TO)
      candidate = ascii.gsub(/[^a-z0-9_-]+/, "_").gsub(/\A[_-]+|[_-]+\z/, "")
      candidate = candidate[0, 32].to_s.gsub(/[_-]+\z/, "")
      NAME_PATTERN.match?(candidate) ? candidate : nil
    end
  end
end
