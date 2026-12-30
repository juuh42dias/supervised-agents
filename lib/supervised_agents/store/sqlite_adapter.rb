# frozen_string_literal: true

require "fileutils"
require "sqlite3"

module SupervisedAgents
  class Store
    # Adapter SQLite: uma conexão por Store (nunca compartilhada entre threads).
    # WAL + synchronous=FULL + foreign_keys=ON + busy_timeout=10s; writers usam
    # BEGIN IMMEDIATE e retentam SQLITE_BUSY.
    class SQLiteAdapter
      SCHEMA = <<~SQL
        CREATE TABLE IF NOT EXISTS supervised_agents_runs (
          id TEXT PRIMARY KEY,
          goal TEXT NOT NULL,
          status TEXT NOT NULL,
          result TEXT,
          error TEXT,
          config TEXT NOT NULL DEFAULT '{}',
          idempotency_key TEXT,
          halt_reason TEXT,
          created_at TEXT NOT NULL,
          updated_at TEXT NOT NULL,
          completed_at TEXT
        );

        CREATE INDEX IF NOT EXISTS idx_supervised_agents_runs_status
          ON supervised_agents_runs(status);

        CREATE UNIQUE INDEX IF NOT EXISTS idx_supervised_agents_runs_idempotency_live
          ON supervised_agents_runs(idempotency_key)
          WHERE idempotency_key IS NOT NULL AND status IN ('running', 'interrupted', 'halted');

        CREATE TABLE IF NOT EXISTS supervised_agents_agents (
          id TEXT PRIMARY KEY,
          run_id TEXT NOT NULL REFERENCES supervised_agents_runs(id) ON DELETE CASCADE,
          parent_id TEXT REFERENCES supervised_agents_agents(id) ON DELETE SET NULL,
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

        CREATE INDEX IF NOT EXISTS idx_supervised_agents_agents_run
          ON supervised_agents_agents(run_id);

        CREATE TABLE IF NOT EXISTS supervised_agents_contexts (
          agent_id TEXT PRIMARY KEY REFERENCES supervised_agents_agents(id) ON DELETE CASCADE,
          step INTEGER NOT NULL DEFAULT 0,
          generation INTEGER NOT NULL DEFAULT 1,
          data TEXT NOT NULL,
          updated_at TEXT NOT NULL
        );

        CREATE TABLE IF NOT EXISTS supervised_agents_events (
          id INTEGER PRIMARY KEY AUTOINCREMENT,
          run_id TEXT NOT NULL REFERENCES supervised_agents_runs(id) ON DELETE CASCADE,
          agent_id TEXT,
          type TEXT NOT NULL,
          payload TEXT NOT NULL DEFAULT '{}',
          created_at TEXT NOT NULL
        );

        CREATE INDEX IF NOT EXISTS idx_supervised_agents_events_run
          ON supervised_agents_events(run_id, id);
      SQL

      MAX_BUSY_RETRIES = 5

      attr_reader :path, :affected_rows

      def initialize(database, migrate: true)
        @path = database.path
        FileUtils.mkdir_p(File.dirname(@path))
        @db = SQLite3::Database.new(@path, results_as_hash: true)
        @db.busy_timeout = 10_000
        @db.execute("PRAGMA journal_mode = WAL")
        @db.execute("PRAGMA synchronous = FULL")
        @db.execute("PRAGMA foreign_keys = ON")
        @db.execute_batch(SCHEMA) if migrate
        @affected_rows = 0
      rescue SQLite3::Exception => e
        raise Store::Error, "falha ao abrir SQLite em #{@path}: #{e.message}"
      end

      def dialect
        :sqlite
      end

      def supports_row_locks?
        false
      end

      def execute(sql, binds = [])
        rows = @db.execute(sql, binds)
        @affected_rows = @db.changes
        rows
      rescue SQLite3::BusyException
        raise
      rescue SQLite3::ConstraintException => e
        if e.message.include?("UNIQUE constraint failed") || e.message.include?("PRIMARY KEY")
          raise Store::Conflict, "conflito de unicidade no SQLite: #{e.message}"
        end

        raise Store::Error, "violação de constraint no SQLite: #{e.message}"
      rescue SQLite3::SQLException => e
        raise Store.missing_schema_error(e.message) if e.message.include?("no such table")

        raise Store::Error, "erro SQLite: #{e.message}"
      rescue SQLite3::Exception => e
        raise Store::Error, "erro SQLite: #{e.message}"
      end

      def write_tx
        attempts = 0
        begin
          @db.execute("BEGIN IMMEDIATE")
          result = yield
          @db.execute("COMMIT")
          result
        rescue SQLite3::BusyException, Store::Retryable => e
          rollback_quietly
          attempts += 1
          if attempts < MAX_BUSY_RETRIES
            sleep(0.01 * attempts)
            retry
          end
          raise Store::Error, "SQLite ocupado após #{attempts} tentativas: #{e.message}"
        rescue Exception # rubocop:disable Lint/RescueException
          rollback_quietly
          raise
        end
      end

      def reset!
        write_tx do
          @db.execute("DELETE FROM supervised_agents_events")
          @db.execute("DELETE FROM supervised_agents_contexts")
          @db.execute("DELETE FROM supervised_agents_agents")
          @db.execute("DELETE FROM supervised_agents_runs")
          @db.execute("DELETE FROM sqlite_sequence WHERE name = 'supervised_agents_events'")
        end
      end

      def close
        @db.close unless @db.closed?
      rescue SQLite3::Exception
        nil
      end

      private

      def rollback_quietly
        @db.execute("ROLLBACK")
      rescue SQLite3::Exception
        nil
      end
    end
  end
end
