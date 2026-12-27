# frozen_string_literal: true

require_relative "test_helper"
require "socket"

class LLMTest < Minitest::Test
  Tools = SupervisedAgents::Tools
  LLM = SupervisedAgents::LLM
  OpenAI = SupervisedAgents::LLM::OpenAI
  Mock = SupervisedAgents::LLM::Mock

  def test_normalize_name_gera_identificadores_estaveis
    assert_equal "pesquisador", Tools.normalize_name("  Pesquisador  ")
    assert_equal "pesquisador_senior", Tools.normalize_name("Pesquisador Sênior")
    assert_equal "redator_de_texto", Tools.normalize_name("  Redator   de Texto!! ")
    assert_equal "pesquisador-1", Tools.normalize_name("PESQUISADOR-1")
    assert_equal "etc_passwd", Tools.normalize_name("../../etc/passwd")
    assert_nil Tools.normalize_name("")
    assert_nil Tools.normalize_name("!!!")
    long = Tools.normalize_name("a" * 60)
    assert_equal 32, long.length
    assert_match Tools::NAME_PATTERN, long
  end

  def test_schemas_de_ferramentas_por_papel
    assert_equal %w[delegate finish], Tools.schemas_for("supervisor").map { |t| t["name"] }
    assert_equal %w[note finish], Tools.schemas_for("subagent").map { |t| t["name"] }
    openai = Tools.openai_tools("supervisor")
    assert_equal %w[function function], openai.map { |t| t["type"] }
    assert_equal %w[delegate finish], openai.map { |t| t.dig("function", "name") }
    assert_equal %w[name task], openai.first.dig("function", "parameters", "required")
  end

  def test_openai_encode_messages_converte_tool_calls_e_resultados
    messages = [
      { "role" => "system", "content" => "seja útil" },
      { "role" => "user", "content" => "faça isso" },
      {
        "role" => "assistant", "content" => "",
        "tool_calls" => [{ "id" => "call_1", "name" => "delegate", "arguments" => { "name" => "x", "task" => "y" } }]
      },
      { "role" => "tool", "tool_call_id" => "call_1", "name" => "delegate", "content" => "{\"ok\":true}" }
    ]

    encoded = OpenAI.encode_messages(messages)
    assert_equal({ "role" => "system", "content" => "seja útil" }, encoded[0])
    assert_equal({ "role" => "user", "content" => "faça isso" }, encoded[1])

    assistant = encoded[2]
    assert_equal "assistant", assistant["role"]
    assert_nil assistant["content"]
    call = assistant["tool_calls"].first
    assert_equal "call_1", call["id"]
    assert_equal "function", call["type"]
    assert_equal "delegate", call.dig("function", "name")
    assert_equal({ "name" => "x", "task" => "y" }, JSON.parse(call.dig("function", "arguments")))

    tool = encoded[3]
    assert_equal({ "role" => "tool", "tool_call_id" => "call_1", "content" => "{\"ok\":true}" }, tool)
  end

  def test_openai_decode_response_extrai_texto_tool_calls_e_arguments
    payload = {
      "choices" => [{
        "message" => {
          "role" => "assistant", "content" => "vou delegar",
          "tool_calls" => [{
            "id" => "call_9", "type" => "function",
            "function" => { "name" => "delegate", "arguments" => "{\"name\":\"pesquisador\",\"task\":\"investigar\"}" }
          }]
        }
      }]
    }

    decoded = OpenAI.decode_response(payload)
    assert_equal "vou delegar", decoded["content"]
    assert_equal 1, decoded["tool_calls"].length
    call = decoded["tool_calls"].first
    assert_equal "call_9", call["id"]
    assert_equal "delegate", call["name"]
    assert_equal({ "name" => "pesquisador", "task" => "investigar" }, call["arguments"])
  end

  def test_openai_decode_response_argumentos_invalidos_viram_raw_e_erro_sem_choices
    payload = {
      "choices" => [{
        "message" => {
          "content" => nil,
          "tool_calls" => [{ "id" => "c", "function" => { "name" => "finish", "arguments" => "não-json" } }]
        }
      }]
    }
    decoded = OpenAI.decode_response(payload)
    assert_equal "", decoded["content"]
    assert_equal({ "__raw" => "não-json" }, decoded["tool_calls"].first["arguments"])

    assert_raises(LLM::Error) { OpenAI.decode_response({ "choices" => [] }) }
  end

  def test_openai_endpoint_e_provider_desconhecido
    assert_equal "http://localhost:11434/v1/chat/completions", OpenAI.endpoint("http://localhost:11434/v1/")
    assert_equal "https://exemplo.test/chat/completions", OpenAI.endpoint("https://exemplo.test/chat/completions")
    assert_equal "http://localhost:8000/v1/chat/completions", OpenAI.endpoint("http://localhost:8000/v1")
    assert_raises(LLM::Error) { LLM.complete([], { "provider" => "inexistente" }) }
  end

  def test_openai_complete_faz_post_com_tools_e_faz_parse_da_resposta
    response_body = JSON.generate({
      "choices" => [{
        "message" => {
          "role" => "assistant", "content" => "",
          "tool_calls" => [{
            "id" => "call_42", "type" => "function",
            "function" => { "name" => "note", "arguments" => "{\"note\":\"oi\"}" }
          }]
        }
      }]
    })

    with_http_server("200 OK", response_body) do |port, captured|
      result = LLM.complete(
        [{ "role" => "user", "content" => "olá" }],
        {
          "provider" => "openai", "base_url" => "http://127.0.0.1:#{port}/v1/", "api_key" => "sk-teste",
          "model" => "modelo-teste", "role" => "subagent", "session_id" => "ses_teste_123",
          "capabilities" => ["web_search"]
        }
      )
      assert_equal "call_42", result["tool_calls"].first["id"]
      assert_equal "note", result["tool_calls"].first["name"]
      assert_equal({ "note" => "oi" }, result["tool_calls"].first["arguments"])

      request = Timeout.timeout(2) { captured.pop }
      assert_equal "POST", request[:request_line].split[0]
      assert_equal "/v1/chat/completions", request[:request_line].split[1]
      assert_equal "Bearer sk-teste", request[:headers]["authorization"]
      assert_equal "ses_teste_123", request[:headers]["x-opencode-session"]
      assert_match(%r{\Asupervised-agents/\d+\.\d+\.\d+\z}, request[:headers]["user-agent"])
      assert_equal "modelo-teste", request[:body]["model"]
      assert_equal "auto", request[:body]["tool_choice"]
      assert_equal %w[note finish web_search], request[:body]["tools"].map { |t| t.dig("function", "name") }
      assert_equal [{ "role" => "user", "content" => "olá" }], request[:body]["messages"]
    end
  end

  def test_openai_complete_levanta_llm_error_em_http_de_erro
    with_http_server("500 Internal Server Error", "{\"error\":\"gateway caiu\"}") do |port, _captured|
      error = assert_raises(LLM::Error) do
        LLM.complete(
          [{ "role" => "user", "content" => "olá" }],
          {
            "provider" => "openai", "base_url" => "http://127.0.0.1:#{port}/v1",
            "api_key" => "sk-teste", "role" => "subagent", "llm_timeout_ms" => 2_000
          }
        )
      end
      assert_includes error.message, "HTTP 500"
      assert_includes error.message, "gateway caiu"
    end
  end

  def test_mock_falha_na_geracao_1_e_retoma_com_nota_na_geracao_2
    base_opts = {
      "scenario" => "demo", "role" => "subagent", "agent_name" => "pesquisador", "step" => 1, "latency_ms" => 0
    }

    assert_raises(LLM::Error) { Mock.complete([], base_opts.merge("generation" => 1)) }

    messages = [
      { "role" => "user", "content" => "investigar" },
      { "role" => "assistant", "content" => "", "tool_calls" => [{ "id" => "n1", "name" => "note", "arguments" => { "note" => "nota persistida" } }] },
      { "role" => "tool", "tool_call_id" => "n1", "name" => "note", "content" => "{\"ok\":true}" }
    ]
    result = Mock.complete(messages, base_opts.merge("generation" => 2))
    call = result["tool_calls"].first
    assert_equal "finish", call["name"]
    assert_includes call["arguments"]["result"], "geração 2"
    assert_includes call["arguments"]["result"], "nota persistida"
    assert_includes call["arguments"]["result"], "passo 1 não foi refeito"
  end

  def test_mock_supervisor_delega_e_depois_consolida_resultados_ou_fallback
    first = Mock.complete([], { "scenario" => "fast", "role" => "supervisor", "step" => 0, "generation" => 1 })
    assert_equal %w[delegate delegate], first["tool_calls"].map { |c| c["name"] }
    assert_equal %w[pesquisador redator], first["tool_calls"].map { |c| c["arguments"]["name"] }

    messages = [
      { "role" => "user", "content" => "objetivo" },
      { "role" => "tool", "name" => "delegate", "content" => JSON.generate({ "ok" => true, "agent" => "pesquisador", "result" => "R1" }) },
      { "role" => "tool", "name" => "delegate", "content" => JSON.generate({ "ok" => true, "agent" => "redator", "result" => "R2" }) }
    ]
    second = Mock.complete(messages, { "scenario" => "fast", "role" => "supervisor", "step" => 1, "generation" => 1 })
    finish = second["tool_calls"].first
    assert_equal "finish", finish["name"]
    assert_includes finish["arguments"]["answer"], "R1"
    assert_includes finish["arguments"]["answer"], "R2"

    messages << { "role" => "tool", "name" => "delegate", "content" => JSON.generate({ "ok" => false, "agent" => "pesquisador", "error" => "falhou" }) }
    fallback = Mock.complete(messages, { "scenario" => "fast", "role" => "supervisor", "step" => 2, "generation" => 1 })
    answer = fallback["tool_calls"].first["arguments"]["answer"]
    assert_includes answer, "fallback"
    assert_includes answer, "falhou"
  end

  def test_mock_always_fail_falha_para_subagentes_em_qualquer_geracao
    opts = { "scenario" => "always_fail", "role" => "subagent", "agent_name" => "redator", "step" => 0, "generation" => 9, "latency_ms" => 0 }
    assert_raises(LLM::Error) { Mock.complete([], opts) }
  end

  private

  def with_http_server(status_line, response_body)
    server = TCPServer.new("127.0.0.1", 0)
    port = server.addr[1]
    captured = Thread::Queue.new
    thread = Thread.new do
      socket = server.accept
      request_line = socket.gets.to_s.strip
      headers = {}
      while (line = socket.gets)
        break if line == "\r\n"

        key, value = line.split(":", 2)
        headers[key.downcase] = value.to_s.strip
      end
      raw_body = socket.read(headers["content-length"].to_i)
      captured << {
        request_line: request_line,
        headers: headers,
        body: raw_body.to_s.empty? ? {} : JSON.parse(raw_body)
      }
      socket.write(
        "HTTP/1.1 #{status_line}\r\n" \
        "Content-Type: application/json\r\n" \
        "Content-Length: #{response_body.bytesize}\r\n" \
        "Connection: close\r\n\r\n#{response_body}"
      )
      socket.close
    rescue IOError, Errno::EBADF
      nil
    end

    yield port, captured
    Timeout.timeout(2) { thread.join }
  ensure
    server&.close
    thread&.kill if thread&.alive?
  end
end
