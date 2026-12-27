# frozen_string_literal: true

require_relative "test_helper"
require "socket"

# Stub local de um endpoint OpenAI-compatible (Chat Completions + function
# calling). Prova o caminho real de rede do provedor sem chave paga.
class StubOpenAIProvider
  attr_reader :port

  def initialize
    @server = TCPServer.new("127.0.0.1", 0)
    @port = @server.addr[1]
    @requests = []
    @mutex = Mutex.new
    @running = true
    @thread = Thread.new { serve_loop }
  end

  def base_url
    "http://127.0.0.1:#{port}/v1"
  end

  def requests
    @mutex.synchronize { @requests.dup }
  end

  def close
    @running = false
    begin
      @server.close
    rescue IOError
      nil
    end
    unless @thread.join(1.5)
      @thread.kill
      @thread.join(0.5)
    end
  end

  private

  def serve_loop
    while @running
      begin
        socket = @server.accept
      rescue IOError, Errno::EBADF
        break
      end
      handle(socket)
    end
  end

  def handle(socket)
    request_line = socket.gets
    return unless request_line

    headers = {}
    while (line = socket.gets)
      break if line == "\r\n"

      key, value = line.split(":", 2)
      headers[key.downcase] = value.to_s.strip
    end
    raw_body = socket.read(headers["content-length"].to_i).to_s
    body = JSON.parse(raw_body)
    @mutex.synchronize { @requests << { request_line: request_line.strip, headers: headers, body: body } }

    message = build_message(body)
    response = JSON.generate({
      "id" => "chatcmpl-stub",
      "object" => "chat.completion",
      "choices" => [{ "index" => 0, "message" => message, "finish_reason" => message["tool_calls"] ? "tool_calls" : "stop" }]
    })
    socket.write(
      "HTTP/1.1 200 OK\r\n" \
      "Content-Type: application/json\r\n" \
      "Content-Length: #{response.bytesize}\r\n" \
      "Connection: close\r\n\r\n#{response}"
    )
  rescue StandardError => e
    @mutex.synchronize { @requests << { error: "#{e.class}: #{e.message}" } }
  ensure
    begin
      socket&.close
    rescue IOError
      nil
    end
  end

  def build_message(body)
    tool_names = body["tools"].map { |tool| tool.dig("function", "name") }
    messages = body["messages"]
    if tool_names.include?("delegate")
      supervisor_message(messages)
    else
      subagent_message(messages)
    end
  end

  def supervisor_message(messages)
    tool_messages = messages.select { |message| message["role"] == "tool" }
    if tool_messages.empty?
      assistant_tool_calls([
        ["call_sup_delegate_pesquisador", "delegate",
         { "name" => "pesquisador", "task" => "Investigar demanda para café gelado e registrar nota." }],
        ["call_sup_delegate_redator", "delegate",
         { "name" => "redator", "task" => "Esboçar oferta de café gelado e registrar nota." }]
      ])
    else
      parts = tool_messages.map do |message|
        parsed = JSON.parse(message["content"].to_s)
        if parsed["ok"]
          "#{parsed["agent"]}: #{parsed["result"]}"
        else
          "#{parsed["agent"]} falhou: #{parsed["error"]}"
        end
      rescue JSON::ParserError
        message["content"].to_s
      end
      assistant_tool_calls([
        ["call_sup_finish", "finish", { "answer" => "Resposta via OpenAI-compatible. #{parts.join(" | ")}" }]
      ])
    end
  end

  def subagent_message(messages)
    task = messages.find { |message| message["role"] == "user" }&.fetch("content", "").to_s
    who = task.include?("Investigar") ? "pesquisador" : "redator"
    assistant = messages.select { |message| message["role"] == "assistant" && message["tool_calls"] }
                        .last
    if assistant.nil?
      note = who == "pesquisador" ? "Nota stub: procura por opções menos açucaradas." : "Nota stub: oferta café gelado + pão de queijo."
      assistant_tool_calls([["call_#{who}_note", "note", { "note" => note }]])
    else
      note_args = JSON.parse(assistant["tool_calls"].first.dig("function", "arguments"))
      result = "Resultado OpenAI de #{who}: #{note_args["note"]}"
      assistant_tool_calls([["call_#{who}_finish", "finish", { "result" => result }]])
    end
  end

  def assistant_tool_calls(calls)
    {
      "role" => "assistant",
      "content" => nil,
      "tool_calls" => calls.map do |id, name, arguments|
        {
          "id" => id, "type" => "function",
          "function" => { "name" => name, "arguments" => JSON.generate(arguments) }
        }
      end
    }
  end
end

class OpenAIEndToEndTest < Minitest::Test
  include TestHelpers

  def setup
    super
    @server = StubOpenAIProvider.new
    @previous_key = ENV["OPENAI_API_KEY"]
    ENV["OPENAI_API_KEY"] = "sk-stub-nao-real"
  end

  def teardown
    ENV["OPENAI_API_KEY"] = @previous_key
    @server&.close
    super
  end

  def test_runtime_com_provedor_openai_compatible_executa_supervisor_e_subagentes_via_http
    runtime = new_runtime(
      "provider" => "openai", "base_url" => @server.base_url,
      "model" => "modelo-stub", "scenario" => "fast", "latency_ms" => 0, "max_restarts" => 1
    )
    run_id = runtime.start_run("Planeje café gelado via provedor OpenAI-compatible")
    run = runtime.await(run_id, timeout: 10)

    assert_equal "completed", run[:status], run[:error]
    assert_includes run[:result], "Resposta via OpenAI-compatible"
    assert_includes run[:result], "Resultado OpenAI de pesquisador"
    assert_includes run[:result], "Resultado OpenAI de redator"

    snapshot = store_snapshot(run_id)
    subagents = snapshot[:agents].reject { |agent| agent[:role] == "supervisor" }
    subagents.each do |agent|
      assert_equal "completed", agent[:status], agent[:name]
      assert_equal 1, agent[:generation], agent[:name]
      assert_equal 0, agent[:restart_count], agent[:name]
    end
    assert_equal 1, events_of(snapshot, "run_completed").length
    assert_empty events_of(snapshot, "subagent_crashed")

    requests = @server.requests
    assert_equal 6, requests.length
    assert requests.none? { |request| request[:error] }

    requests.each do |request|
      assert_equal "POST", request[:request_line].split[0]
      assert_equal "/v1/chat/completions", request[:request_line].split[1]
      assert_equal "Bearer sk-stub-nao-real", request[:headers]["authorization"]
      assert_equal "modelo-stub", request[:body]["model"]
    end

    supervisor_requests = requests.select { |r| r[:body]["tools"].any? { |t| t.dig("function", "name") == "delegate" } }
    subagent_requests = requests - supervisor_requests
    assert_equal 2, supervisor_requests.length
    assert_equal 4, subagent_requests.length
    supervisor_requests.each do |request|
      assert_equal %w[delegate finish], request[:body]["tools"].map { |t| t.dig("function", "name") }
    end
    subagent_requests.each do |request|
      assert_equal %w[note finish], request[:body]["tools"].map { |t| t.dig("function", "name") }
    end

    # A segunda chamada do supervisor já recebe os resultados dos subagentes
    # como mensagens "tool" com os tool_call_ids corretos.
    second_supervisor = supervisor_requests.last[:body]["messages"]
    tool_messages = second_supervisor.select { |m| m["role"] == "tool" }
    assert_equal %w[call_sup_delegate_pesquisador call_sup_delegate_redator],
                 tool_messages.map { |m| m["tool_call_id"] }.sort
  end
end
