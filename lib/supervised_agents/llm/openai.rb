# frozen_string_literal: true

require "json"
require "net/http"
require "securerandom"
require "uri"

module SupervisedAgents
  module LLM
    # Provedor compatível com OpenAI Chat Completions + function calling.
    # Funciona com OpenAI, OpenRouter, Ollama, vLLM, LM Studio etc.
    # A chave nunca é persistida no SQLite: é lida de OPENAI_API_KEY em runtime.
    module OpenAI
      DEFAULT_BASE_URL = "https://api.openai.com/v1"

      module_function

      def complete(messages, opts)
        base_url = (opts["base_url"] || ENV["OPENAI_BASE_URL"] || DEFAULT_BASE_URL).to_s
        uri = URI.parse(endpoint(base_url))
        api_key = (opts["api_key"] || ENV["OPENAI_API_KEY"]).to_s
        model = (opts["model"] || ENV["SUPERVISED_AGENTS_MODEL"] || "gpt-4o-mini").to_s

        if uri.host == "api.openai.com" && api_key.empty?
          raise LLM::Error, "OPENAI_API_KEY não definido (necessário para api.openai.com)"
        end

        body = {
          "model" => model,
          "messages" => encode_messages(messages),
          "tools" => Tools.openai_tools(opts["role"] || "subagent", capabilities: opts["capabilities"]),
          "tool_choice" => "auto"
        }

        http = Net::HTTP.new(uri.host, uri.port)
        http.use_ssl = uri.scheme == "https"
        http.open_timeout = [(opts["llm_timeout_ms"] || 15_000).to_i / 1000.0, 1.0].max
        http.read_timeout = [(opts["llm_timeout_ms"] || 120_000).to_i / 1000.0, 1.0].max

        request = Net::HTTP::Post.new(uri.request_uri)
        request["Content-Type"] = "application/json"
        request["Authorization"] = "Bearer #{api_key}" unless api_key.empty?
        request["User-Agent"] = "supervised-agents/#{VERSION}"
        session_id = (opts["session_id"] || ENV["OPENCODE_SESSION_ID"]).to_s
        request["x-opencode-session"] = session_id unless session_id.empty?
        request.body = JSON.generate(body)

        response = http.request(request)
        unless response.is_a?(Net::HTTPSuccess)
          raise LLM::Error, "HTTP #{response.code} do provedor OpenAI-compatible: #{truncate(response.body.to_s, 400)}"
        end

        decode_response(JSON.parse(response.body))
      rescue JSON::ParserError => e
        raise LLM::Error, "resposta inválida do provedor OpenAI-compatible: #{e.message}"
      rescue LLM::Error
        raise
      rescue StandardError => e
        raise LLM::Error, "falha de rede no provedor OpenAI-compatible: #{e.class}: #{e.message}"
      end

      def endpoint(base_url)
        base = base_url.to_s.sub(%r{/+\z}, "")
        return base if base.end_with?("/chat/completions")

        "#{base}/chat/completions"
      end

      # Converte o formato interno (mensagens JSON-like) para Chat Completions.
      def encode_messages(messages)
        messages.map do |message|
          case message["role"]
          when "system", "user"
            { "role" => message["role"], "content" => message["content"].to_s }
          when "assistant"
            encoded = { "role" => "assistant", "content" => message["content"].to_s }
            calls = message["tool_calls"]
            if calls.is_a?(Array) && !calls.empty?
              encoded["content"] = nil if encoded["content"].empty?
              encoded["tool_calls"] = calls.map do |tool_call|
                {
                  "id" => tool_call["id"].to_s,
                  "type" => "function",
                  "function" => {
                    "name" => tool_call["name"].to_s,
                    "arguments" => JSON.generate(tool_call["arguments"] || {})
                  }
                }
              end
            end
            encoded
          when "tool"
            {
              "role" => "tool",
              "tool_call_id" => message["tool_call_id"].to_s,
              "content" => message["content"].to_s
            }
          else
            { "role" => "user", "content" => message["content"].to_s }
          end
        end
      end

      def decode_response(payload)
        message = payload.dig("choices", 0, "message")
        raise LLM::Error, "resposta sem choices[0].message" unless message.is_a?(Hash)

        tool_calls = Array(message["tool_calls"]).map do |tool_call|
          function = tool_call["function"] || {}
          raw_arguments = function["arguments"]
          arguments = parse_arguments(raw_arguments)
          {
            "id" => tool_call["id"] || "call_#{SecureRandom.hex(4)}",
            "name" => function["name"].to_s,
            "arguments" => arguments
          }
        end

        { "content" => message["content"].to_s, "tool_calls" => tool_calls }
      end

      def parse_arguments(raw)
        return raw if raw.is_a?(Hash)
        return {} if raw.nil? || raw.to_s.strip.empty?

        parsed = JSON.parse(raw.to_s)
        parsed.is_a?(Hash) ? parsed : { "__raw" => raw.to_s }
      rescue JSON::ParserError
        { "__raw" => raw.to_s }
      end

      def truncate(text, limit)
        text.length > limit ? "#{text[0, limit]}…" : text
      end
    end
  end
end
