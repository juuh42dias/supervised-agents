# frozen_string_literal: true

require "json"
require "securerandom"
require "time"

module SupervisedAgents
  # Persistência durável em SQLite ou PostgreSQL.
  #
  # Cada ator (thread) deve abrir a sua própria instância de Store: nenhuma
  # conexão é compartilhada entre threads. O SQLite usa WAL + busy_timeout e
  # transações BEGIN IMMEDIATE; o PostgreSQL usa transações com retry para
  # deadlock/serialization failure e SELECT ... FOR UPDATE nos helpers de
  # leitura dentro de write_tx.
  class Store
    class Error < StandardError; end
    # Violação de unicidade (índice único / unique index).
    class Conflict < Error; end
    # Falha transitória que pode ser retentada (deadlock/serialization failure).
    class Retryable < Error; end
    # Tabelas ainda não criadas/migradas.
    class MissingSchema < Error; end
    class NotCancellable < Error; end
    class NotHaltable < Error; end

    UNSET = Object.new.freeze

    RUN_STATUSES = %w[running interrupted halted completed failed cancelled].freeze
    # Runs não-terminais: podem ser retomados por resume.
    LIVE_RUN_STATUSES = %w[running interrupted halted].freeze
    # Compatibilidade com o nome anterior.
    ACTIVE_RUN_STATUSES = LIVE_RUN_STATUSES
    TERMINAL_RUN_STATUSES = %w[completed failed cancelled].freeze

    AGENT_STATUSES = %w[pending running waiting interrupted completed failed cancelled].freeze
    TERMINAL_AGENT_STATUSES = %w[completed failed cancelled].freeze
    ACTIVE_AGENT_STATUSES = %w[pending running waiting interrupted].freeze

    attr_reader :database, :path

    class << self
      def open(database = nil, migrate: true)
        store = new(database, migrate: migrate)
        return store unless block_given?

        begin
          yield store
        ensure
          store.close
        end
      end

      def terminal_run?(status)
        TERMINAL_RUN_STATUSES.include?(status.to_s)
      end

      def live_run?(status)
        !terminal_run?(status) && RUN_STATUSES.include?(status.to_s)
      end

      # Um run só avança enquanto estiver "running"; halted/cancelled/terminal
      # fazem os atores pararem cooperativamente no próximo checkpoint.
      def running_run?(status)
        status.to_s == "running"
      end

      def terminal_agent?(status)
        TERMINAL_AGENT_STATUSES.include?(status.to_s)
      end

      # Timestamp canônico (TEXT ISO-8601 UTC com milissegundos). Ordenação
      # lexicográfica equivale à cronológica, tanto no SQLite quanto no PG.
      def format_time(time = Time.now.utc)
        time.utc.strftime("%Y-%m-%dT%H:%M:%S.%LZ")
      end

      def missing_schema_error(detail)
        MissingSchema.new(
          "tabelas do supervised-agents ausentes (#{detail}). " \
          "Rode as migrations (bin/rails generate supervised_agents:install && bin/rails db:migrate) " \
          "ou deixe auto_migrate habilitado."
        )
      end
    end

    def initialize(database = nil, migrate: true)
      @database = Database.resolve(database)
      @adapter = if @database.sqlite?
                   SQLiteAdapter.new(@database, migrate: migrate)
                 else
                   PostgresAdapter.new(@database, migrate: migrate)
                 end
      @path = @database.path if @database.sqlite?
      @tx_depth = 0
    rescue Database::Error => e
      raise Error, e.message
    end

    def postgresql?
      @database.postgresql?
    end

    def close
      @adapter.close
    end

    def reset!
      @adapter.reset!
    end

    # ------------------------------------------------------------------
    # Runs
    # ------------------------------------------------------------------

    def create_run!(goal:, config:, system_prompt:, user_prompt:, idempotency_key: nil)
      run_id = new_id("run")
      agent_id = new_id("agt")
      ts = now
      key = normalize_key(idempotency_key)
      data = {
        "messages" => [
          { "role" => "system", "content" => system_prompt },
          { "role" => "user", "content" => user_prompt }
        ],
        "pending" => []
      }

      write_tx do
        @adapter.execute(
          "INSERT INTO supervised_agents_runs " \
          "(id, goal, status, config, idempotency_key, created_at, updated_at) " \
          "VALUES (?, ?, 'running', ?, ?, ?, ?)",
          [run_id, goal, JSON.generate(config), key, ts, ts]
        )
        @adapter.execute(
          <<~SQL,
            INSERT INTO supervised_agents_agents
              (id, run_id, parent_id, name, role, task, status, generation, restart_count, created_at, updated_at)
            VALUES (?, ?, NULL, 'supervisor', 'supervisor', ?, 'pending', 1, 0, ?, ?)
          SQL
          [agent_id, run_id, goal, ts, ts]
        )
        upsert_context(agent_id, 1, 0, data, ts)
        created_payload = { "goal" => goal, "config" => config }
        created_payload["idempotency_key"] = key if key
        insert_event(run_id, nil, "run_created", created_payload, ts)
        insert_event(run_id, agent_id, "agent_created", { "name" => "supervisor", "role" => "supervisor" }, ts)
        fetch_run!(run_id)
      end
    end

    def get_run(run_id)
      row = @adapter.execute("SELECT * FROM supervised_agents_runs WHERE id = ?", [run_id]).first
      row ? run_from_row(row) : nil
    end

    def list_runs
      @adapter.execute("SELECT * FROM supervised_agents_runs ORDER BY created_at DESC, id DESC")
               .map { |row| run_from_row(row) }
    end

    def list_pending_runs
      placeholders = LIVE_RUN_STATUSES.map { "?" }.join(", ")
      @adapter.execute(
        "SELECT * FROM supervised_agents_runs WHERE status IN (#{placeholders}) ORDER BY created_at ASC, id ASC",
        LIVE_RUN_STATUSES
      ).map { |row| run_from_row(row) }
    end

    def list_pending_run_ids
      list_pending_runs.map { |run| run[:id] }
    end

    # Run não-terminal com a mesma idempotency_key (running/interrupted/halted).
    def find_live_run_by_key(idempotency_key)
      key = normalize_key(idempotency_key)
      return nil if key.nil?

      placeholders = LIVE_RUN_STATUSES.map { "?" }.join(", ")
      row = @adapter.execute(
        "SELECT * FROM supervised_agents_runs WHERE idempotency_key = ? AND status IN (#{placeholders}) " \
        "ORDER BY created_at DESC, id DESC LIMIT 1",
        [key, *LIVE_RUN_STATUSES]
      ).first
      row ? run_from_row(row) : nil
    end

    def reopen_run!(run_id, event: { "type" => "run_resumed", "payload" => {} })
      write_tx do
        run = fetch_run!(run_id)
        unless self.class.terminal_run?(run[:status])
          ts = now
          @adapter.execute(
            "UPDATE supervised_agents_runs SET status = 'running', error = NULL, halt_reason = NULL, " \
            "completed_at = NULL, updated_at = ? WHERE id = ?",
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
        run_ids = @adapter.execute("SELECT id FROM supervised_agents_runs WHERE status = 'running'")
                          .map { |row| row["id"] }
        run_ids.each do |run_id|
          @adapter.execute("UPDATE supervised_agents_runs SET status = 'interrupted', updated_at = ? WHERE id = ?", [ts, run_id])
          placeholders = ACTIVE_AGENT_STATUSES.map { "?" }.join(", ")
          @adapter.execute(
            "UPDATE supervised_agents_agents SET status = 'interrupted', updated_at = ? " \
            "WHERE run_id = ? AND status IN (#{placeholders})",
            [ts, run_id, *ACTIVE_AGENT_STATUSES]
          )
          insert_event(run_id, nil, "shutdown_requested", { "signal" => signal }, ts)
        end
        run_ids.length
      end
    end

    # Pausa um run para intervenção humana (ou similar). O run vira "halted"
    # (retomável por resume) e os agentes ativos viram "interrupted".
    def halt_run!(run_id, reason: nil)
      write_tx do
        run = fetch_run!(run_id)
        if self.class.terminal_run?(run[:status])
          raise NotHaltable, "run #{run_id} já está em estado terminal (#{run[:status]})"
        end

        if run[:status] != "halted"
          ts = now
          @adapter.execute(
            "UPDATE supervised_agents_runs SET status = 'halted', halt_reason = ?, updated_at = ? WHERE id = ?",
            [reason, ts, run_id]
          )
          placeholders = ACTIVE_AGENT_STATUSES.map { "?" }.join(", ")
          @adapter.execute(
            "UPDATE supervised_agents_agents SET status = 'interrupted', updated_at = ? " \
            "WHERE run_id = ? AND status IN (#{placeholders})",
            [ts, run_id, *ACTIVE_AGENT_STATUSES]
          )
          insert_event(run_id, nil, "run_halted", { "reason" => reason }.compact, ts)
        end
        fetch_run!(run_id)
      end
    end

    # Cancela um run não-terminal. Os atores vivos percebem no próximo
    # checkpoint e encerram sem sobrescrever o estado.
    def cancel_run!(run_id, reason: nil)
      write_tx do
        run = fetch_run!(run_id)
        if self.class.terminal_run?(run[:status])
          raise NotCancellable, "run #{run_id} já está em estado terminal (#{run[:status]})"
        end

        ts = now
        @adapter.execute(
          "UPDATE supervised_agents_runs SET status = 'cancelled', completed_at = ?, updated_at = ? WHERE id = ?",
          [ts, ts, run_id]
        )
        placeholders = ACTIVE_AGENT_STATUSES.map { "?" }.join(", ")
        @adapter.execute(
          "UPDATE supervised_agents_agents SET status = 'cancelled', updated_at = ? " \
          "WHERE run_id = ? AND status IN (#{placeholders})",
          [ts, run_id, *ACTIVE_AGENT_STATUSES]
        )
        insert_event(run_id, nil, "run_cancelled", { "reason" => reason }.compact, ts)
        fetch_run!(run_id)
      end
    end

    # Remove runs terminais mais antigos que o cutoff (segundos ou Time).
    # Agents, contextos e eventos são removidos em cascata.
    def cleanup_terminal_runs!(older_than:)
      cutoff = older_than.is_a?(Time) ? older_than : Time.now.utc - older_than.to_f
      cutoff_s = self.class.format_time(cutoff)
      write_tx do
        placeholders = TERMINAL_RUN_STATUSES.map { "?" }.join(", ")
        @adapter.execute(
          "DELETE FROM supervised_agents_runs WHERE status IN (#{placeholders}) " \
          "AND COALESCE(completed_at, updated_at) < ?",
          [*TERMINAL_RUN_STATUSES, cutoff_s]
        )
        @adapter.affected_rows
      end
    end

    def complete_run!(run_id:, root_agent_id:, generation:, step:, data:, result:)
      write_tx do
        ts = now
        upsert_context(root_agent_id, generation, step, data, ts)
        @adapter.execute(
          "UPDATE supervised_agents_agents SET status = 'completed', result = ?, error = NULL, updated_at = ? WHERE id = ?",
          [result, ts, root_agent_id]
        )
        @adapter.execute(
          <<~SQL,
            UPDATE supervised_agents_runs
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
        @adapter.execute(
          "UPDATE supervised_agents_agents SET status = 'failed', error = ?, updated_at = ? WHERE id = ?",
          [error, ts, root_agent_id]
        )
        @adapter.execute(
          <<~SQL,
            UPDATE supervised_agents_runs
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
          @adapter.execute(
            "UPDATE supervised_agents_runs SET status = 'failed', error = ?, completed_at = ?, updated_at = ? WHERE id = ?",
            [error, ts, ts, run_id]
          )
          placeholders = ACTIVE_AGENT_STATUSES.map { "?" }.join(", ")
          @adapter.execute(
            <<~SQL,
              UPDATE supervised_agents_agents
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
      row = @adapter.execute("SELECT * FROM supervised_agents_agents WHERE id = ?", [agent_id]).first
      row ? agent_from_row(row) : nil
    end

    def get_agent_by_name(run_id, name)
      row = @adapter.execute(
        "SELECT * FROM supervised_agents_agents WHERE run_id = ? AND name = ?", [run_id, name]
      ).first
      row ? agent_from_row(row) : nil
    end

    def list_agents(run_id)
      @adapter.execute(
        "SELECT * FROM supervised_agents_agents WHERE run_id = ? ORDER BY created_at ASC, id ASC", [run_id]
      ).map { |row| agent_from_row(row) }
    end

    def get_context(agent_id)
      row = @adapter.execute("SELECT * FROM supervised_agents_contexts WHERE agent_id = ?", [agent_id]).first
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
      attempts = 0
      begin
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
            @adapter.execute(
              <<~SQL,
                INSERT INTO supervised_agents_agents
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
      rescue Conflict
        # Corrida entre dois escritores no PG: o outro inseriu (run_id, name);
        # uma nova tentativa encontra o agente existente.
        attempts += 1
        retry if attempts < 2
        raise
      end
    end

    def begin_root_attempt!(agent_id, mode:)
      write_tx do
        agent = fetch_agent!(agent_id)
        mode = mode.to_s
        generation = mode == "respawn" ? agent[:generation] + 1 : agent[:generation]
        ts = now
        @adapter.execute(
          "UPDATE supervised_agents_agents SET status = 'running', error = NULL, generation = ?, updated_at = ? WHERE id = ?",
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
        @adapter.execute(
          "UPDATE supervised_agents_agents SET status = 'running', error = NULL, generation = ?, updated_at = ? WHERE id = ?",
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
        @adapter.execute(
          "UPDATE supervised_agents_agents SET status = ?, result = ?, error = ?, updated_at = ? WHERE id = ?",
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
        @adapter.execute(
          "UPDATE supervised_agents_agents SET status = 'completed', result = ?, error = NULL, updated_at = ? WHERE id = ?",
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
        @adapter.execute(
          "UPDATE supervised_agents_agents SET status = 'failed', error = ?, updated_at = ? WHERE id = ?",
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
            @adapter.execute(
              "UPDATE supervised_agents_agents SET status = 'interrupted', restart_count = ?, error = ?, updated_at = ? WHERE id = ?",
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
            @adapter.execute(
              "UPDATE supervised_agents_agents SET status = 'failed', error = ?, updated_at = ? WHERE id = ?",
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
            @adapter.execute(
              "UPDATE supervised_agents_agents SET status = 'interrupted', restart_count = ?, error = ?, updated_at = ? WHERE id = ?",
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
            @adapter.execute(
              "UPDATE supervised_agents_agents SET status = 'failed', error = ?, updated_at = ? WHERE id = ?",
              [error, ts, root_agent_id]
            )
            @adapter.execute(
              "UPDATE supervised_agents_runs SET status = 'failed', error = ?, completed_at = ?, updated_at = ? WHERE id = ?",
              [error, ts, ts, run[:id]]
            )
            placeholders = ACTIVE_AGENT_STATUSES.map { "?" }.join(", ")
            @adapter.execute(
              <<~SQL,
                UPDATE supervised_agents_agents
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
      @adapter.execute(
        "SELECT * FROM supervised_agents_events WHERE run_id = ? ORDER BY id ASC", [run_id]
      ).map { |row| event_from_row(row) }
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
      self.class.format_time(Time.now.utc)
    end

    def new_id(prefix)
      "#{prefix}_#{SecureRandom.hex(6)}"
    end

    def normalize_key(key)
      return nil if key.nil?

      value = key.to_s.strip
      value.empty? ? nil : value
    end

    def write_tx
      @tx_depth += 1
      @adapter.write_tx { yield }
    ensure
      @tx_depth -= 1
    end

    # No PostgreSQL, leituras dentro de write_tx travam a linha (FOR UPDATE)
    # para evitar lost updates entre atores/processos. No SQLite o writer já
    # é serializado por BEGIN IMMEDIATE.
    def row_lock
      @tx_depth.positive? && @adapter.supports_row_locks? ? " FOR UPDATE" : ""
    end

    def upsert_context(agent_id, generation, step, data, ts)
      @adapter.execute(
        <<~SQL,
          INSERT INTO supervised_agents_contexts (agent_id, step, generation, data, updated_at)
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
      @adapter.execute(
        "INSERT INTO supervised_agents_events (run_id, agent_id, type, payload, created_at) VALUES (?, ?, ?, ?, ?)",
        [run_id, agent_id, type, JSON.generate(payload), ts]
      )
    end

    def fetch_run!(run_id)
      row = @adapter.execute("SELECT * FROM supervised_agents_runs WHERE id = ?#{row_lock}", [run_id]).first
      raise Error, "run inexistente: #{run_id}" unless row

      run_from_row(row)
    end

    def fetch_agent!(agent_id)
      row = @adapter.execute("SELECT * FROM supervised_agents_agents WHERE id = ?#{row_lock}", [agent_id]).first
      raise Error, "agente inexistente: #{agent_id}" unless row

      agent_from_row(row)
    end

    def fetch_agent_by_name(run_id, name)
      row = @adapter.execute(
        "SELECT * FROM supervised_agents_agents WHERE run_id = ? AND name = ?#{row_lock}", [run_id, name]
      ).first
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
        idempotency_key: row["idempotency_key"],
        halt_reason: row["halt_reason"],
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

require_relative "store/sqlite_adapter"
require_relative "store/postgres_adapter"
