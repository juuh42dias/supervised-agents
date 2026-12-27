# frozen_string_literal: true

require_relative "../test_helper"

# Prova ponta a ponta: processo SO real, sinais Unix reais, SQLite em disco e
# retomada por uma nova invocação do CLI.
class OSSignalsIntegrationTest < Minitest::Test
  include TestHelpers
  include CLITestHelpers

  def slow_run_args(db_path, latency_ms: 300)
    [
      "run", "Planejar café gelado para a cafeteria", "--scenario", "slow",
      "--latency-ms", latency_ms.to_s, "--base-backoff-ms", "15", "--max-backoff-ms", "60",
      "--max-restarts", "3", "--timeout", "30", "--db", db_path
    ]
  end

  def wait_for_pesquisador_step2(db_path)
    wait_for_event(
      type: "llm_requested", agent_name: "pesquisador",
      payload: { "step" => 2, "generation" => 1 }, db_path: db_path, timeout: 10
    )
  end

  def parse_json_output(stdout)
    JSON.parse(stdout)
  rescue JSON::ParserError => e
    raise Minitest::Assertion, "stdout não era JSON válido (#{e.message}):\n#{stdout}"
  end

  def test_sigusr1_no_processo_so_interrompe_subagente_e_nova_geracao_retoma_do_sqlite
    process = spawn_cli(*slow_run_args(@db_path))
    begin
      wait_for_pesquisador_step2(@db_path)
      Process.kill("USR1", process.pid)
      status = wait_for_exit(process, timeout: 15)
      stdout, stderr = drain_cli(process)

      assert status.success?, "exit=#{status.inspect}\nSTDOUT:\n#{stdout}\nSTDERR:\n#{stderr}"
      assert_equal "", stderr.strip
      assert_includes stdout, "Resultado final:"
      run_id = stdout[/^run_id=(run_[0-9a-f]+)$/, 1]
      assert run_id, "run_id não encontrado no stdout"

      snapshot = store_snapshot(run_id)
      assert_equal "completed", snapshot[:run][:status], snapshot[:run][:error]
      assert_includes snapshot[:run][:result], "geração 2"
      assert_includes snapshot[:run][:result], "nota preservada"

      pesquisador = snapshot[:agents].find { |a| a[:name] == "pesquisador" }
      redator = snapshot[:agents].find { |a| a[:name] == "redator" }
      supervisor = snapshot[:agents].find { |a| a[:name] == "supervisor" }
      assert_equal ["completed", 2, 1], [pesquisador[:status], pesquisador[:generation], pesquisador[:restart_count]]
      assert_equal ["completed", 1, 0], [redator[:status], redator[:generation], redator[:restart_count]]
      assert_equal 1, supervisor[:generation]

      signal = events_of(snapshot, "signal_received", agent_name: "supervisor").first
      assert_equal({ "signal" => "SIGUSR1", "target" => "subagents", "generation" => 1 },
                   signal[:payload].slice("signal", "target", "generation"))
      assert_equal 1, events_of(snapshot, "signal_interrupt").length
      crash = events_of(snapshot, "subagent_crashed", agent_name: "pesquisador").first
      assert_includes crash[:payload]["reason"], "SIGUSR1"

      spawns = events_of(snapshot, "subagent_spawned", agent_name: "pesquisador")
      assert_equal [[1, "initial"], [2, "respawn"]],
                   spawns.map { |e| [e[:payload]["generation"], e[:payload]["mode"]] }

      # A nota do passo 1 foi persistida antes do sinal e não foi refeita.
      assert_equal 1, events_of(snapshot, "tool_executed", agent_name: "pesquisador").length
      requests = events_of(snapshot, "llm_requested", agent_name: "pesquisador")
                     .map { |e| e[:payload].slice("step", "generation") }
      assert_equal 1, requests.count { |p| p == { "step" => 1, "generation" => 1 } }
      assert_equal 1, requests.count { |p| p == { "step" => 2, "generation" => 1 } }
      assert_equal 1, requests.count { |p| p == { "step" => 2, "generation" => 2 } }
    ensure
      cleanup_cli(process)
    end
  end

  def test_sigusr2_no_processo_so_interrompe_supervisor_e_run_supervisor_reinicia_do_contexto
    process = spawn_cli(*slow_run_args(@db_path))
    begin
      wait_for_pesquisador_step2(@db_path)
      Process.kill("USR2", process.pid)
      status = wait_for_exit(process, timeout: 15)
      stdout, stderr = drain_cli(process)

      assert status.success?, "exit=#{status.inspect}\nSTDOUT:\n#{stdout}\nSTDERR:\n#{stderr}"
      assert_equal "", stderr.strip
      run_id = stdout[/^run_id=(run_[0-9a-f]+)$/, 1]
      assert run_id

      snapshot = store_snapshot(run_id)
      assert_equal "completed", snapshot[:run][:status], snapshot[:run][:error]
      assert_includes snapshot[:run][:result], "geração 2"

      supervisor = snapshot[:agents].find { |a| a[:name] == "supervisor" }
      pesquisador = snapshot[:agents].find { |a| a[:name] == "pesquisador" }
      redator = snapshot[:agents].find { |a| a[:name] == "redator" }
      assert_equal ["completed", 2, 1], [supervisor[:status], supervisor[:generation], supervisor[:restart_count]]
      assert_equal ["completed", 2, 0], [pesquisador[:status], pesquisador[:generation], pesquisador[:restart_count]]
      assert_equal ["completed", 1, 0], [redator[:status], redator[:generation], redator[:restart_count]]

      signal = events_of(snapshot, "signal_received", agent_name: "supervisor").first
      assert_equal({ "signal" => "SIGUSR2", "target" => "supervisor" },
                   signal[:payload].slice("signal", "target"))
      assert_equal 1, events_of(snapshot, "supervisor_crashed", agent_name: "supervisor").length
      assert_equal 1, events_of(snapshot, "supervisor_restart_scheduled", agent_name: "supervisor").length
      supervisor_spawns = events_of(snapshot, "supervisor_spawned", agent_name: "supervisor")
                              .map { |e| [e[:payload]["generation"], e[:payload]["mode"]] }
      assert_equal [[1, "initial"], [2, "respawn"]], supervisor_spawns
      sub_spawns = events_of(snapshot, "subagent_spawned", agent_name: "pesquisador")
                       .map { |e| [e[:payload]["generation"], e[:payload]["mode"]] }
      assert_equal [[1, "initial"], [2, "respawn"]], sub_spawns

      assert_equal 1, events_of(snapshot, "tool_executed", agent_name: "pesquisador").length
    ensure
      cleanup_cli(process)
    end
  end

  def test_sigterm_faz_shutdown_gracioso_e_resume_continua_do_checkpoint
    process = spawn_cli(*slow_run_args(@db_path))
    run_id = nil
    begin
      wait_for_pesquisador_step2(@db_path)
      run_id = wait_for_run_id(db_path: @db_path)
      Process.kill("TERM", process.pid)
      status = wait_for_exit(process, timeout: 10)
      stdout, stderr = drain_cli(process)

      assert status.success?, "exit=#{status.inspect}\nSTDOUT:\n#{stdout}\nSTDERR:\n#{stderr}"
      assert_equal "", stderr.strip
      assert_includes stdout, "Execução interrompida por SIGTERM"
      assert_includes stdout, "supervised-agents resume #{run_id}"
    ensure
      cleanup_cli(process)
    end

    interrupted = store_snapshot(run_id)
    assert_equal "interrupted", interrupted[:run][:status]
    assert_equal "interrupted", interrupted[:agents].find { |a| a[:name] == "supervisor" }[:status]
    assert_equal "interrupted", interrupted[:agents].find { |a| a[:name] == "pesquisador" }[:status]
    assert_includes interrupted[:events].map { |e| e[:type] }, "shutdown_requested"
    assert_equal 1, events_of(interrupted, "tool_executed", agent_name: "pesquisador").length
    assert_equal 1, interrupted[:agents].find { |a| a[:name] == "pesquisador" }[:generation]

    resumed_process = spawn_cli("resume", run_id, "--db", @db_path, "--timeout", "30", "--json")
    result = collect_cli(resumed_process, timeout: 25)
    assert result.status.success?, "exit=#{result.status.inspect}\nSTDOUT:\n#{result.stdout}\nSTDERR:\n#{result.stderr}"
    assert_equal "", result.stderr.strip

    payload = parse_json_output(result.stdout)
    assert_equal [run_id], payload["resumed"]
    run_payload = payload["runs"].first
    assert_equal "completed", run_payload["run"]["status"], run_payload["run"]["error"]
    assert_includes run_payload["run"]["result"], "geração 2"
    assert_includes run_payload["run"]["result"], "nota preservada"

    final = store_snapshot(run_id)
    pesquisador = final[:agents].find { |a| a[:name] == "pesquisador" }
    redator = final[:agents].find { |a| a[:name] == "redator" }
    supervisor = final[:agents].find { |a| a[:name] == "supervisor" }
    assert_equal ["completed", 2, 0], [pesquisador[:status], pesquisador[:generation], pesquisador[:restart_count]]
    assert_equal ["completed", 2, 0], [supervisor[:status], supervisor[:generation], supervisor[:restart_count]]
    assert_equal ["completed", 1, 0], [redator[:status], redator[:generation], redator[:restart_count]]
    assert_equal 1, events_of(final, "tool_executed", agent_name: "pesquisador").length
    assert_equal 1, events_of(final, "run_resumed").length
    # O run não foi recriado: mesmo run_id e histórico único.
    assert_equal 1, final[:events].count { |e| e[:type] == "run_created" }
    assert_equal 1, final[:events].count { |e| e[:type] == "run_completed" }
  end

  def test_sigkill_crash_abrupto_e_retomado_por_resume_no_novo_processo
    process = spawn_cli(*slow_run_args(@db_path))
    run_id = nil
    begin
      wait_for_pesquisador_step2(@db_path)
      run_id = wait_for_run_id(db_path: @db_path)
      Process.kill("KILL", process.pid)
      status = wait_for_exit(process, timeout: 8)
      assert status.signaled?, "processo deveria ter sido morto por sinal (status=#{status.inspect})"
      assert_equal Signal.list["KILL"], status.termsig
      drain_cli(process)
    ensure
      cleanup_cli(process)
    end

    # O SO matou o processo no meio da chamada de LLM do passo 2. O que já foi
    # commitado (nota do passo 1) continua no SQLite; o run segue "running".
    crashed = store_snapshot(run_id)
    assert_equal "running", crashed[:run][:status]
    pesquisador = crashed[:agents].find { |a| a[:name] == "pesquisador" }
    assert_equal "running", pesquisador[:status]
    assert_equal 1, pesquisador[:generation]
    assert_equal 1, events_of(crashed, "tool_executed", agent_name: "pesquisador").length
    assert_equal 1, crashed[:agents].find { |a| a[:name] == "supervisor" }[:generation]

    resumed_process = spawn_cli("resume", run_id, "--db", @db_path, "--timeout", "30", "--json")
    result = collect_cli(resumed_process, timeout: 25)
    assert result.status.success?, "exit=#{result.status.inspect}\nSTDOUT:\n#{result.stdout}\nSTDERR:\n#{result.stderr}"
    assert_equal "", result.stderr.strip

    payload = parse_json_output(result.stdout)
    assert_equal [run_id], payload["resumed"]
    assert_equal "completed", payload["runs"].first["run"]["status"], payload["runs"].first["run"]["error"]

    final = store_snapshot(run_id)
    assert_equal "completed", final[:run][:status], final[:run][:error]
    assert_includes final[:run][:result], "geração 2"
    assert_includes final[:run][:result], "nota preservada"

    pesquisador = final[:agents].find { |a| a[:name] == "pesquisador" }
    redator = final[:agents].find { |a| a[:name] == "redator" }
    supervisor = final[:agents].find { |a| a[:name] == "supervisor" }
    assert_equal ["completed", 2, 0], [pesquisador[:status], pesquisador[:generation], pesquisador[:restart_count]]
    assert_equal ["completed", 2, 0], [supervisor[:status], supervisor[:generation], supervisor[:restart_count]]
    assert_equal ["completed", 1, 0], [redator[:status], redator[:generation], redator[:restart_count]]

    # Mesmo após SIGKILL, o passo 1 (nota) não foi refeito.
    assert_equal 1, events_of(final, "tool_executed", agent_name: "pesquisador").length
    types = final[:events].map { |e| e[:type] }
    assert_includes types, "run_resumed"
    assert_equal 1, types.count("run_created")
    assert_equal 1, types.count("run_completed")
    spawn_gens = events_of(final, "subagent_spawned", agent_name: "pesquisador")
                 .map { |e| e[:payload].slice("generation", "mode") }
    assert_equal [
      { "generation" => 1, "mode" => "initial" },
      { "generation" => 2, "mode" => "respawn" }
    ], spawn_gens
    # O supervisor do novo processo foi uma nova geração (recovery), sem consumir restart_count.
    root_spawns = events_of(final, "supervisor_spawned", agent_name: "supervisor")
                  .map { |e| e[:payload].slice("generation", "mode") }
    assert_equal [
      { "generation" => 1, "mode" => "initial" },
      { "generation" => 2, "mode" => "respawn" }
    ], root_spawns
  end
end
