# frozen_string_literal: true

require "fileutils"
require "json"
require "securerandom"
require "sqlite3"
require "time"

module SupervisedAgents
  # Persistência durável em SQLite.
  #
  # Cada ator (thread) deve abrir a sua própria instância de Store: uma conexão
  # SQLite nunca é compartilhada entre threads. O WAL + busy_timeout permitem
  # leitores concorrentes e serializam os writers sem perder durabilidade.
  class Store
    class Error < StandardError; end

    UNSET = Object.new.freeze

    TERMINAL_RUN_STATUSES = %w[completed failed].freeze
    ACTIVE_RUN_STATUSES = %w[running interrupted].freeze
    TERMINAL_AGENT_STATUSES = %w[completed failed].freeze
    ACTIVE_AGENT_STATUSES = %w[pending running waiting interrupted].freeze

    SCHEMA = <<~SQL
      CREATE TABLE IF NOT EXISTS runs (
        id TEXT PRIMARY KEY,
        goal TEXT NOT NULL,
        status TEXT NOT NULL,
        result TEXT,
        error TEXT,
        config TEXT NOT NULL DEFAULT '{}',
        created_at TEXT NOT NULL,
        updated_at TEXT NOT NULL,
        completed_at TEXT
      );

      CREATE TABLE IF NOT EXISTS agents (
        id TEXT PRIMARY KEY,
        run_id TEXT NOT NULL REFERENCES runs(id) ON DELETE CASCADE,
        parent_id TEXT REFERENCES agents(id) ON DELETE SET NULL,
        name TEXT NOT NULL,
        role TEXT NOT NULL,
        task TEXT,
        status TEXT NOT NULL,
        result TEXT,
        error TEXT,
        generation INTEGER NOT NULL DEFAULT 1,
        restart_count INTEGER NOT NULL DEFAULT 0,
        created_at TEXT NOT NULL,
        updated_at TEXT NOT NULL,
        UNIQUE(run_id, name)
      );

      CREATE INDEX IF NOT EXISTS idx_agents_run ON agents(run_id);

      CREATE TABLE IF NOT EXISTS contexts (
        agent_id TEXT PRIMARY KEY REFERENCES agents(id) ON DELETE CASCADE,
        step INTEGER NOT NULL DEFAULT 0,
        generation INTEGER NOT NULL DEFAULT 1,
        data TEXT NOT NULL,
        updated_at TEXT NOT NULL
      );

      CREATE TABLE IF NOT EXISTS events (
        id INTEGER PRIMARY KEY AUTOINCREMENT,
        run_id TEXT NOT NULL REFERENCES runs(id) ON DELETE CASCADE,
        agent_id TEXT,
        type TEXT NOT NULL,
        payload TEXT NOT NULL DEFAULT '{}',
        created_at TEXT NOT NULL
      );

      CREATE INDEX IF NOT EXISTS idx_events_run ON events(run_id, id);
    SQL

    attr_reader :path

    def self.open(path, migrate: true)
      store = new(path, migrate: migrate)
      return store unless block_given?

      begin
        yield store
      ensure
        store.close
      end
    end

    def self.terminal_run?(status)
      TERMINAL_RUN_STATUSES.include?(status.to_s)
    end

    def self.terminal_agent?(status)
      TERMINAL_AGENT_STATUSES.include?(status.to_s)
    end

    def initialize(path, migrate: true)
      raise Error, "Store exige um caminho de arquivo SQLite (não use :memory:)" if path.nil? || path.to_s.empty? || path.to_s == ":memory:"

      @path = File.expand_path(path.to_s)
      FileUtils.mkdir_p(File.dirname(@path))
      @db = SQLite3::Database.new(@path, results_as_hash: true)
      @db.busy_timeout = 10_000
      @db.execute("PRAGMA journal_mode = WAL")
      @db.execute("PRAGMA synchronous = FULL")
      @db.execute("PRAGMA foreign_keys = ON")
      @db.execute_batch(SCHEMA) if migrate
    rescue SQLite3::Exception => e
      raise Error, "falha ao abrir SQLite em #{@path}: #{e.message}"
    end

    def close
      @db.close unless @db.closed?
    rescue SQLite3::Exception
      nil
    end

    def reset!
      write_tx do
        @db.execute("DELETE FROM events")
        @db.execute("DELETE FROM contexts")
        @db.execute("DELETE FROM agents")
        @db.execute("DELETE FROM runs")
        @db.execute("DELETE FROM sqlite_sequence WHERE name = 'events'")
      end
    end

    # ------------------------------------------------------------------
    # Runs
    # ------------------------------------------------------------------

    def create_run!(goal:, config:, system_prompt:, user_prompt:)
      run_id = new_id("run")
      agent_id = new_id("agt")
      ts = now
      data = {
        "messages" => [
          { "role" => "system", "content" => system_prompt },
          { "role" => "user", "content" => user_prompt }
        ],
        "pending" => []
      }

      write_tx do
        @db.execute(
          "INSERT INTO runs (id, goal, status, config, created_at, updated_at) VALUES (?, ?, 'running', ?, ?, ?)",
          [run_id, goal, JSON.generate(config), ts, ts]
        )
        @db.execute(
          <<~SQL,
            INSERT INTO agents
              (id, run_id, parent_id, name, role, task, status, generation, restart_count, created_at, updated_at)
            VALUES (?, ?, NULL, 'supervisor', 'supervisor', ?, 'pending', 1, 0, ?, ?)
          SQL
          [agent_id, run_id, goal, ts, ts]
        )
        upsert_context(agent_id, 1, 0, data, ts)
        insert_event(run_id, nil, "run_created", { "goal" => goal, "config" => config }, ts)
        insert_event(run_id, agent_id, "agent_created", { "name" => "supervisor", "role" => "supervisor" }, ts)
        fetch_run!(run_id)
      end
    end

    def get_run(run_id)
      row = @db.execute("SELECT * FROM runs WHERE id = ?", [run_id]).first
      row ? run_from_row(row) : nil
    end

    def list_runs
      @db.execute("SELECT * FROM runs ORDER BY created_at DESC, id DESC").map { |row| run_from_row(row) }
    end

    def list_pending_runs
      placeholders = ACTIVE_RUN_STATUSES.map { "?" }.join(", ")
      @db.execute(
        "SELECT * FROM runs WHERE status IN (#{placeholders}) ORDER BY created_at ASC, id ASC",
        ACTIVE_RUN_STATUSES
      ).map { |row| run_from_row(row) }
    end

    def list_pending_run_ids
      list_pending_runs.map { |run| run[:id] }
    end

    def reopen_run!(run_id, event: { "type" => "run_resumed", "payload" => {} })
      write_tx do
        run = fetch_run!(run_id)
        unless self.class.terminal_run?(run[:status])
          ts = now
          @db.execute(
            "UPDATE runs SET status = 'running', error = NULL, completed_at = NULL, updated_at = ? WHERE id = ?",
            [ts, run_id]
          )
          if event
            insert_event(run_id, nil, event[:type] || event["type"], event[:payload] || event["payload"] || {}, ts)
          end
        end
        fetch_run!(run_id)
      end
    end

    # Marca runs/agentes ativos como interrompidos por um sinal de parada.
    # O próximo `resume` retoma exatamente do último checkpoint.
    def interrupt_active_runs!(signal)
      write_tx do
        ts = now
        run_ids = @db.execute("SELECT id FROM runs WHERE status = 'running'").map { |row| row["id"] }
        run_ids.each do |run_id|
          @db.execute("UPDATE runs SET status = 'interrupted', updated_at = ? WHERE id = ?", [ts, run_id])
          placeholders = ACTIVE_AGENT_STATUSES.map { "?" }.join(", ")
          @db.execute(
            "UPDATE agents SET status = 'interrupted', updated_at = ? WHERE run_id = ? AND status IN (#{placeholders})",
            [ts, run_id, *ACTIVE_AGENT_STATUSES]
          )
          insert_event(run_id, nil, "shutdown_requested", { "signal" => signal }, ts)
        end
        run_ids.length
      end
    end

    def complete_run!(run_id:, root_agent_id:, generation:, step:, data:, result:)
      write_tx do
        ts = now
        upsert_context(root_agent_id, generation, step, data, ts)
        @db.execute(
          "UPDATE agents SET status = 'completed', result = ?, error = NULL, updated_at = ? WHERE id = ?",
          [result, ts, root_agent_id]
        )
        @db.execute(
          <<~SQL,
            UPDATE runs
            SET status = 'completed', result = ?, error = NULL, updated_at = ?, completed_at = ?
            WHERE id = ?
          SQL
          [result, ts, ts, run_id]
        )
        insert_event(run_id, root_agent_id, "run_completed", {
          "generation" => generation, "step" => step, "result" => result
        }, ts)
        fetch_run!(run_id)
      end
    end

    def fail_run!(run_id:, root_agent_id:, generation:, step:, data:, error:)
      write_tx do
        ts = now
        upsert_context(root_agent_id, generation, step, data, ts) if data
        @db.execute(
          "UPDATE agents SET status = 'failed', error = ?, updated_at = ? WHERE id = ?",
          [error, ts, root_agent_id]
        )
        @db.execute(
          <<~SQL,
            UPDATE runs
            SET status = 'failed', error = ?, updated_at = ?, completed_at = ?
            WHERE id = ?
          SQL
          [error, ts, ts, run_id]
        )
        insert_event(run_id, root_agent_id, "run_failed", { "error" => error, "generation" => generation }, ts)
        fetch_run!(run_id)
      end
    end

    # Falha irrecuperável detectada fora dos atores (ex.: orçamento do
    # supervisor de execução esgotado).
    def fail_run_system!(run_id, error)
      write_tx do
        run = fetch_run!(run_id)
        if self.class.terminal_run?(run[:status])
          run
        else
          ts = now
          @db.execute(
            "UPDATE runs SET status = 'failed', error = ?, completed_at = ?, updated_at = ? WHERE id = ?",
            [error, ts, ts, run_id]
          )
          placeholders = ACTIVE_AGENT_STATUSES.map { "?" }.join(", ")
          @db.execute(
            <<~SQL,
              UPDATE agents
              SET status = 'failed', error = COALESCE(error, ?), updated_at = ?
              WHERE run_id = ? AND status IN (#{placeholders})
            SQL
            [error, ts, run_id, *ACTIVE_AGENT_STATUSES]
          )
          insert_event(run_id, nil, "run_failed", { "error" => error, "source" => "runtime_supervisor" }, ts)
          fetch_run!(run_id)
        end
      end
    end

    # ------------------------------------------------------------------
    # Agents
    # ------------------------------------------------------------------

    def get_agent(agent_id)
      row = @db.execute("SELECT * FROM agents WHERE id = ?", [agent_id]).first
      row ? agent_from_row(row) : nil
    end

    def get_agent_by_name(run_id, name)
      row = @db.execute("SELECT * FROM agents WHERE run_id = ? AND name = ?", [run_id, name]).first
      row ? agent_from_row(row) : nil
    end

    def list_agents(run_id)
      @db.execute("SELECT * FROM agents WHERE run_id = ? ORDER BY created_at ASC, id ASC", [run_id])
          .map { |row| agent_from_row(row) }
    end

    def get_context(agent_id)
      row = @db.execute("SELECT * FROM contexts WHERE agent_id = ?", [agent_id]).first
      return nil unless row

      {
        agent_id: row["agent_id"],
        step: row["step"].to_i,
        generation: row["generation"].to_i,
        data: JSON.parse(row["data"]),
        updated_at: row["updated_at"]
      }
    end

    def find_or_create_subagent!(run_id:, parent_id:, name:, task:, system_prompt:, user_prompt:)
      write_tx do
        existing = fetch_agent_by_name(run_id, name)
        if existing
          [existing, false]
        else
          agent_id = new_id("agt")
          ts = now
          data = {
            "messages" => [
              { "role" => "system", "content" => system_prompt },
              { "role" => "user", "content" => user_prompt }
            ],
            "pending" => []
          }
          @db.execute(
            <<~SQL,
              INSERT INTO agents
                (id, run_id, parent_id, name, role, task, status, generation, restart_count, created_at, updated_at)
              VALUES (?, ?, ?, ?, 'subagent', ?, 'pending', 1, 0, ?, ?)
            SQL
            [agent_id, run_id, parent_id, name, task, ts, ts]
          )
          upsert_context(agent_id, 1, 0, data, ts)
          insert_event(run_id, agent_id, "subagent_created", { "name" => name, "task" => task }, ts)
          [fetch_agent!(agent_id), true]
        end
      end
    end

    def begin_root_attempt!(agent_id, mode:)
      write_tx do
        agent = fetch_agent!(agent_id)
        mode = mode.to_s
        generation = mode == "respawn" ? agent[:generation] + 1 : agent[:generation]
        ts = now
        @db.execute(
          "UPDATE agents SET status = 'running', error = NULL, generation = ?, updated_at = ? WHERE id = ?",
          [generation, ts, agent_id]
        )
        insert_event(agent[:run_id], agent_id, "supervisor_spawned", {
          "name" => agent[:name], "generation" => generation, "mode" => mode
        }, ts)
        fetch_agent!(agent_id)
      end
    end

    def begin_agent_attempt!(agent_id, mode:)
      write_tx do
        agent = fetch_agent!(agent_id)
        mode = mode.to_s
        generation = mode == "respawn" ? agent[:generation] + 1 : agent[:generation]
        ts = now
        @db.execute(
          "UPDATE agents SET status = 'running', error = NULL, generation = ?, updated_at = ? WHERE id = ?",
          [generation, ts, agent_id]
        )
        insert_event(agent[:run_id], agent_id, "subagent_spawned", {
          "name" => agent[:name], "generation" => generation, "mode" => mode,
          "restart_count" => agent[:restart_count]
        }, ts)
        fetch_agent!(agent_id)
      end
    end

    # Checkpoint atômico: contexto + campos do agente + evento opcional.
    def checkpoint_agent!(agent_id, generation:, step:, data:, status: nil, error: UNSET, result: UNSET, event: nil)
      write_tx do
        agent = fetch_agent!(agent_id)
        ts = now
        upsert_context(agent_id, generation, step, data, ts)
        new_status = status || agent[:status]
        new_error = error.equal?(UNSET) ? agent[:error] : error
        new_result = result.equal?(UNSET) ? agent[:result] : result
        @db.execute(
          "UPDATE agents SET status = ?, result = ?, error = ?, updated_at = ? WHERE id = ?",
          [new_status, new_result, new_error, ts, agent_id]
        )
        if event
          insert_event(
            agent[:run_id], agent_id,
            event[:type] || event["type"],
            event[:payload] || event["payload"] || {},
            ts
          )
        end
        fetch_agent!(agent_id)
      end
    end

    def complete_agent!(agent_id:, generation:, step:, data:, result:)
      write_tx do
        agent = fetch_agent!(agent_id)
        ts = now
        upsert_context(agent_id, generation, step, data, ts)
        @db.execute(
          "UPDATE agents SET status = 'completed', result = ?, error = NULL, updated_at = ? WHERE id = ?",
          [result, ts, agent_id]
        )
        insert_event(agent[:run_id], agent_id, "subagent_completed", {
          "name" => agent[:name], "generation" => generation, "step" => step, "result" => result
        }, ts)
        fetch_agent!(agent_id)
      end
    end

    def fail_agent!(agent_id:, generation:, step:, data:, error:)
      write_tx do
        agent = fetch_agent!(agent_id)
        ts = now
        upsert_context(agent_id, generation, step, data, ts) if data
        @db.execute(
          "UPDATE agents SET status = 'failed', error = ?, updated_at = ? WHERE id = ?",
          [error, ts, agent_id]
        )
        insert_event(agent[:run_id], agent_id, "subagent_failed", {
          "name" => agent[:name], "generation" => generation, "step" => step, "error" => error
        }, ts)
        fetch_agent!(agent_id)
      end
    end

    # Decide entre reiniciar o subagente ou esgotar o orçamento.
    # Retorna [reiniciar?, agente_atualizado].
    def schedule_agent_restart!(agent_id, reason:, max_restarts:, backoff_ms:)
      write_tx do
        agent = fetch_agent!(agent_id)
        if self.class.terminal_agent?(agent[:status])
          [false, agent]
        else
          ts = now
          if agent[:restart_count] < max_restarts
            new_count = agent[:restart_count] + 1
            @db.execute(
              "UPDATE agents SET status = 'interrupted', restart_count = ?, error = ?, updated_at = ? WHERE id = ?",
              [new_count, reason, ts, agent_id]
            )
            insert_event(agent[:run_id], agent_id, "subagent_restart_scheduled", {
              "name" => agent[:name], "generation" => agent[:generation],
              "attempt" => new_count, "max_restarts" => max_restarts,
              "backoff_ms" => backoff_ms, "reason" => reason
            }, ts)
            [true, fetch_agent!(agent_id)]
          else
            error = "orçamento de reinícios esgotado (max_restarts=#{max_restarts}): #{reason}"
            @db.execute(
              "UPDATE agents SET status = 'failed', error = ?, updated_at = ? WHERE id = ?",
              [error, ts, agent_id]
            )
            insert_event(agent[:run_id], agent_id, "subagent_failed", {
              "name" => agent[:name], "generation" => agent[:generation],
              "restart_count" => agent[:restart_count], "max_restarts" => max_restarts,
              "reason" => reason, "error" => error
            }, ts)
            [false, fetch_agent!(agent_id)]
          end
        end
      end
    end

    # Orçamento do agente supervisor (topo da execução).
    def schedule_supervisor_restart!(root_agent_id, reason:, max_restarts:, backoff_ms:)
      write_tx do
        agent = fetch_agent!(root_agent_id)
        run = fetch_run!(agent[:run_id])
        if self.class.terminal_run?(run[:status]) || self.class.terminal_agent?(agent[:status])
          [false, agent]
        else
          ts = now
          if agent[:restart_count] < max_restarts
            new_count = agent[:restart_count] + 1
            @db.execute(
              "UPDATE agents SET status = 'interrupted', restart_count = ?, error = ?, updated_at = ? WHERE id = ?",
              [new_count, reason, ts, root_agent_id]
            )
            insert_event(run[:id], root_agent_id, "supervisor_restart_scheduled", {
              "name" => agent[:name], "generation" => agent[:generation],
              "attempt" => new_count, "max_restarts" => max_restarts,
              "backoff_ms" => backoff_ms, "reason" => reason
            }, ts)
            [true, fetch_agent!(root_agent_id)]
          else
            error = "orçamento de reinícios do supervisor esgotado (max_restarts=#{max_restarts}): #{reason}"
            @db.execute(
              "UPDATE agents SET status = 'failed', error = ?, updated_at = ? WHERE id = ?",
              [error, ts, root_agent_id]
            )
            @db.execute(
              "UPDATE runs SET status = 'failed', error = ?, completed_at = ?, updated_at = ? WHERE id = ?",
              [error, ts, ts, run[:id]]
            )
            placeholders = ACTIVE_AGENT_STATUSES.map { "?" }.join(", ")
            @db.execute(
              <<~SQL,
                UPDATE agents
                SET status = 'failed', error = COALESCE(error, ?), updated_at = ?
                WHERE run_id = ? AND id <> ? AND status IN (#{placeholders})
              SQL
              [error, ts, run[:id], root_agent_id, *ACTIVE_AGENT_STATUSES]
            )
            insert_event(run[:id], root_agent_id, "supervisor_restart_budget_exhausted", {
              "restart_count" => agent[:restart_count], "max_restarts" => max_restarts, "reason" => reason
            }, ts)
            insert_event(run[:id], root_agent_id, "run_failed", {
              "error" => error, "generation" => agent[:generation]
            }, ts)
            [false, fetch_agent!(root_agent_id)]
          end
        end
      end
    end

    # ------------------------------------------------------------------
    # Events / inspeção
    # ------------------------------------------------------------------

    def add_event(run_id, agent_id, type, payload = {})
      insert_event(run_id, agent_id, type, payload, now)
    end

    def events(run_id)
      @db.execute("SELECT * FROM events WHERE run_id = ? ORDER BY id ASC", [run_id]).map do |row|
        event_from_row(row)
      end
    end

    def snapshot(run_id)
      run = get_run(run_id)
      return nil unless run

      agents = list_agents(run_id).map do |agent|
        agent.merge(context: get_context(agent[:id]))
      end
      { run: run, agents: agents, events: events(run_id) }
    end

    private

    def now
      Time.now.utc.strftime("%Y-%m-%dT%H:%M:%S.%LZ")
    end

    def new_id(prefix)
      "#{prefix}_#{SecureRandom.hex(6)}"
    end

    def write_tx
      attempts = 0
      begin
        @db.execute("BEGIN IMMEDIATE")
        result = yield
        @db.execute("COMMIT")
        result
      rescue SQLite3::BusyException
        rollback_quietly
        attempts += 1
        retry if attempts < 5
        raise
      rescue Exception # rubocop:disable Lint/RescueException
        rollback_quietly
        raise
      end
    end

    def rollback_quietly
      @db.execute("ROLLBACK")
    rescue SQLite3::Exception
      nil
    end

    def upsert_context(agent_id, generation, step, data, ts)
      @db.execute(
        <<~SQL,
          INSERT INTO contexts (agent_id, step, generation, data, updated_at)
          VALUES (?, ?, ?, ?, ?)
          ON CONFLICT(agent_id) DO UPDATE SET
            step = excluded.step,
            generation = excluded.generation,
            data = excluded.data,
            updated_at = excluded.updated_at
        SQL
        [agent_id, step, generation, JSON.generate(data), ts]
      )
    end

    def insert_event(run_id, agent_id, type, payload, ts)
      @db.execute(
        "INSERT INTO events (run_id, agent_id, type, payload, created_at) VALUES (?, ?, ?, ?, ?)",
        [run_id, agent_id, type, JSON.generate(payload), ts]
      )
    end

    def fetch_run!(run_id)
      row = @db.execute("SELECT * FROM runs WHERE id = ?", [run_id]).first
      raise Error, "run inexistente: #{run_id}" unless row

      run_from_row(row)
    end

    def fetch_agent!(agent_id)
      row = @db.execute("SELECT * FROM agents WHERE id = ?", [agent_id]).first
      raise Error, "agente inexistente: #{agent_id}" unless row

      agent_from_row(row)
    end

    def fetch_agent_by_name(run_id, name)
      row = @db.execute("SELECT * FROM agents WHERE run_id = ? AND name = ?", [run_id, name]).first
      row ? agent_from_row(row) : nil
    end

    def run_from_row(row)
      {
        id: row["id"],
        goal: row["goal"],
        status: row["status"],
        result: row["result"],
        error: row["error"],
        config: JSON.parse(row["config"] || "{}"),
        created_at: row["created_at"],
        updated_at: row["updated_at"],
        completed_at: row["completed_at"]
      }
    end

    def agent_from_row(row)
      {
        id: row["id"],
        run_id: row["run_id"],
        parent_id: row["parent_id"],
        name: row["name"],
        role: row["role"],
        task: row["task"],
        status: row["status"],
        result: row["result"],
        error: row["error"],
        generation: row["generation"].to_i,
        restart_count: row["restart_count"].to_i,
        created_at: row["created_at"],
        updated_at: row["updated_at"]
      }
    end

    def event_from_row(row)
      {
        id: row["id"].to_i,
        run_id: row["run_id"],
        agent_id: row["agent_id"],
        type: row["type"],
        payload: JSON.parse(row["payload"] || "{}"),
        created_at: row["created_at"]
      }
    end
  end
end
