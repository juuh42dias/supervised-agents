# frozen_string_literal: true

module SupervisedAgents
  class Store
    # Adapter PostgreSQL (gem pg). Cada Store/ator abre sua própria conexão.
    # Escritas rodam em transação com retry para deadlock/serialization failure;
    # leituras dentro de write_tx usam SELECT ... FOR UPDATE nos helpers do Store.
    class PostgresAdapter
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
          id BIGSERIAL PRIMARY KEY,
          run_id TEXT NOT NULL REFERENCES supervised_agents_runs(id) ON DELETE CASCADE,
          agent_id TEXT,
          type TEXT NOT NULL,
          payload TEXT NOT NULL DEFAULT '{}',
          created_at TEXT NOT NULL
        );

        CREATE INDEX IF NOT EXISTS idx_supervised_agents_events_run
          ON supervised_agents_events(run_id, id);
      SQL

      MAX_TX_RETRIES = 8

      attr_reader :affected_rows

      def initialize(database, migrate: true)
        @database = database
        @conn = connect(database)
        migrate! if migrate
        @affected_rows = 0
      rescue Store::Error
        raise
      end

      def dialect
        :postgresql
      end

      def supports_row_locks?
        true
      end

      def execute(sql, binds = [])
        pg_sql = binds.empty? ? sql : Placeholders.convert(sql)
        params = binds.map { |bind| bind.nil? ? nil : bind.to_s }
        result = @conn.exec_params(pg_sql, params)
        @affected_rows = result.cmd_tuples
        result.to_a
      rescue PG::UniqueViolation => e
        raise Store::Conflict, "conflito de unicidade no PostgreSQL: #{e.message.strip}"
      rescue PG::TRDeadlockDetected, PG::TRSerializationFailure => e
        raise Store::Retryable, e.message.strip
      rescue PG::UndefinedTable => e
        raise Store.missing_schema_error(e.message.strip)
      rescue PG::Error => e
        raise Store::Error, "erro PostgreSQL: #{e.message.strip}"
      ensure
        result&.clear
      end

      def write_tx
        attempts = 0
        begin
          @conn.exec("BEGIN")
          result = yield
          @conn.exec("COMMIT")
          result
        rescue Store::Retryable, PG::TRDeadlockDetected, PG::TRSerializationFailure => e
          rollback_quietly
          attempts += 1
          if attempts < MAX_TX_RETRIES
            sleep(0.005 * attempts + rand * 0.005)
            retry
          end
          raise Store::Error, "transação PostgreSQL não concluída após #{attempts} tentativas: #{e.message}"
        rescue Exception # rubocop:disable Lint/RescueException
          rollback_quietly
          raise
        end
      end

      def reset!
        write_tx do
          @conn.exec(
            "TRUNCATE TABLE supervised_agents_events, supervised_agents_contexts, " \
            "supervised_agents_agents, supervised_agents_runs RESTART IDENTITY CASCADE"
          )
        end
      end

      def close
        @conn.close unless @conn.nil? || @conn.finished?
      rescue PG::Error
        nil
      end

      private

      def connect(database)
        begin
          require "pg"
        rescue LoadError
          raise Store::Error,
                "o backend PostgreSQL exige a gem 'pg' (adicione `gem \"pg\"` ao Gemfile)"
        end

        begin
          conn = PG.connect(database.pg_params)
          # Evita NOTICE "already exists, skipping" dos CREATE ... IF NOT EXISTS
          # em cada conexão nova (cada ator abre a sua).
          conn.exec("SET client_min_messages TO warning")
          conn
        rescue PG::Error => e
          raise Store::Error,
                "falha ao conectar no PostgreSQL (#{database}): #{e.message.strip}"
        end
      end

      def migrate!
        @conn.exec(SCHEMA)
      rescue PG::Error => e
        raise Store::Error, "falha ao migrar schema PostgreSQL (#{@database}): #{e.message.strip}"
      end

      def rollback_quietly
        @conn.exec("ROLLBACK")
      rescue PG::Error
        nil
      end
    end

    # Converte placeholders `?` em `$1, $2, ...` para o PostgreSQL, ignorando
    # interrogações dentro de strings SQL.
    module Placeholders
      module_function

      def convert(sql)
        index = 0
        in_single = false
        in_double = false
        out = +""
        sql.each_char do |char|
          case char
          when "'"
            in_single = !in_single unless in_double
            out << char
          when '"'
            in_double = !in_double unless in_single
            out << char
          when "?"
            if !in_single && !in_double
              index += 1
              out << "$#{index}"
            else
              out << char
            end
          else
            out << char
          end
        end
        out
      end
    end
  end
end
