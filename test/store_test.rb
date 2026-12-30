# frozen_string_literal: true

require_relative "test_helper"

class StoreTest < Minitest::Test
  include TestHelpers

  def open_store(&block)
    SupervisedAgents::Store.open(@db_path, &block)
  end

  def create_basic_run(store, goal: "objetivo de teste", config: { "provider" => "mock" })
    store.create_run!(goal: goal, config: config, system_prompt: "system", user_prompt: "user")
  end

  def test_create_run_persiste_run_root_contexto_e_eventos
    run = nil
    root = nil
    open_store do |store|
      run = create_basic_run(store)
      root = store.get_agent_by_name(run[:id], "supervisor")
      context = store.get_context(root[:id])
      events = store.events(run[:id])

      assert_equal "running", run[:status]
      assert_equal({ "provider" => "mock" }, run[:config])
      assert_equal "supervisor", root[:role]
      assert_equal "pending", root[:status]
      assert_equal 1, root[:generation]
      assert_equal 0, root[:restart_count]
      assert_equal 0, context[:step]
      assert_equal 1, context[:generation]
      assert_equal %w[system user], context[:data]["messages"].map { |m| m["role"] }
      assert_equal [], context[:data]["pending"]
      assert_equal %w[run_created agent_created], events.map { |e| e[:type] }
    end

    # Reabrindo o arquivo, os dados continuam lá (durabilidade real em disco).
    open_store do |store|
      persisted = store.get_run(run[:id])
      assert_equal "running", persisted[:status]
      assert_equal "supervisor", store.get_agent_by_name(run[:id], "supervisor")[:name]
    end
  end

  def test_sqlite_usa_wal_e_foreign_keys
    skip "comportamento específico do SQLite" if postgres_test_mode?
    open_store { |store| create_basic_run(store) }
    db = SQLite3::Database.new(@db_path)
    begin
      assert_equal "wal", db.get_first_value("PRAGMA journal_mode").downcase
    ensure
      db.close
    end
  end

  def test_find_or_create_subagent_e_idempotente_por_nome
    open_store do |store|
      run = create_basic_run(store)
      root = store.get_agent_by_name(run[:id], "supervisor")

      agent, created = store.find_or_create_subagent!(
        run_id: run[:id], parent_id: root[:id], name: "pesquisador", task: "investigar",
        system_prompt: "sys", user_prompt: "tarefa"
      )
      assert created
      assert_equal "pending", agent[:status]
      assert_equal 1, agent[:generation]
      assert_equal "subagent", agent[:role]

      again, created_again = store.find_or_create_subagent!(
        run_id: run[:id], parent_id: root[:id], name: "pesquisador", task: "outra tarefa",
        system_prompt: "sys", user_prompt: "outra"
      )
      refute created_again
      assert_equal agent[:id], again[:id]
      assert_equal "investigar", again[:task]

      context = store.get_context(agent[:id])
      assert_equal %w[system user], context[:data]["messages"].map { |m| m["role"] }
      assert_equal 2, store.list_agents(run[:id]).length
      assert_equal 1, store.events(run[:id]).count { |e| e[:type] == "subagent_created" }
    end
  end

  def test_checkpoint_e_ciclo_de_vida_de_subagente_com_orcamento_de_reinicios
    open_store do |store|
      run = create_basic_run(store)
      root = store.get_agent_by_name(run[:id], "supervisor")
      agent, = store.find_or_create_subagent!(
        run_id: run[:id], parent_id: root[:id], name: "pesquisador", task: "investigar",
        system_prompt: "sys", user_prompt: "tarefa"
      )

      agent = store.begin_agent_attempt!(agent[:id], mode: "initial")
      assert_equal "running", agent[:status]
      assert_equal 1, agent[:generation]
      spawned = store.events(run[:id]).last
      assert_equal "subagent_spawned", spawned[:type]
      assert_equal({ "mode" => "initial", "generation" => 1 }, spawned[:payload].slice("mode", "generation"))

      context = store.get_context(agent[:id])
      data = context[:data]
      data["messages"] << { "role" => "assistant", "content" => "nota registrada", "tool_calls" => [] }
      data["pending"] = []
      agent = store.checkpoint_agent!(
        agent[:id], generation: 1, step: 1, data: data, status: "running",
        event: { "type" => "tool_executed", "payload" => { "tool" => "note", "generation" => 1 } }
      )
      assert_equal "running", agent[:status]
      assert_equal 1, store.get_context(agent[:id])[:step]
      assert_equal 1, store.get_context(agent[:id])[:generation]
      assert_includes store.get_context(agent[:id])[:data]["messages"].map { |m| m["content"] }, "nota registrada"
      assert_equal "tool_executed", store.events(run[:id]).last[:type]

      allowed, agent = store.schedule_agent_restart!(agent[:id], reason: "boom", max_restarts: 2, backoff_ms: 10)
      assert allowed
      assert_equal "interrupted", agent[:status]
      assert_equal 1, agent[:restart_count]
      assert_equal "boom", agent[:error]
      scheduled = store.events(run[:id]).last
      assert_equal "subagent_restart_scheduled", scheduled[:type]
      assert_equal 1, scheduled[:payload]["attempt"]
      assert_equal 2, scheduled[:payload]["max_restarts"]

      agent = store.begin_agent_attempt!(agent[:id], mode: "respawn")
      assert_equal "running", agent[:status]
      assert_equal 2, agent[:generation]
      assert_nil agent[:error]
      assert_equal({ "mode" => "respawn", "generation" => 2 }, store.events(run[:id]).last[:payload].slice("mode", "generation"))

      allowed, agent = store.schedule_agent_restart!(agent[:id], reason: "boom 2", max_restarts: 2, backoff_ms: 20)
      assert allowed
      assert_equal 2, agent[:restart_count]

      agent = store.begin_agent_attempt!(agent[:id], mode: "respawn")
      assert_equal 3, agent[:generation]

      allowed, agent = store.schedule_agent_restart!(agent[:id], reason: "boom 3", max_restarts: 2, backoff_ms: 40)
      refute allowed
      assert_equal "failed", agent[:status]
      assert_equal 2, agent[:restart_count]
      assert_equal 3, agent[:generation]
      assert_includes agent[:error], "orçamento de reinícios esgotado"
      failed_event = store.events(run[:id]).last
      assert_equal "subagent_failed", failed_event[:type]
      assert_equal 2, failed_event[:payload]["restart_count"]

      # Já terminal: não agenda nem sobrescreve.
      allowed_again, same = store.schedule_agent_restart!(agent[:id], reason: "outro", max_restarts: 2, backoff_ms: 10)
      refute allowed_again
      assert_equal agent[:status], same[:status]
      assert_equal agent[:error], same[:error]
    end
  end

  def test_complete_agent_e_complete_run_sao_atomicos
    open_store do |store|
      run = create_basic_run(store)
      root = store.get_agent_by_name(run[:id], "supervisor")
      root = store.begin_root_attempt!(root[:id], mode: "initial")
      assert_equal "supervisor_spawned", store.events(run[:id]).last[:type]

      agent, = store.find_or_create_subagent!(
        run_id: run[:id], parent_id: root[:id], name: "pesquisador", task: "t",
        system_prompt: "sys", user_prompt: "u"
      )
      store.begin_agent_attempt!(agent[:id], mode: "initial")
      data = store.get_context(agent[:id])[:data]
      data["messages"] << { "role" => "assistant", "content" => "resultado" }
      done = store.complete_agent!(agent_id: agent[:id], generation: 1, step: 2, data: data, result: "resultado")
      assert_equal "completed", done[:status]
      assert_equal "resultado", done[:result]
      assert_nil done[:error]
      completed_event = store.events(run[:id]).last
      assert_equal "subagent_completed", completed_event[:type]
      assert_equal 2, completed_event[:payload]["step"]

      root_ctx = store.get_context(root[:id])[:data]
      root_ctx["messages"] << { "role" => "assistant", "content" => "fim" }
      finished = store.complete_run!(
        run_id: run[:id], root_agent_id: root[:id], generation: 1, step: 3, data: root_ctx, result: "resposta final"
      )
      assert_equal "completed", finished[:status]
      assert_equal "resposta final", finished[:result]
      refute_nil finished[:completed_at]
      assert_equal "completed", store.get_agent(root[:id])[:status]
      assert_equal 3, store.get_context(root[:id])[:step]
      assert_equal "run_completed", store.events(run[:id]).last[:type]
      assert_equal [], store.list_pending_run_ids
    end
  end

  def test_fail_run_registra_erro_no_run_e_no_root
    open_store do |store|
      run = create_basic_run(store)
      root = store.get_agent_by_name(run[:id], "supervisor")
      store.begin_root_attempt!(root[:id], mode: "initial")
      data = store.get_context(root[:id])[:data]

      failed = store.fail_run!(
        run_id: run[:id], root_agent_id: root[:id], generation: 1, step: 2, data: data, error: "limite atingido"
      )
      assert_equal "failed", failed[:status]
      assert_equal "limite atingido", failed[:error]
      assert_equal "failed", store.get_agent(root[:id])[:status]
      assert_equal "run_failed", store.events(run[:id]).last[:type]
    end
  end

  def test_interrupt_active_runs_reopen_e_fail_run_system
    open_store do |store|
      active = create_basic_run(store, goal: "ativo")
      active_root = store.get_agent_by_name(active[:id], "supervisor")
      store.begin_root_attempt!(active_root[:id], mode: "initial")
      sub, = store.find_or_create_subagent!(
        run_id: active[:id], parent_id: active_root[:id], name: "pesquisador", task: "t",
        system_prompt: "s", user_prompt: "u"
      )
      store.begin_agent_attempt!(sub[:id], mode: "initial")

      finished = create_basic_run(store, goal: "já concluído")
      finished_root = store.get_agent_by_name(finished[:id], "supervisor")
      store.begin_root_attempt!(finished_root[:id], mode: "initial")
      store.complete_run!(
        run_id: finished[:id], root_agent_id: finished_root[:id], generation: 1, step: 1,
        data: store.get_context(finished_root[:id])[:data], result: "ok"
      )

      count = store.interrupt_active_runs!("SIGTERM")
      assert_equal 1, count
      assert_equal "interrupted", store.get_run(active[:id])[:status]
      assert_equal "interrupted", store.get_agent(active_root[:id])[:status]
      assert_equal "interrupted", store.get_agent(sub[:id])[:status]
      assert_equal "completed", store.get_run(finished[:id])[:status]
      shutdown_event = store.events(active[:id]).last
      assert_equal "shutdown_requested", shutdown_event[:type]
      assert_equal({ "signal" => "SIGTERM" }, shutdown_event[:payload])
      assert_equal [active[:id]], store.list_pending_run_ids

      reopened = store.reopen_run!(active[:id], event: { "type" => "run_resumed", "payload" => {} })
      assert_equal "running", reopened[:status]
      assert_nil reopened[:completed_at]
      assert_equal "run_resumed", store.events(active[:id]).last[:type]

      # Run terminal não é reaberto nem ganha evento.
      events_before = store.events(finished[:id]).length
      untouched = store.reopen_run!(finished[:id])
      assert_equal "completed", untouched[:status]
      assert_equal events_before, store.events(finished[:id]).length

      # Falha sistêmica (orçamento do supervisor de topo) marca agentes ativos como failed.
      failed = store.fail_run_system!(active[:id], "supervisor de topo esgotou")
      assert_equal "failed", failed[:status]
      assert_equal "failed", store.get_agent(active_root[:id])[:status]
      assert_equal "failed", store.get_agent(sub[:id])[:status]
      assert_equal "run_failed", store.events(active[:id]).last[:type]
      assert_equal "runtime_supervisor", store.events(active[:id]).last[:payload]["source"]

      store.reset!
      assert_empty store.list_runs
      assert_empty store.events(active[:id])
    end
  end

  def test_idempotency_key_unica_entre_runs_nao_terminais_e_liberada_apos_termino
    open_store do |store|
      run = store.create_run!(goal: "g", config: {}, system_prompt: "s", user_prompt: "u", idempotency_key: "k-1")
      assert_equal "k-1", run[:idempotency_key]
      assert_equal run[:id], store.find_live_run_by_key("k-1")[:id]
      assert_nil store.find_live_run_by_key("outra")
      assert_nil store.find_live_run_by_key("  ")

      assert_raises(SupervisedAgents::Store::Conflict) do
        store.create_run!(goal: "g2", config: {}, system_prompt: "s", user_prompt: "u", idempotency_key: "k-1")
      end

      store.cancel_run!(run[:id], reason: "teste")
      assert_nil store.find_live_run_by_key("k-1")

      run2 = store.create_run!(goal: "g3", config: {}, system_prompt: "s", user_prompt: "u", idempotency_key: "k-1")
      refute_equal run[:id], run2[:id]
      assert_equal run2[:id], store.find_live_run_by_key("k-1")[:id]
    end
  end

  def test_halt_cancel_e_cleanup_de_runs_terminal
    open_store do |store|
      run = create_basic_run(store, goal: "run que será pausado")
      root = store.get_agent_by_name(run[:id], "supervisor")
      root = store.begin_root_attempt!(root[:id], mode: "initial")
      sub, = store.find_or_create_subagent!(
        run_id: run[:id], parent_id: root[:id], name: "pesquisador", task: "t",
        system_prompt: "s", user_prompt: "u"
      )
      sub = store.begin_agent_attempt!(sub[:id], mode: "initial")

      halted = store.halt_run!(run[:id], reason: "revisão humana")
      assert_equal "halted", halted[:status]
      assert_equal "revisão humana", halted[:halt_reason]
      assert_equal "interrupted", store.get_agent(root[:id])[:status]
      assert_equal "interrupted", store.get_agent(sub[:id])[:status]
      assert_equal "run_halted", store.events(run[:id]).last[:type]
      assert_equal({ "reason" => "revisão humana" }, store.events(run[:id]).last[:payload])
      assert_includes store.list_pending_run_ids, run[:id]

      again = store.halt_run!(run[:id], reason: "outro motivo")
      assert_equal "revisão humana", again[:halt_reason]
      assert_equal 1, store.events(run[:id]).count { |e| e[:type] == "run_halted" }

      reopened = store.reopen_run!(run[:id], event: { "type" => "run_resumed", "payload" => {} })
      assert_equal "running", reopened[:status]
      assert_nil reopened[:halt_reason]
      assert_equal "run_resumed", store.events(run[:id]).last[:type]

      cancelled = store.cancel_run!(run[:id], reason: "não precisa mais")
      assert_equal "cancelled", cancelled[:status]
      refute_nil cancelled[:completed_at]
      assert_equal "cancelled", store.get_agent(root[:id])[:status]
      assert_equal "cancelled", store.get_agent(sub[:id])[:status]
      cancelled_event = store.events(run[:id]).last
      assert_equal "run_cancelled", cancelled_event[:type]
      assert_equal({ "reason" => "não precisa mais" }, cancelled_event[:payload])
      refute_includes store.list_pending_run_ids, run[:id]
      assert_raises(SupervisedAgents::Store::NotCancellable) { store.cancel_run!(run[:id]) }
      assert_raises(SupervisedAgents::Store::NotHaltable) { store.halt_run!(run[:id]) }

      # outro run terminal (completed) e um run ativo que deve permanecer
      other = create_basic_run(store, goal: "run concluído")
      other_root = store.get_agent_by_name(other[:id], "supervisor")
      store.begin_root_attempt!(other_root[:id], mode: "initial")
      store.complete_run!(
        run_id: other[:id], root_agent_id: other_root[:id], generation: 1, step: 1,
        data: store.get_context(other_root[:id])[:data], result: "ok"
      )
      active = create_basic_run(store, goal: "run ativo")

      assert_equal 0, store.cleanup_terminal_runs!(older_than: Time.now.utc - 3600)

      deleted = store.cleanup_terminal_runs!(older_than: Time.now.utc + 60)
      assert_equal 2, deleted
      assert_nil store.get_run(run[:id])
      assert_nil store.get_run(other[:id])
      assert_nil store.get_agent(root[:id])
      assert_empty store.events(run[:id])
      assert_equal [active[:id]], store.list_runs.map { |r| r[:id] }
    end
  end

  def test_schedule_supervisor_restart_e_esgotamento_do_orcamento
    open_store do |store|
      run = create_basic_run(store)
      root = store.get_agent_by_name(run[:id], "supervisor")
      store.begin_root_attempt!(root[:id], mode: "initial")
      sub, = store.find_or_create_subagent!(
        run_id: run[:id], parent_id: root[:id], name: "pesquisador", task: "t",
        system_prompt: "s", user_prompt: "u"
      )
      store.begin_agent_attempt!(sub[:id], mode: "initial")

      allowed, updated = store.schedule_supervisor_restart!(
        root[:id], reason: "SIGUSR2", max_restarts: 1, backoff_ms: 5
      )
      assert allowed
      assert_equal "interrupted", updated[:status]
      assert_equal 1, updated[:restart_count]
      assert_equal "supervisor_restart_scheduled", store.events(run[:id]).last[:type]

      allowed_again, failed_root = store.schedule_supervisor_restart!(
        root[:id], reason: "SIGUSR2 de novo", max_restarts: 1, backoff_ms: 10
      )
      refute allowed_again
      assert_equal "failed", failed_root[:status]
      assert_equal "failed", store.get_run(run[:id])[:status]
      assert_equal "failed", store.get_agent(sub[:id])[:status]
      assert_includes failed_root[:error], "orçamento de reinícios do supervisor esgotado"
      types = store.events(run[:id]).map { |e| e[:type] }
      assert_includes types, "supervisor_restart_budget_exhausted"
      assert_includes types, "run_failed"
    end
  end
end
