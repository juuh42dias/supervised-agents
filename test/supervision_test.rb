# frozen_string_literal: true

require_relative "test_helper"

class SupervisionTest < Minitest::Test
  include TestHelpers

  def test_sigusr1_interrompe_subagente_e_supervisor_faz_spawn_do_contexto
    runtime = new_runtime("scenario" => "slow", "latency_ms" => 220, "base_backoff_ms" => 10, "max_backoff_ms" => 30)
    run_id = runtime.start_run("Interromper subagente com SIGUSR1")
    wait_for_event(type: "llm_requested", run_id: run_id, agent_name: "pesquisador",
                   payload: { "step" => 2, "generation" => 1 }, timeout: 8)

    runtime.handle_os_signal("SIGUSR1")
    run = runtime.await(run_id, timeout: 10)

    assert_equal "completed", run[:status], run[:error]
    assert_includes run[:result], "geração 2"
    assert_includes run[:result], "nota preservada"

    snapshot = store_snapshot(run_id)
    pesquisador = snapshot[:agents].find { |a| a[:name] == "pesquisador" }
    redator = snapshot[:agents].find { |a| a[:name] == "redator" }
    supervisor = snapshot[:agents].find { |a| a[:name] == "supervisor" }

    assert_equal 2, pesquisador[:generation]
    assert_equal 1, pesquisador[:restart_count]
    assert_equal "completed", pesquisador[:status]
    assert_equal 1, redator[:generation]
    assert_equal 0, redator[:restart_count]
    assert_equal 1, supervisor[:generation]

    signal = events_of(snapshot, "signal_received", agent_name: "supervisor").first
    assert_equal "SIGUSR1", signal[:payload]["signal"]
    assert_equal "subagents", signal[:payload]["target"]

    interrupt = events_of(snapshot, "signal_interrupt").first
    assert_equal ["pesquisador"], interrupt[:payload]["agents"]

    crash = events_of(snapshot, "subagent_crashed", agent_name: "pesquisador").first
    assert_includes crash[:payload]["reason"], "SIGUSR1"

    spawned = events_of(snapshot, "subagent_spawned", agent_name: "pesquisador")
                   .map { |e| [e[:payload]["generation"], e[:payload]["mode"]] }
    assert_equal [[1, "initial"], [2, "respawn"]], spawned
    assert_equal 1, events_of(snapshot, "tool_executed", agent_name: "pesquisador").length
    assert_equal 2, pesquisador[:context][:step]
    assert_equal 2, pesquisador[:context][:generation]
  end

  def test_sigusr2_interrompe_agente_supervisor_e_run_supervisor_reinicia_tudo_do_contexto
    runtime = new_runtime("scenario" => "slow", "latency_ms" => 220, "base_backoff_ms" => 10, "max_backoff_ms" => 30)
    run_id = runtime.start_run("Interromper supervisor com SIGUSR2")
    wait_for_event(type: "llm_requested", run_id: run_id, agent_name: "pesquisador",
                   payload: { "step" => 2, "generation" => 1 }, timeout: 8)

    runtime.handle_os_signal("SIGUSR2")
    run = runtime.await(run_id, timeout: 10)

    assert_equal "completed", run[:status], run[:error]
    assert_includes run[:result], "geração 2"

    snapshot = store_snapshot(run_id)
    supervisor = snapshot[:agents].find { |a| a[:name] == "supervisor" }
    pesquisador = snapshot[:agents].find { |a| a[:name] == "pesquisador" }
    redator = snapshot[:agents].find { |a| a[:name] == "redator" }

    assert_equal 2, supervisor[:generation]
    assert_equal 1, supervisor[:restart_count]
    assert_equal "completed", supervisor[:status]

    # O subagente também foi interrompido junto com o supervisor e retomou do checkpoint.
    assert_equal 2, pesquisador[:generation]
    assert_equal 0, pesquisador[:restart_count]
    assert_equal "completed", pesquisador[:status]
    assert_equal 1, redator[:generation]
    assert_equal "completed", redator[:status]

    assert_equal 1, events_of(snapshot, "tool_executed", agent_name: "pesquisador").length
    assert_equal 1, events_of(snapshot, "supervisor_crashed", agent_name: "supervisor").length
    assert_equal 1, events_of(snapshot, "supervisor_restart_scheduled", agent_name: "supervisor").length

    spawns = events_of(snapshot, "supervisor_spawned", agent_name: "supervisor")
    assert_equal [[1, "initial"], [2, "respawn"]], spawns.map { |e| [e[:payload]["generation"], e[:payload]["mode"]] }

    sub_spawns = events_of(snapshot, "subagent_spawned", agent_name: "pesquisador")
    assert_equal [[1, "initial"], [2, "respawn"]], sub_spawns.map { |e| [e[:payload]["generation"], e[:payload]["mode"]] }

    signal = events_of(snapshot, "signal_received", agent_name: "supervisor").first
    assert_equal "SIGUSR2", signal[:payload]["signal"]
    assert_equal "supervisor", signal[:payload]["target"]
  end

  def test_crash_do_run_supervisor_e_reiniciado_pela_supervisao_de_topo_do_runtime
    runtime = new_runtime("scenario" => "slow", "latency_ms" => 250, "base_backoff_ms" => 10, "max_backoff_ms" => 20)
    run_id = runtime.start_run("Derrubar o RunSupervisor")
    wait_for_event(type: "llm_requested", run_id: run_id, agent_name: "pesquisador",
                   payload: { "step" => 2, "generation" => 1 }, timeout: 8)

    first_supervisor = runtime.run_supervisor(run_id)
    refute_nil first_supervisor
    assert first_supervisor.interrupt!(RuntimeError.new("falha do supervisor de topo"))

    run = runtime.await(run_id, timeout: 10)
    assert_equal "completed", run[:status], run[:error]
    assert_includes run[:result], "geração 2"

    snapshot = store_snapshot(run_id)
    supervisor = snapshot[:agents].find { |a| a[:name] == "supervisor" }
    pesquisador = snapshot[:agents].find { |a| a[:name] == "pesquisador" }

    assert_equal 2, supervisor[:generation]
    assert_equal 0, supervisor[:restart_count]
    assert_equal 2, pesquisador[:generation]
    assert_equal 0, pesquisador[:restart_count]
    assert_equal 1, events_of(snapshot, "tool_executed", agent_name: "pesquisador").length

    crashed = events_of(snapshot, "run_supervisor_crashed")
    assert_equal 1, crashed.length
    assert_equal 1, crashed.first[:payload]["attempt"]
    assert_includes crashed.first[:payload]["reason"], "falha do supervisor de topo"
    assert_equal 1, events_of(snapshot, "run_supervisor_restart_scheduled").length
    assert_equal 0, snapshot[:events].count { |e| e[:type] == "run_resumed" }
  end

  def test_orcamento_do_supervisor_de_topo_esgotado_falha_o_run
    runtime = new_runtime("scenario" => "slow", "latency_ms" => 600, "max_restarts" => 1,
                          "base_backoff_ms" => 5, "max_backoff_ms" => 10)
    run_id = runtime.start_run("Derrubar o RunSupervisor duas vezes")
    wait_for_event(type: "llm_requested", run_id: run_id, agent_name: "supervisor",
                   payload: { "step" => 1, "generation" => 1 }, timeout: 8)

    first = runtime.run_supervisor(run_id)
    assert first.interrupt!(RuntimeError.new("crash de topo 1"))

    second = wait_until(timeout: 4, interval: 0.005, message: "novo RunSupervisor após crash de topo") do
      current = runtime.run_supervisor(run_id)
      current if current && !current.equal?(first) && current.alive?
    end
    assert second.interrupt!(RuntimeError.new("crash de topo 2"))

    run = runtime.await(run_id, timeout: 8)
    assert_equal "failed", run[:status]
    assert_includes run[:error], "orçamento de reinícios do supervisor de execução esgotado"
    assert_includes run[:error], "crash de topo 2"

    snapshot = store_snapshot(run_id)
    root = snapshot[:agents].find { |a| a[:name] == "supervisor" }
    assert_equal "failed", root[:status]
    assert_includes root[:error], "orçamento de reinícios do supervisor de execução esgotado"

    crashed = events_of(snapshot, "run_supervisor_crashed")
    assert_equal [1, 2], crashed.map { |e| e[:payload]["attempt"] }
    assert_equal 1, events_of(snapshot, "run_supervisor_restart_scheduled").length
    failed = events_of(snapshot, "run_failed").last
    assert_equal "runtime_supervisor", failed[:payload]["source"]
  end

  def test_shutdown_impede_que_um_restart_de_topo_agendado_reviva_o_run
    runtime = new_runtime("scenario" => "slow", "latency_ms" => 1_200, "base_backoff_ms" => 40, "max_backoff_ms" => 80)
    run_id = runtime.start_run("Shutdown com restart de topo agendado")
    wait_for_event(type: "llm_requested", run_id: run_id, agent_name: "supervisor",
                   payload: { "step" => 1, "generation" => 1 }, timeout: 8)

    first = runtime.run_supervisor(run_id)
    assert first.interrupt!(RuntimeError.new("crash antes do shutdown"))
    wait_for_event(type: "run_supervisor_restart_scheduled", run_id: run_id, timeout: 3)

    runtime.shutdown
    sleep 0.15

    assert_nil runtime.run_supervisor(run_id)
    assert_empty runtime.active_run_ids
    assert_equal "running", store_run(run_id)[:status]
    assert_equal 1, events_of(store_snapshot(run_id), "run_supervisor_crashed").length
  end

  def test_orcamento_do_agente_supervisor_esgotado_com_max_restarts_zero
    runtime = new_runtime("scenario" => "slow", "latency_ms" => 400, "max_restarts" => 0)
    run_id = runtime.start_run("SIGUSR2 sem orçamento de reinício")
    wait_for_event(type: "llm_requested", run_id: run_id, agent_name: "pesquisador",
                   payload: { "step" => 2, "generation" => 1 }, timeout: 8)

    runtime.handle_os_signal("SIGUSR2")
    run = runtime.await(run_id, timeout: 8)

    assert_equal "failed", run[:status]
    assert_includes run[:error], "orçamento de reinícios do supervisor esgotado"
    assert_includes run[:error], "SIGUSR2"

    snapshot = store_snapshot(run_id)
    root = snapshot[:agents].find { |a| a[:name] == "supervisor" }
    sub = snapshot[:agents].find { |a| a[:name] == "pesquisador" }
    assert_equal "failed", root[:status]
    assert_equal 1, root[:generation]
    assert_equal 0, root[:restart_count]
    assert_equal "failed", sub[:status]

    types = snapshot[:events].map { |e| e[:type] }
    assert_includes types, "supervisor_crashed"
    assert_includes types, "supervisor_restart_budget_exhausted"
    assert_includes types, "run_failed"
    refute_includes types, "supervisor_restart_scheduled"
    supervisor_generations = events_of(snapshot, "supervisor_spawned", agent_name: "supervisor")
                              .map { |e| e[:payload]["generation"] }
    assert_equal [1], supervisor_generations, "não deveria haver spawn de uma geração 2 do supervisor"
  end
end
