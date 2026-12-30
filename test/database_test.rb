# frozen_string_literal: true

require_relative "test_helper"
require "pathname"

class DatabaseTest < Minitest::Test
  D = SupervisedAgents::Database

  def test_resolve_sqlite_por_caminho_url_hash_e_pathname
    Dir.mktmpdir do |dir|
      absolute = File.join(dir, "state.db")

      db = D.resolve("state.db")
      assert db.sqlite?
      assert_equal File.expand_path("state.db"), db.path
      assert_equal "state.db", File.basename(db.path)

      rel = D.resolve("storage/app.db", root: dir)
      assert_equal File.join(dir, "storage/app.db"), rel.path

      url = D.resolve("sqlite://#{absolute}")
      assert url.sqlite?
      assert_equal absolute, url.path

      rails_url = D.resolve("sqlite3:storage/rails.sqlite3", root: dir)
      assert_equal File.join(dir, "storage/rails.sqlite3"), rails_url.path

      assert_equal absolute, D.resolve(Pathname.new(absolute)).path

      from_hash = D.resolve({ adapter: "sqlite3", database: "db/x.sqlite3" }, root: dir)
      assert_equal File.join(dir, "db/x.sqlite3"), from_hash.path
      assert_equal "SQLite", from_hash.label
      assert_equal({ adapter: "sqlite3", database: File.join(dir, "db/x.sqlite3") }, from_hash.to_active_record_config)
      assert_equal({ adapter: "sqlite3", database: absolute }, D.resolve(absolute).to_active_record_config)
    end
  end

  def test_resolve_postgres_url_extrai_parametros_e_esconde_senha
    db = D.resolve("postgres://alice:s3cr3t@db.example.com:5433/agents?sslmode=require&pool=10&application_name=sa")
    assert db.postgresql?
    assert_equal({
      host: "db.example.com", port: 5433, user: "alice", password: "s3cr3t",
      dbname: "agents", sslmode: "require", application_name: "sa"
    }, db.pg_params)
    assert_equal "PostgreSQL", db.label
    assert_equal "postgresql://db.example.com:5433/agents", db.to_s
    refute_includes db.to_s, "s3cr3t"
    refute_includes db.to_s, "alice"

    ar = db.to_active_record_config
    assert_equal "postgresql", ar[:adapter]
    assert_equal "agents", ar[:database]
    assert_equal "alice", ar[:username]
    assert_equal "s3cr3t", ar[:password]
    assert_equal "db.example.com", ar[:host]
    assert_equal 5433, ar[:port]
    assert_equal "require", ar[:sslmode]

    socket_like = D.resolve("postgresql:///meu_banco")
    assert_equal({ dbname: "meu_banco" }, socket_like.pg_params)
  end

  def test_resolve_postgres_por_hash_estilo_active_record
    db = D.resolve({
      "adapter" => "postgresql", "host" => "127.0.0.1", "port" => 5432,
      "database" => "app_agents", "username" => "postgres", "password" => "pw",
      "pool" => 20, "encoding" => "unicode", "sslmode" => "disable"
    })
    assert db.postgresql?
    assert_equal "app_agents", db.pg_params[:dbname]
    assert_equal "postgres", db.pg_params[:user]
    assert_equal "pw", db.pg_params[:password]
    assert_equal 5432, db.pg_params[:port]
    assert_equal "disable", db.pg_params[:sslmode]
    # chaves só do ActiveRecord são ignoradas
    refute db.pg_params.key?(:pool)

    overridden = D.resolve({ adapter: "postgresql", url: "postgres://localhost/base", database: "outro" })
    assert_equal "outro", overridden.pg_params[:dbname]
    assert_equal "localhost", overridden.pg_params[:host]
  end

  def test_banco_invalido_ou_adapter_nao_suportado_levanta_erro
    assert_raises(D::Error) { D.resolve("") }
    assert_raises(D::Error) { D.resolve(":memory:") }
    assert_raises(D::Error) { D.resolve("mysql2://localhost/db") }
    assert_raises(D::Error) { D.resolve({ adapter: "mysql2", database: "db" }) }
    assert_raises(D::Error) { D.resolve({ adapter: "sqlite3" }) }
    assert_raises(D::Error) { D.resolve("postgres://[url-invalida") }
  end

  def test_store_open_aceita_url_sqlite_e_runtime_aceita_database
    Dir.mktmpdir do |dir|
      path = File.join(dir, "sub", "state.db")
      url = "sqlite://#{path}"
      SupervisedAgents::Store.open(url) do |store|
        assert store.database.sqlite?
        assert_equal path, store.database.path
        store.reset!
      end
      assert File.exist?(path)

      runtime = SupervisedAgents::Runtime.new(
        database: url,
        config: { "provider" => "mock", "scenario" => "fast", "latency_ms" => 0, "base_backoff_ms" => 10, "max_backoff_ms" => 30 }
      )
      run_id = runtime.start_run("Run via URL sqlite")
      run = runtime.await(run_id, timeout: 5)
      assert_equal "completed", run[:status], run[:error]
      runtime.shutdown
    end
  end

  def test_configuracao_global_default_database_e_runtime
    Dir.mktmpdir do |dir|
      path = File.join(dir, "cfg.db")
      old_config = SupervisedAgents.config
      begin
        SupervisedAgents.reset_config!
        SupervisedAgents.configure do |config|
          config.database = path
          config.default_config = { "provider" => "mock", "scenario" => "fast", "latency_ms" => 0,
                                    "base_backoff_ms" => 10, "max_backoff_ms" => 30 }
          config.keep_terminal_runs_for = 123
        end
        assert_equal path, SupervisedAgents.default_database.path
        runtime = SupervisedAgents.runtime
        assert_equal path, runtime.db_path
        assert_equal "fast", runtime.default_config["scenario"]
        runtime.shutdown
      ensure
        SupervisedAgents.instance_variable_set(:@config, old_config)
      end
    end
  end
end
