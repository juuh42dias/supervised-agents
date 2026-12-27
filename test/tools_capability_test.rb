# frozen_string_literal: true

require_relative "test_helper"
require "cgi"
require "socket"
require "uri"

class ToolsCapabilityTest < Minitest::Test
  include TestHelpers

  Tools = SupervisedAgents::Tools

  def setup
    super
    @registered = []
    @saved_search_endpoint = ENV["SUPERVISED_AGENTS_SEARCH_ENDPOINT"]
  end

  def teardown
    @registered.each { |name| Tools.unregister(name) }
    if @saved_search_endpoint.nil?
      ENV.delete("SUPERVISED_AGENTS_SEARCH_ENDPOINT")
    else
      ENV["SUPERVISED_AGENTS_SEARCH_ENDPOINT"] = @saved_search_endpoint
    end
    super
  end

  def register_capability(**options, &block)
    capability = Tools.register(**options, &block)
    @registered << capability.name
    capability
  end

  def test_registrar_resolver_e_expor_capabilities_por_papel
    name = "pesquisa_teste"
    register_capability(
      name: name,
      description: "Capability de teste",
      parameters: {
        "type" => "object",
        "properties" => { "query" => { "type" => "string" } },
        "required" => ["query"]
      },
      roles: [:subagent]
    ) do |arguments, context|
      {
        "ok" => true,
        "echo" => arguments["query"],
        "agente" => context[:agent_name],
        "papel" => context[:role],
        "run_id" => context[:run_id]
      }
    end

    assert_includes Tools.capabilities, name
    assert_includes Tools.capabilities, "web_search"
    assert_kind_of Tools::Capability, Tools.capability("web_search")
    assert_equal name, Tools.capability(name).name

    # Habilitada + papel correto => resolve; caso contrário, nil.
    assert_equal name, Tools.resolve_capability(name, role: "subagent", enabled: [name]).name
    assert_nil Tools.resolve_capability(name, role: "supervisor", enabled: [name])
    assert_nil Tools.resolve_capability(name, role: "subagent", enabled: [])
    assert_nil Tools.resolve_capability(name, role: "subagent", enabled: ["outra"])

    # Schema aparece apenas para o papel permitido e quando habilitada.
    subagent_schemas = Tools.schemas_for("subagent", capabilities: [name]).map { |tool| tool["name"] }
    assert_equal %w[note finish], Tools.schemas_for("subagent").map { |tool| tool["name"] }
    assert_equal ["note", "finish", name], subagent_schemas
    assert_equal %w[delegate finish], Tools.schemas_for("supervisor", capabilities: [name]).map { |tool| tool["name"] }
    # "finish" do subagente e do supervisor têm o mesmo nome; a capability não vaza para o supervisor.
    refute_includes Tools.openai_tools("supervisor", capabilities: [name]).map { |t| t.dig("function", "name") }, name
    assert_includes Tools.openai_tools("subagent", capabilities: [name]).map { |t| t.dig("function", "name") }, name

    outcome = Tools.invoke_capability(
      name, { "query" => "cafeterias" },
      role: "subagent", enabled: [name],
      context: { agent_name: "pesquisador", role: "subagent", run_id: "run_x" }
    )
    assert_equal name, outcome[:capability].name
    assert_operator outcome[:duration_ms], :>=, 0
    assert_equal({ "ok" => true, "echo" => "cafeterias", "agente" => "pesquisador", "papel" => "subagent", "run_id" => "run_x" },
                 outcome[:result])
    assert_nil Tools.invoke_capability(name, {}, role: "supervisor", enabled: [name], context: {})
  end

  def test_registro_valida_nome_reservado_duplicado_e_campos_obrigatorios
    %w[delegate finish note].each do |reserved|
      error = assert_raises(ArgumentError) do
        register_capability(name: reserved, description: "x") { { "ok" => true } }
      end
      assert_includes error.message, "reservado"
    end

    assert_raises(ArgumentError) { register_capability(name: "Nome Inválido", description: "x") { {} } }
    assert_raises(ArgumentError) { register_capability(name: "sem_descricao", description: "  ") { {} } }
    assert_raises(ArgumentError) { register_capability(name: "sem_bloco", description: "x") }
    assert_raises(ArgumentError) { register_capability(name: "papel_invalido", description: "x", roles: [:outro]) { {} } }
    assert_raises(ArgumentError) { Tools.register("não é capability") }

    register_capability(name: "duplicada", description: "x") { { "ok" => true } }
    assert_raises(ArgumentError) { register_capability(name: "duplicada", description: "y") { { "ok" => true } } }
    assert Tools.unregister("duplicada")
    refute_includes Tools.capabilities, "duplicada"
    assert_nil Tools.unregister("duplicada")
  end

  def test_handler_com_excecao_ou_resultado_invalido_vira_ok_false
    raising = register_capability(name: "explode", description: "levanta erro") { |_args, _ctx| raise "boom" }
    result = raising.call({}, {})
    assert_equal false, result["ok"]
    assert_includes result["error"], "RuntimeError: boom"

    scalar = register_capability(name: "escalar", description: "retorna String") { |_args, _ctx| "texto" }
    assert_equal({ "ok" => true, "result" => "texto" }, scalar.call({}, {}))

    nan = register_capability(name: "nan", description: "retorna NaN") { |_args, _ctx| { "value" => Float::NAN } }
    invalid = nan.call({}, {})
    assert_equal false, invalid["ok"]
    assert_includes invalid["error"], "JSON"
  end

  def test_runtime_mock_executa_capability_e_persiste_evento_e_contexto
    name = "echo_query_runtime"
    register_capability(
      name: name, description: "Ecoa a query e o contexto",
      parameters: { "type" => "object", "properties" => { "query" => { "type" => "string" } }, "required" => ["query"] }
    ) do |arguments, context|
      {
        "ok" => true, "echo" => arguments["query"],
        "agente" => context[:agent_name], "run_id" => context[:run_id], "step" => context[:step]
      }
    end

    runtime = new_runtime("scenario" => "capability", "capabilities" => [name], "latency_ms" => 0)
    run_id = runtime.start_run("Pesquisar cafeterias com capability")
    run = runtime.await(run_id, timeout: 8)

    assert_equal "completed", run[:status], run[:error]
    assert_includes run[:result], "cafeterias para trabalhar com notebook"
    assert_includes run[:result], "\"agente\":\"pesquisador\""
    assert_includes run[:result], "\"run_id\":\"#{run_id}\""

    snapshot = store_snapshot(run_id)
    assert_equal [name], snapshot[:run][:config]["capabilities"]
    executed = events_of(snapshot, "capability_executed")
    assert_equal 1, executed.length
    event = executed.first
    assert_equal name, event[:payload]["capability"]
    assert_equal true, event[:payload]["ok"]
    assert_equal 1, event[:payload]["step"]
    assert_equal 1, event[:payload]["generation"]
    assert_kind_of Numeric, event[:payload]["duration_ms"]
    assert_empty events_of(snapshot, "subagent_crashed")

    pesquisador = snapshot[:agents].find { |agent| agent[:name] == "pesquisador" }
    assert_equal "completed", pesquisador[:status]
    assert_equal 1, pesquisador[:generation]
    assert_equal 0, pesquisador[:restart_count]
    tool_message = pesquisador[:context][:data]["messages"].find { |m| m["role"] == "tool" && m["name"] == name }
    assert tool_message, "resultado da capability deveria estar no contexto como mensagem tool"
    parsed = JSON.parse(tool_message["content"])
    assert_equal true, parsed["ok"]
    assert_equal "cafeterias para trabalhar com notebook", parsed["echo"]
    assert_equal 1, parsed["step"]

    system_message = pesquisador[:context][:data]["messages"].first
    assert_equal "system", system_message["role"]
    assert_includes system_message["content"], name
    root = snapshot[:agents].find { |agent| agent[:name] == "supervisor" }
    assert_includes root[:context][:data]["messages"].first["content"], name
  end

  def test_runtime_capability_com_falha_nao_derruba_ator_e_capability_por_papel_e_rejeitada
    failing = "falha_capability"
    register_capability(name: failing, description: "Sempre falha") { |_args, _ctx| raise "serviço fora do ar" }
    runtime = new_runtime("scenario" => "capability", "capabilities" => [failing], "latency_ms" => 0)
    run_id = runtime.start_run("Capability que falha")
    run = runtime.await(run_id, timeout: 8)
    assert_equal "completed", run[:status], run[:error]
    assert_includes run[:result], "RuntimeError: serviço fora do ar"

    snapshot = store_snapshot(run_id)
    executed = events_of(snapshot, "capability_executed")
    assert_equal 1, executed.length
    assert_equal false, executed.first[:payload]["ok"]
    subagent = snapshot[:agents].find { |agent| agent[:name] == "pesquisador" }
    assert_equal ["completed", 1, 0], [subagent[:status], subagent[:generation], subagent[:restart_count]]

    supervisor_only = "so_supervisor"
    register_capability(name: supervisor_only, description: "Só supervisor", roles: [:supervisor]) { { "ok" => true } }
    runtime2 = new_runtime("scenario" => "capability", "capabilities" => [supervisor_only], "latency_ms" => 0)
    run_id2 = runtime2.start_run("Capability não permitida ao subagente")
    run2 = runtime2.await(run_id2, timeout: 8)
    assert_equal "completed", run2[:status], run2[:error]
    snapshot2 = store_snapshot(run_id2)
    assert_equal 1, events_of(snapshot2, "tool_rejected").length
    assert_empty events_of(snapshot2, "capability_executed")

    error = assert_raises(ArgumentError) do
      runtime2.start_run("Config inválida", config: { "capabilities" => ["nao_existe"] })
    end
    assert_includes error.message, "capacidade(s) desconhecida(s): nao_existe"
    assert_includes error.message, "web_search"
  end

  def test_web_search_parseia_html_local_e_trata_erros
    capability = Tools.capability("web_search")
    assert capability
    assert capability.allowed_for?("subagent")
    assert capability.allowed_for?("supervisor")

    html = ddg_fixture([
      {
        title: "Café para trabalhar em <b>Curitiba</b>",
        target: "https://example.com/cafes?cidade=curitiba&ordenar=1",
        snippet: "Regras de <b>notebook</b> &amp; Wi-Fi em 117 lugares."
      },
      {
        title: "Guia de cafeterias &amp; coworking",
        target: "https://example.org/guia",
        snippet: "Tomadas, mesas e silêncio para trabalhar."
      },
      {
        title: "Terceiro resultado",
        target: "https://example.net/terceiro",
        snippet: "Não deve aparecer com max_results=2."
      }
    ])

    with_http_stub("200 OK", html) do |endpoint, captured|
      ENV["SUPERVISED_AGENTS_SEARCH_ENDPOINT"] = endpoint
      result = capability.call({ "query" => "cafeterias para trabalhar com notebook", "max_results" => 2 }, {})

      assert_equal true, result["ok"], result.inspect
      assert_equal "duckduckgo_html", result["source"]
      assert_equal 2, result["count"]
      assert_equal 2, result["results"].length

      first = result["results"].first
      assert_equal 1, first["rank"]
      assert_equal "Café para trabalhar em Curitiba", first["title"]
      assert_equal "https://example.com/cafes?cidade=curitiba&ordenar=1", first["url"]
      assert_equal "Regras de notebook & Wi-Fi em 117 lugares.", first["snippet"]

      second = result["results"][1]
      assert_equal "Guia de cafeterias & coworking", second["title"]
      assert_equal "https://example.org/guia", second["url"]

      request = Timeout.timeout(2) { captured.pop }
      uri = URI.parse(request[:request_line].split[1])
      assert_equal "/html", uri.path
      assert_equal({ "q" => "cafeterias para trabalhar com notebook" }, URI.decode_www_form(uri.query).to_h)
      assert_includes request[:headers]["user-agent"], "Mozilla"
    end

    lite_html = <<~HTML
      <html><body><table>
        <tr><td><a rel="nofollow" href="//duckduckgo.com/l/?uddg=#{CGI.escape("https://lite.example/cafe")}&rut=abc" class='result-link'>Café no <b>Lite</b></a></td></tr>
        <tr><td class='result-snippet'>Wi-Fi &amp; <b>tomadas</b> para notebook.</td></tr>
      </table></body></html>
    HTML
    with_http_stub("200 OK", lite_html) do |endpoint, _captured|
      ENV["SUPERVISED_AGENTS_SEARCH_ENDPOINT"] = endpoint
      result = capability.call({ "query" => "formato lite" }, {})
      assert_equal true, result["ok"], result.inspect
      assert_equal "Café no Lite", result["results"].first["title"]
      assert_equal "https://lite.example/cafe", result["results"].first["url"]
      assert_equal "Wi-Fi & tomadas para notebook.", result["results"].first["snippet"]
    end

    with_http_stub("500 Internal Server Error", "erro") do |endpoint, _captured|
      ENV["SUPERVISED_AGENTS_SEARCH_ENDPOINT"] = endpoint
      result = capability.call({ "query" => "teste" }, {})
      assert_equal false, result["ok"]
      assert_includes result["error"], "HTTP 500"
    end

    with_http_stub("200 OK", "<html><body>sem resultados</body></html>") do |endpoint, _captured|
      ENV["SUPERVISED_AGENTS_SEARCH_ENDPOINT"] = endpoint
      result = capability.call({ "query" => "teste" }, {})
      assert_equal false, result["ok"]
      assert_includes result["error"], "nenhum resultado"
    end

    missing = capability.call({ "query" => "   " }, {})
    assert_equal false, missing["ok"]
    assert_includes missing["error"], "query"
  end

  def test_prompts_mencionam_capabilities_somente_quando_habilitadas
    base_supervisor = SupervisedAgents::Prompts.supervisor_system
    refute_includes base_supervisor, "web_search"
    with_caps = SupervisedAgents::Prompts.supervisor_system(capabilities: ["web_search"])
    assert_includes with_caps, "web_search"
    assert_includes with_caps, "cite as fontes"

    base_subagent = SupervisedAgents::Prompts.subagent_system("pesquisador")
    assert_includes base_subagent, "você só possui `note` e `finish`"
    custom_subagent = SupervisedAgents::Prompts.subagent_system("pesquisador", capabilities: ["web_search"])
    assert_includes custom_subagent, "web_search"
    refute_includes custom_subagent, "você só possui `note` e `finish`"
  end

  private

  def ddg_fixture(results)
    blocks = results.map do |result|
      href = "//duckduckgo.com/l/?uddg=#{CGI.escape(result[:target])}&rut=abc123"
      <<~HTML
        <div class="result results_links results_links_deep web-result ">
          <div class="links_main links_deep result__body">
            <h2 class="result__title">
              <a rel="nofollow" class="result__a" href="#{CGI.escapeHTML(href)}">#{result[:title]}</a>
            </h2>
            <a class="result__snippet" href="#{CGI.escapeHTML(href)}">#{result[:snippet]}</a>
          </div>
        </div>
      HTML
    end
    "<!DOCTYPE html><html><body><div id=\"links\" class=\"results\">#{blocks.join("\n")}</div></body></html>"
  end

  def with_http_stub(status_line, body)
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
      captured << { request_line: request_line, headers: headers }
      socket.write(
        "HTTP/1.1 #{status_line}\r\n" \
        "Content-Type: text/html; charset=utf-8\r\n" \
        "Content-Length: #{body.bytesize}\r\n" \
        "Connection: close\r\n\r\n#{body}"
      )
      socket.close
    rescue IOError, Errno::EBADF
      nil
    end

    yield "http://127.0.0.1:#{port}/html", captured
    Timeout.timeout(2) { thread.join }
  ensure
    server&.close
    thread&.kill if thread&.alive?
  end
end
