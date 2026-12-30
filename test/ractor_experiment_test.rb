# frozen_string_literal: true

require_relative "test_helper"
require_relative "../experiments/ractor/lib/ractor_runtime"

# Testes do experimento Ractor (docs/RACTOR_EXPERIMENT.md).
# Requerem Ruby 4.0+ (Ractor::Port) e sqlite3 >= 2.12 (Ractor-safe).
class RactorExperimentTest < Minitest::Test
  include TestHelpers

  RactorExp = SupervisedAgents::RactorExperiment

  def setup
    skip "experimento Ractor é SQLite-only" if postgres_test_mode?

    super
  end

  def teardown
    @dispatcher&.uninstall!
    @ractor_runtimes&.reverse_each do |runtime|
      runtime.shutdown(grace: 4)
    rescue StandardError
      nil
    end
    wait_until(timeout: 6, interval: 0.02, message: "todos os Ractors do teste terminarem") { Ractor.count == 1 }
    super
  end

  def new_ractor_runtime(overrides = {})
    config = FAST_CONFIG.merge(overrides.transform_keys(&:to_s))
    runtime = RactorExp::Runtime.new(db_path: @db_path, config: config)
    (@ractor_runtimes ||= []) << runtime
    runtime
  end

  def test_demo_em_ractor_conclui_com_crash_e_retomada_do_contexto
    runtime = new_ractor_runtime("scenario" => "demo", "latency_ms" => 0)
    run_id = runtime.start_run("Planeje um café gelado com Ractors")
    run = runtime.await(run_id, timeout: 10)

    assert_equal "completed", run[:status], run[:error]
    assert_includes run[:result], "geração 2"
    assert_includes run[:result], "nota preservada"

    snapshot = store_snapshot(run_id)
    supervisor = snapshot[:agents].find { |agent| agent[:name] == "supervisor" }
    pesquisador = snapshot[:agents].find { |agent| agent[:name] == "pesquisador" }
    redator = snapshot[:agents].find { |agent| agent[:name] == "redator" }

    assert_equal ["completed", 1, 0], [supervisor[:status], supervisor[:generation], supervisor[:restart_count]]
    assert_equal ["completed", 2, 1], [pesquisador[:status], pesquisador[:generation], pesquisador[:restart_count]]
    assert_equal ["completed", 1, 0], [redator[:status], redator[:generation], redator[:restart_count]]

    assert_equal 1, events_of(snapshot, "subagent_crashed", agent_name: "pesquisador").length
    assert_equal 1, events_of(snapshot, "tool_executed", agent_name: "pesquisador").length
    spawned = events_of(snapshot, "subagent_spawned", agent_name: "pesquisador")
                  .map { |event| [event[:payload]["generation"], event[:payload]["mode"]] }
    assert_equal [[1, "initial"], [2, "respawn"]], spawned

    requests = events_of(snapshot, "llm_requested", agent_name: "pesquisador")
                   .map { |event| event[:payload].slice("step", "generation") }
    assert_equal 1, requests.count { |p| p == { "step" => 1, "generation" => 1 } }
    assert_equal 0, requests.count { |p| p == { "step" => 1, "generation" => 2 } }
    assert_equal 2, pesquisador[:context][:step]
    assert_equal 2, pesquisador[:context][:generation]
    assert_equal [], pesquisador[:context][:data]["pending"]

    runtime.shutdown(grace: 4)
    wait_until(timeout: 4, interval: 0.02, message: "Ractors encerrarem após conclusão") { Ractor.count == 1 }
  end

  def test_sigusr1_real_interrompe_subagente_ractor_e_respawn_retoma_contexto
    runtime = new_ractor_runtime("scenario" => "slow", "latency_ms" => 180, "base_backoff_ms" => 10, "max_backoff_ms" => 40)
    @dispatcher = SupervisedAgents::Signals.install!(runtime)
    run_id = runtime.start_run("SIGUSR1 em subagente Ractor")

    wait_for_event(type: "llm_requested", run_id: run_id, agent_name: "pesquisador",
                   payload: { "step" => 2, "generation" => 1 }, timeout: 8)
    Process.kill("USR1", Process.pid)

    run = runtime.await(run_id, timeout: 10)
    assert_equal "completed", run[:status], run[:error]
    assert_includes run[:result], "geração 2"

    snapshot = store_snapshot(run_id)
    supervisor = snapshot[:agents].find { |agent| agent[:name] == "supervisor" }
    pesquisador = snapshot[:agents].find { |agent| agent[:name] == "pesquisador" }
    redator = snapshot[:agents].find { |agent| agent[:name] == "redator" }

    assert_equal ["completed", 1], [supervisor[:status], supervisor[:generation]]
    assert_equal ["completed", 2, 1], [pesquisador[:status], pesquisador[:generation], pesquisador[:restart_count]]
    assert_equal ["completed", 1, 0], [redator[:status], redator[:generation], redator[:restart_count]]

    signal = events_of(snapshot, "signal_received", agent_name: "supervisor").first
    assert_equal "SIGUSR1", signal[:payload]["signal"]
    crash = events_of(snapshot, "subagent_crashed", agent_name: "pesquisador").first
    assert_includes crash[:payload]["reason"], "SIGUSR1"
    assert_equal 1, events_of(snapshot, "tool_executed", agent_name: "pesquisador").length
    assert_equal 2, pesquisador[:context][:step]
    assert_equal 2, pesquisador[:context][:generation]
  end

  def test_sigusr2_apos_subagentes_concluirem_interrompe_supervisor_e_retoma_contexto
    runtime = new_ractor_runtime("scenario" => "slow", "latency_ms" => 180, "base_backoff_ms" => 10, "max_backoff_ms" => 40)
    run_id = runtime.start_run("SIGUSR2 no supervisor Ractor com contexto pré-carregado")

    # Espera os dois subagentes concluírem e o supervisor iniciar a chamada
    # final (geração 1) já com os resultados persistidos no contexto.
    wait_until(timeout: 8, interval: 0.01, message: "supervisor chamar LLM após subagentes concluírem") do
      snapshot = store_snapshot(run_id)
      completed = snapshot[:events].select { |event| event[:type] == "subagent_completed" }
      next false if completed.length < 2

      last_completed = completed.map { |event| event[:id] }.max
      root_id = snapshot[:agents].find { |agent| agent[:name] == "supervisor" }[:id]
      snapshot[:events].any? do |event|
        event[:type] == "llm_requested" && event[:agent_id] == root_id &&
          event[:payload]["generation"].to_i == 1 && event[:id] > last_completed
      end
    end

    runtime.handle_os_signal("SIGUSR2")
    run = runtime.await(run_id, timeout: 10)

    assert_equal "completed", run[:status], run[:error]
    assert_includes run[:result], "Relatório do pesquisador"
    assert_includes run[:result], "Texto do redator"

    snapshot = store_snapshot(run_id)
    root = snapshot[:agents].find { |agent| agent[:name] == "supervisor" }
    subagents = snapshot[:agents].reject { |agent| agent[:name] == "supervisor" }

    # No experimento Ractor, o coordenador faz a supervisão de topo: a morte
    # do Ractor supervisor é registrada como run_supervisor_crashed.
    assert_equal "completed", root[:status]
    assert_equal 2, root[:generation]
    assert_equal 0, root[:restart_count]
    subagents.each do |agent|
      assert_equal "completed", agent[:status], agent[:name]
      assert_equal 1, agent[:generation], "#{agent[:name]} não deveria ter sido respawnado após concluir"
    end

    crashed = events_of(snapshot, "run_supervisor_crashed").first
    assert_includes crashed[:payload]["reason"], "SIGUSR2"
    assert_equal 1, events_of(snapshot, "run_supervisor_restart_scheduled").length
    spawns = events_of(snapshot, "supervisor_spawned", agent_name: "supervisor")
             .map { |event| [event[:payload]["generation"], event[:payload]["mode"]] }
    assert_equal [[1, "initial"], [2, "respawn"]], spawns

    assert_equal 1, events_of(snapshot, "tool_executed", agent_name: "pesquisador").length
    assert_equal 1, events_of(snapshot, "tool_executed", agent_name: "redator").length

    tool_messages = root[:context][:data]["messages"].select { |message| message["role"] == "tool" && message["name"] == "delegate" }
    assert_equal 2, tool_messages.length
    tool_messages.each do |message|
      parsed = JSON.parse(message["content"])
      assert parsed["ok"], "resultado de delegate deveria estar ok: #{parsed.inspect}"
      refute_empty parsed["result"].to_s
    end
  end

  def test_crash_inesperado_do_ractor_supervisor_e_reiniciado_pelo_coordenador
    runtime = new_ractor_runtime("scenario" => "slow", "latency_ms" => 180, "base_backoff_ms" => 10, "max_backoff_ms" => 40)
    run_id = runtime.start_run("Crash inesperado do supervisor Ractor")
    wait_for_event(type: "llm_requested", run_id: run_id, agent_name: "pesquisador",
                   payload: { "step" => 2, "generation" => 1 }, timeout: 8)

    handle = runtime.supervisor_handle(run_id)
    assert handle, "deveria haver um Ractor supervisor ativo"
    assert handle.send_message({ type: :bogus })

    run = runtime.await(run_id, timeout: 10)
    assert_equal "completed", run[:status], run[:error]
    assert_includes run[:result], "geração 2"

    snapshot = store_snapshot(run_id)
    root = snapshot[:agents].find { |agent| agent[:name] == "supervisor" }
    assert_equal ["completed", 2], [root[:status], root[:generation]]
    crashed = events_of(snapshot, "run_supervisor_crashed").first
    assert_includes crashed[:payload]["reason"], "EngineError"
  end

  def test_sigterm_e_resume_em_novo_ractor_runtime
    runtime = new_ractor_runtime("scenario" => "slow", "latency_ms" => 180, "base_backoff_ms" => 10, "max_backoff_ms" => 40)
    run_id = runtime.start_run("SIGTERM e resume com Ractors")
    wait_for_event(type: "llm_requested", run_id: run_id, agent_name: "pesquisador",
                   payload: { "step" => 2, "generation" => 1 }, timeout: 8)

    runtime.handle_os_signal("SIGTERM")
    interrupted = runtime.await(run_id, timeout: 6)
    assert_equal "interrupted", interrupted[:status]
    assert_equal "SIGTERM", runtime.shutdown_signal
    runtime.shutdown(grace: 4)
    wait_until(timeout: 4, interval: 0.02, message: "Ractors encerrarem após SIGTERM") { Ractor.count == 1 }

    before = store_snapshot(run_id)
    assert_equal "interrupted", before[:agents].find { |a| a[:name] == "pesquisador" }[:status]
    assert_equal 1, events_of(before, "tool_executed", agent_name: "pesquisador").length

    resumed_runtime = new_ractor_runtime("scenario" => "fast")
    assert_equal [run_id], resumed_runtime.resume
    run = resumed_runtime.await(run_id, timeout: 10)
    assert_equal "completed", run[:status], run[:error]
    assert_includes run[:result], "geração 2"
    assert_includes run[:result], "nota preservada"

    snapshot = store_snapshot(run_id)
    supervisor = snapshot[:agents].find { |agent| agent[:name] == "supervisor" }
    pesquisador = snapshot[:agents].find { |agent| agent[:name] == "pesquisador" }
    redator = snapshot[:agents].find { |agent| agent[:name] == "redator" }
    assert_equal ["completed", 2, 0], [supervisor[:status], supervisor[:generation], supervisor[:restart_count]]
    assert_equal ["completed", 2, 0], [pesquisador[:status], pesquisador[:generation], pesquisador[:restart_count]]
    assert_equal ["completed", 1, 0], [redator[:status], redator[:generation], redator[:restart_count]]
    assert_equal 1, events_of(snapshot, "tool_executed", agent_name: "pesquisador").length
    assert_equal 1, events_of(snapshot, "tool_executed", agent_name: "redator").length
    assert_equal 1, events_of(snapshot, "run_resumed").length
    assert_empty resumed_runtime.resume
  end

  def test_orcamento_esgotado_em_ractors_gera_fallback
    runtime = new_ractor_runtime("scenario" => "always_fail", "max_restarts" => 1, "base_backoff_ms" => 5, "max_backoff_ms" => 20)
    run_id = runtime.start_run("Sempre falha com Ractors")
    run = runtime.await(run_id, timeout: 10)

    assert_equal "completed", run[:status], run[:error]
    assert_includes run[:result], "fallback"
    assert_includes run[:result], "orçamento de reinícios esgotado"

    snapshot = store_snapshot(run_id)
    %w[pesquisador redator].each do |name|
      agent = snapshot[:agents].find { |a| a[:name] == name }
      assert_equal ["failed", 2, 1], [agent[:status], agent[:generation], agent[:restart_count]], name
      assert_equal 1, events_of(snapshot, "subagent_failed", agent_name: name).length
    end
  end
end
