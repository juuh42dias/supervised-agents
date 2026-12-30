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
    assert File.exist?(@db_path) unless postgres_test_mode?
    assert_includes out, "Banco preservado em: #{SupervisedAgents::Database.resolve(@db_path)}"

    code, out, err = run_cli("status", "--db", @db_path)
    assert_equal 0, code, err
    assert_includes out, "completed"

    missing_root = postgres_test_mode? ? Dir.mktmpdir("supervised-agents-missing-") : @tmp_root
    code, out, err = run_cli("status", "--db", File.join(missing_root, "nao_existe.db"))
    assert_equal 1, code
    assert_includes err, "banco SQLite não encontrado"
    FileUtils.remove_entry(missing_root) if postgres_test_mode?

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

  def test_cli_halt_cancel_cleanup_idempotencia_e_url_sqlite
    # --db aceita URL sqlite://
    Dir.mktmpdir("sa-cli-url-") do |dir|
      url_path = File.join(dir, "via_url.db")
      code, out, err = run_cli("run", "Run via URL", "--db", "sqlite://#{url_path}", "--scenario", "fast",
                               "--latency-ms", "0", "--json")
      assert_equal 0, code, err
      assert_equal "completed", JSON.parse(out)["run"]["status"]
      assert File.exist?(url_path)
    end

    # idempotency key via CLI: após concluir, a chave pode ser reutilizada com reject
    code, out, err = run_cli("run", "Idempotente CLI", "--db", @db_path, "--scenario", "fast",
                             "--latency-ms", "0", "--idempotency-key", "k-cli", "--json")
    assert_equal 0, code, err
    first_id = JSON.parse(out)["run"]["id"]
    code, out, err = run_cli("run", "Idempotente CLI 2", "--db", @db_path, "--scenario", "fast",
                             "--latency-ms", "0", "--key", "k-cli", "--on-conflict", "reject", "--json")
    assert_equal 0, code, err
    second_id = JSON.parse(out)["run"]["id"]
    refute_equal first_id, second_id

    code, _out, err = run_cli("run", "x", "--db", @db_path, "--on-conflict", "reject")
    assert_equal 1, code
    assert_includes err, "exige idempotency_key"

    code, _out, _err = run_cli("run", "x", "--db", @db_path, "--on-conflict", "invalido")
    assert_equal 1, code

    # run criado direto no Store (sem atores) para exercitar halt/cancel/cleanup
    run_id = SupervisedAgents::Store.open(@db_path) do |store|
      store.create_run!(goal: "run para pausar via CLI", config: { "provider" => "mock" },
                        system_prompt: "s", user_prompt: "u")[:id]
    end

    code, out, err = run_cli("halt", run_id, "--db", @db_path, "--reason", "revisão")
    assert_equal 0, code, err
    assert_includes out, "pausado"
    snap = store_snapshot(run_id)
    assert_equal "halted", snap[:run][:status]
    assert_equal "revisão", snap[:run][:halt_reason]

    # halt é idempotente
    code, out, err = run_cli("halt", run_id, "--db", @db_path)
    assert_equal 0, code, err
    assert_includes out, "pausado"

    code, out, err = run_cli("cancel", run_id, "--db", @db_path, "--reason", "não precisa mais")
    assert_equal 0, code, err
    assert_includes out, "cancelado"
    snap = store_snapshot(run_id)
    assert_equal "cancelled", snap[:run][:status]
    assert_equal "run_cancelled", snap[:events].last[:type]

    code, _out, err = run_cli("halt", run_id, "--db", @db_path)
    assert_equal 1, code
    assert_includes err, "estado terminal"
    code, _out, err = run_cli("cancel", run_id, "--db", @db_path)
    assert_equal 1, code
    assert_includes err, "estado terminal"

    terminal_count = SupervisedAgents::Store.open(@db_path, migrate: false) do |store|
      store.list_runs.count { |run| SupervisedAgents::Store.terminal_run?(run[:status]) }
    end
    code, out, err = run_cli("cleanup", "--db", @db_path, "--older-than-days", "0", "--json")
    assert_equal 0, code, err
    payload = JSON.parse(out)
    assert_equal terminal_count, payload["deleted"]
    assert_equal 0.0, payload["older_than_days"]
    assert_nil store_snapshot(run_id)
    assert_equal 0, SupervisedAgents::Store.open(@db_path, migrate: false) { |s| s.list_runs.length }
  end
end
