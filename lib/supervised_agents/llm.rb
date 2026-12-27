# frozen_string_literal: true

require_relative "llm/mock"
require_relative "llm/openai"

module SupervisedAgents
  # Interface dos provedores de LLM.
  #
  # Contrato: complete(messages, opts) devolve
  #   { "content" => String, "tool_calls" => [{ "id" =>, "name" =>, "arguments" => Hash }] }
  # ou levanta LLM::Error. As mensagens usam chaves string compatíveis com JSON:
  #   { "role" => "system" | "user" | "assistant" | "tool", ... }
  module LLM
    class Error < StandardError; end

    PROVIDERS = %w[mock openai].freeze

    module_function

    def complete(messages, opts)
      provider = (opts["provider"] || "mock").to_s
      case provider
      when "mock"
        Mock.complete(messages, opts)
      when "openai"
        OpenAI.complete(messages, opts)
      else
        raise Error, "provedor de LLM desconhecido: #{provider.inspect} (use: #{PROVIDERS.join(", ")})"
      end
    end
  end
end
