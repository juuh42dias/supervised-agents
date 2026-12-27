# frozen_string_literal: true

require_relative "test_helper"
require "stringio"

class CLITest < Minitest::Test
  include TestHelpers

  def run_cli(*argv)
    out = StringIO.new
    err = StringIO.new
    code = SupervisedAgents::CLI.run(argv, out: out, err: err, install_signals: false)
    [code, out.string, err.string]
  end

  def test_demo_roda_ponta_a_ponta_remove_banco_temporario_e_mostra_retomada
    code, out, err = run_cli("demo", "--latency-ms", "0")

    assert_equal 0, code, "stderr: #{err}\nstdout:\n#{out}"
    assert_equal "", err
    assert_includes out, "supervised-agents demo"
    assert_includes out, "subagent_crashed"
    assert_includes out, "subagent_restart_scheduled"
    assert_includes out, "subagent_spawned"
    assert_includes out, "run_completed"
    assert_includes out, "Resultado final:"
    assert_includes out, "geração 2"
    assert_includes out, "nota preservada"
    assert_includes out, "passo 1 não foi refeito"
    assert_includes out, "pesquisador: status=completed geração=2 reinícios=1"
    assert_includes out, "redator: status=completed geração=1 reinícios=0"
    refute_includes out, "Banco preservado"

    db_path = out[/^SQLite: (.+)$/, 1]
    assert db_path
    refute File.exist?(File.dirname(db_path)), "diretório temporário da demo deveria ter sido removido"
  end

  def test_run_json_status_inspect_e_resume_sem_pendencias
    code, out, err = run_cli("run", "Objetivo via CLI", "--db", @db_path, "--scenario", "fast",
                             "--latency-ms", "0", "--json")
    assert_equal 0, code, "stderr: #{err}\nstdout:\n#{out}"
    assert_equal "", err

    payload = JSON.parse(out)
    run = payload["run"]
    run_id = run["id"]
    assert_equal "completed", run["status"]
    assert_equal "fast", run["config"]["scenario"]
    assert_equal %w[pesquisador redator supervisor], payload["agents"].map { |a| a["name"] }.sort
    assert_equal 1, payload["events"].count { |e| e["type"] == "run_completed" }
    refute_includes out, "run_id=", "--json deve produzir stdout limpo (somente JSON)"

    code, out, err = run_cli("inspect", run_id, "--db", @db_path, "--json")
    assert_equal 0, code, err
    inspected = JSON.parse(out)
    assert_equal run_id, inspected["run"]["id"]
    assert_equal 3, inspected["agents"].length
    assert inspected["agents"].all? { |agent| agent.key?("context") }

    code, out, err = run_cli("status", "--db", @db_path, "--json")
    assert_equal 0, code, err
    runs = JSON.parse(out)
    assert_equal [run_id], runs.map { |r| r["id"] }
    assert_equal "completed", runs.first["status"]

    code, out, err = run_cli("status", run_id, "--db", @db_path)
    assert_equal 0, code, err
    assert_includes out, "Run #{run_id} — completed"
    assert_includes out, "objetivo: Objetivo via CLI"
    assert_includes out, "pesquisador [subagent] status=completed geração=1 reinícios=0"
    assert_includes out, "supervisor [supervisor] status=completed geração=1 reinícios=0"

    code, out, err = run_cli("inspect", run_id, "--db", @db_path)
    assert_equal 0, code, err
    assert_includes out, "Linha do tempo"
    assert_includes out, "run_completed"

    code, out, err = run_cli("resume", run_id, "--db", @db_path)
    assert_equal 0, code, err
    assert_includes out, "Nada a retomar para #{run_id}"

    code, out, err = run_cli("resume", "--db", @db_path)
    assert_equal 0, code, err
    assert_includes out, "Nenhuma execução pendente."

    code, out, err = run_cli("resume", "--db", @db_path, "--json")
    assert_equal 0, code, err
    assert_equal({ "resumed" => [], "runs" => [] }, JSON.parse(out))
  end

  def test_run_que_falha_sai_com_codigo_1_e_mostra_erro
    code, out, err = run_cli("run", "Forçar falha", "--db", @db_path, "--scenario", "fast",
                             "--max-steps", "1", "--latency-ms", "0")
    assert_equal 1, code
    assert_equal "", err
    assert_includes out, "Execução falhou (failed)"
    assert_includes out, "limite de max_steps (1)"
    assert_includes out, "subagent_failed"
    assert_includes out, "run_failed"

    run_id = out[/^run_id=(run_[0-9a-f]+)$/, 1]
    snapshot = store_snapshot(run_id)
    assert_equal "failed", snapshot[:run][:status]
    assert_includes snapshot[:run][:error], "limite de max_steps (1) atingido no agente supervisor"
  end

  def test_demo_com_db_persistente_e_comandos_de_erro
    code, out, err = run_cli("demo", "--db", @db_path, "--latency-ms", "0")
    assert_equal 0, code, err
    assert File.exist?(@db_path)
    assert_includes out, "Banco preservado em: #{@db_path}"

    code, out, err = run_cli("status", "--db", @db_path)
    assert_equal 0, code, err
    assert_includes out, "completed"

    code, out, err = run_cli("status", "--db", File.join(@tmp_root, "nao_existe.db"))
    assert_equal 1, code
    assert_includes err, "banco SQLite não encontrado"

    code, out, err = run_cli("run", "--db", @db_path)
    assert_equal 1, code
    assert_includes err, "informe o objetivo"

    code, out, err = run_cli("run", "x", "--provider", "nope", "--db", @db_path)
    assert_equal 1, code
    assert_includes err, "provedor inválido"

    code, out, err = run_cli("inspect")
    assert_equal 1, code
    assert_includes err, "informe o RUN_ID"

    code, out, err = run_cli("inspect", "run_inexistente", "--db", @db_path)
    assert_equal 1, code
    assert_includes err, "run inexistente"

    code, out, err = run_cli("comando-desconhecido")
    assert_equal 1, code
    assert_includes err, "comando desconhecido"
    assert_includes err, "Uso:"

    code, out, err = run_cli("version")
    assert_equal 0, code
    assert_equal SupervisedAgents::VERSION, out.strip

    code, out, err = run_cli("help")
    assert_equal 0, code
    assert_includes out, "Sinais Unix"
  end
end
