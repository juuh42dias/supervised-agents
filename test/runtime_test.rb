# frozen_string_literal: true

require_relative "test_helper"

class RuntimeTest < Minitest::Test
  include TestHelpers

  def test_demo_conclui_com_crash_do_pesquisador_e_retomada_pelo_contexto
    runtime = new_runtime("scenario" => "demo", "latency_ms" => 0)
    run_id = runtime.start_run("Planeje um café gelado para a cafeteria")

    assert_match(/\Arun_[0-9a-f]{12}\z/, run_id)
    run = runtime.await(run_id, timeout: 8)

    assert_equal "completed", run[:status], run[:error]
    assert_includes run[:result], "geração 2"
    assert_includes run[:result], "nota preservada"

    snapshot = store_snapshot(run_id)
    supervisor = snapshot[:agents].find { |a| a[:name] == "supervisor" }
    pesquisador = snapshot[:agents].find { |a| a[:name] == "pesquisador" }
    redator = snapshot[:agents].find { |a| a[:name] == "redator" }

    assert_equal "completed", supervisor[:status]
    assert_equal 1, supervisor[:generation]
    assert_equal 0, supervisor[:restart_count]

    assert_equal "completed", pesquisador[:status]
    assert_equal 2, pesquisador[:generation]
    assert_equal 1, pesquisador[:restart_count]

    assert_equal "completed", redator[:status]
    assert_equal 1, redator[:generation]
    assert_equal 0, redator[:restart_count]

    crashes = events_of(snapshot, "subagent_crashed", agent_name: "pesquisador")
    assert_equal 1, crashes.length
    assert_includes crashes.first[:payload]["reason"], "LLM::Error"

    spawned = events_of(snapshot, "subagent_spawned", agent_name: "pesquisador")
    assert_equal [[1, "initial"], [2, "respawn"]],
                 spawned.map { |e| [e[:payload]["generation"], e[:payload]["mode"]] }

    # O passo 1 (nota) foi commitado uma única vez e NÃO foi refeito na geração 2.
    note_events = events_of(snapshot, "tool_executed", agent_name: "pesquisador")
    assert_equal 1, note_events.length
    assert_equal 1, note_events.first[:payload]["step"]
    assert_equal 1, note_events.first[:payload]["generation"]

    requests = events_of(snapshot, "llm_requested", agent_name: "pesquisador")
                   .map { |e| e[:payload].slice("step", "generation") }
    assert_equal 1, requests.count { |p| p == { "step" => 1, "generation" => 1 } }
    assert_equal 1, requests.count { |p| p == { "step" => 2, "generation" => 1 } }
    assert_equal 1, requests.count { |p| p == { "step" => 2, "generation" => 2 } }
    assert_equal 3, requests.length

    context = pesquisador[:context]
    assert_equal 2, context[:step]
    assert_equal 2, context[:generation]
    assert_equal [], context[:data]["pending"]

    messages = context[:data]["messages"]
    note_calls = messages.select do |message|
      message["role"] == "assistant" && Array(message["tool_calls"]).any? { |tc| tc["name"] == "note" }
    end
    assert_equal 1, note_calls.length
    assert_equal "note", note_calls.first["tool_calls"].first["name"]

    finish_call = messages.reverse.filter_map do |message|
      Array(message["tool_calls"]).find { |tc| tc["name"] == "finish" }
    end.first
    assert finish_call, "contexto deveria conter a chamada finish da geração 2"
    assert_includes finish_call["arguments"]["result"], "geração 2"
    assert_includes finish_call["arguments"]["result"], "passo 1 não foi refeito"
    assert_includes note_calls.first["tool_calls"].first["arguments"]["note"], "café gelado"

    assert_equal %w[run_created agent_created supervisor_spawned llm_requested llm_responded],
                 snapshot[:events].first(5).map { |e| e[:type] }
    assert_equal "run_completed", snapshot[:events].last[:type]
    root_messages = supervisor[:context][:data]["messages"]
    tool_results = root_messages.select { |m| m["role"] == "tool" && m["name"] == "delegate" }
    assert_equal 2, tool_results.length

    wait_until(message: "RunSupervisor sai do registro após concluir") { !runtime.active_run?(run_id) }
  end

  def test_cenario_fast_nao_dispara_falhas_e_ambos_os_subagentes_ficam_na_geracao_1
    runtime = new_runtime("scenario" => "fast")
    run_id = runtime.start_run("Objetivo simples")
    run = runtime.await(run_id, timeout: 8)

    assert_equal "completed", run[:status]
    assert_includes run[:result], "Relatório do pesquisador"
    assert_includes run[:result], "Texto do redator"

    snapshot = store_snapshot(run_id)
    subagents = snapshot[:agents].reject { |a| a[:role] == "supervisor" }
    assert_equal %w[pesquisador redator], subagents.map { |a| a[:name] }.sort
    subagents.each do |agent|
      assert_equal "completed", agent[:status]
      assert_equal 1, agent[:generation]
      assert_equal 0, agent[:restart_count]
    end
    assert_empty events_of(snapshot, "subagent_crashed")
    assert_equal 2, events_of(snapshot, "subagent_completed").length
    assert_equal 2, events_of(snapshot, "delegate_resolved").length
    assert_equal 1, events_of(snapshot, "run_completed").length
  end

  def test_always_fail_esgota_orcamento_dos_subagentes_e_supervisor_conclui_com_fallback
    runtime = new_runtime("scenario" => "always_fail", "max_restarts" => 2)
    run_id = runtime.start_run("Objetivo que falha nos subagentes")
    run = runtime.await(run_id, timeout: 10)

    assert_equal "completed", run[:status], run[:error]
    assert_includes run[:result], "fallback"
    assert_includes run[:result], "orçamento de reinícios esgotado"

    snapshot = store_snapshot(run_id)
    supervisor = snapshot[:agents].find { |a| a[:name] == "supervisor" }
    assert_equal "completed", supervisor[:status]
    assert_equal 1, supervisor[:generation]

    %w[pesquisador redator].each do |name|
      agent = snapshot[:agents].find { |a| a[:name] == name }
      assert_equal "failed", agent[:status], name
      assert_equal 3, agent[:generation], name
      assert_equal 2, agent[:restart_count], name
      assert_includes agent[:error], "orçamento de reinícios esgotado"

      assert_equal 3, events_of(snapshot, "subagent_crashed", agent_name: name).length
      assert_equal 2, events_of(snapshot, "subagent_restart_scheduled", agent_name: name).length
      assert_equal 3, events_of(snapshot, "subagent_spawned", agent_name: name).length
      assert_equal 1, events_of(snapshot, "subagent_failed", agent_name: name).length
      assert_empty events_of(snapshot, "tool_executed", agent_name: name)
    end
  end

  def test_await_timeout_e_validacoes_de_configuracao
    runtime = new_runtime("scenario" => "slow", "latency_ms" => 500)
    run_id = runtime.start_run("Objetivo demorado")
    assert_raises(SupervisedAgents::Runtime::TimeoutError) { runtime.await(run_id, timeout: 0.05) }

    assert_raises(ArgumentError) { runtime.start_run("   ") }
    assert_raises(ArgumentError) { runtime.start_run("x", config: { "provider" => "desconhecido" }) }
    assert_raises(ArgumentError) { runtime.start_run("x", config: { "max_restarts" => -1 }) }
    assert_raises(ArgumentError) { runtime.start_run("x", config: { "max_steps" => 0 }) }
    assert_raises(ArgumentError) { runtime.start_run("x", config: { "base_backoff_ms" => 0 }) }
    assert_raises(ArgumentError) { runtime.start_run("x", config: { "latency_ms" => "abc" }) }
  end

  def test_resume_retoma_run_abandonado_e_nao_repete_passos_ja_commitados
    runtime1 = new_runtime("scenario" => "slow", "latency_ms" => 160, "base_backoff_ms" => 5, "max_backoff_ms" => 20)
    run_id = runtime1.start_run("Retomar após queda do processo")
    wait_for_event(type: "llm_requested", run_id: run_id, agent_name: "pesquisador",
                   payload: { "step" => 2, "generation" => 1 }, timeout: 8)

    # Encerra os atores sem shutdown gracioso: o banco fica como se o processo
    # tivesse morrido (run "running", subagente "running").
    runtime1.shutdown
    before = store_snapshot(run_id)
    assert_equal "running", before[:run][:status]
    assert_equal 1, events_of(before, "tool_executed", agent_name: "pesquisador").length
    assert_equal 1, before[:agents].find { |a| a[:name] == "pesquisador" }[:generation]

    runtime2 = new_runtime("scenario" => "slow", "latency_ms" => 20)
    started = runtime2.resume
    assert_equal [run_id], started
    run = runtime2.await(run_id, timeout: 8)

    assert_equal "completed", run[:status], run[:error]
    assert_includes run[:result], "geração 2"
    assert_includes run[:result], "nota preservada"

    after = store_snapshot(run_id)
    pesquisador = after[:agents].find { |a| a[:name] == "pesquisador" }
    supervisor = after[:agents].find { |a| a[:name] == "supervisor" }
    assert_equal 2, pesquisador[:generation]
    assert_equal 0, pesquisador[:restart_count]
    assert_equal 2, supervisor[:generation]
    assert_equal 1, events_of(after, "tool_executed", agent_name: "pesquisador").length
    assert_includes after[:events].map { |e| e[:type] }, "run_resumed"

    # Já concluído: nada mais a retomar.
    assert_empty runtime2.resume
  end

  def test_shutdown_imediatamente_apos_start_nao_propaga_excecao
    12.times do |i|
      runtime = new_runtime
      runtime.start_run("Shutdown imediato #{i}")
      runtime.shutdown
    end
  end

  def test_configuracao_padrao_do_runtime_e_mesclada_sem_mutar_a_base
    base = { "provider" => "mock", "scenario" => "fast", "max_restarts" => 1 }
    runtime = SupervisedAgents::Runtime.new(db_path: @db_path, config: base)
    @runtimes << runtime

    assert_equal "fast", runtime.default_config["scenario"]
    assert_equal 1, runtime.default_config["max_restarts"]
    assert_equal 12, runtime.default_config["max_steps"]

    run_id = runtime.start_run("x", config: { "max_restarts" => 0 })
    run = store_run(run_id)
    assert_equal 0, run[:config]["max_restarts"]
    assert_equal 12, run[:config]["max_steps"]
    assert_match(/\Ases_[0-9a-f]{24}\z/, run[:config]["session_id"])
    assert_equal 1, runtime.default_config["max_restarts"]
  end
end
