# frozen_string_literal: true

require_relative "test_helper"
require "open3"
require "timeout"

# Integração com Rails: roda um script em processo separado que inicializa uma
# app Rails mínima (ActiveRecord + ActiveJob), executa o generator
# supervised_agents:install, roda a migration e valida Runtime, Store, models
# ActiveRecord e jobs contra SQLite no banco primário e em um banco separado.
class RailsIntegrationTest < Minitest::Test
  include TestHelpers

  SCRIPT = File.expand_path("support/rails_phase.rb", __dir__)
  LIB = File.expand_path("../lib", __dir__)

  def setup
    super
    @rails_tmp = Dir.mktmpdir("supervised-agents-rails-")
  end

  def teardown
    FileUtils.remove_entry(@rails_tmp) if @rails_tmp && Dir.exist?(@rails_tmp)
    super
  end

  def write_database_yml(root, mode)
    dir = File.join(root, "config")
    FileUtils.mkdir_p(dir)
    FileUtils.mkdir_p(File.join(root, "storage"))
    yaml = case mode
           when "separate"
             <<~YAML
               test:
                 primary:
                   adapter: sqlite3
                   database: storage/test.sqlite3
                 agents:
                   adapter: sqlite3
                   database: storage/agents.sqlite3
                   migrations_paths: db/agents_migrate
             YAML
           when "postgres"
             <<~YAML
               test:
                 primary:
                   adapter: sqlite3
                   database: storage/test.sqlite3
                 agents:
                   adapter: postgresql
                   url: #{postgres_test_url.inspect}
                   migrations_paths: db/agents_migrate
             YAML
           else
             <<~YAML
               test:
                 primary:
                   adapter: sqlite3
                   database: storage/test.sqlite3
             YAML
           end
    File.write(File.join(dir, "database.yml"), yaml)
  end

  def run_phase(phase, mode, root)
    env = {
      "RAILS_ENV" => "test",
      "SUPERVISED_AGENTS_DB" => nil,
      "SUPERVISED_AGENTS_DATABASE_URL" => nil
    }
    env["SUPERVISED_AGENTS_TEST_DATABASE_URL"] = postgres_test_url if postgres_test_mode?
    stdout = stderr = status = nil
    Timeout.timeout(90) do
      stdout, stderr, status = Open3.capture3(
        env, RbConfig.ruby, SCRIPT, phase, mode, root
      )
    end
    unless status.success?
      flunk "#{phase}/#{mode} falhou (exit=#{status.exitstatus})\nSTDOUT:\n#{stdout}\nSTDERR:\n#{stderr}"
    end
    [stdout, stderr]
  end

  def exercise_mode(mode)
    root = File.join(@rails_tmp, "rails-#{mode}")
    FileUtils.mkdir_p(root)
    write_database_yml(root, mode)

    out, _err = run_phase("generate", mode, root)
    assert_includes out, "GENERATE OK mode=#{mode}"

    out, _err = run_phase("verify", mode, root)
    assert_includes out, "VERIFY OK mode=#{mode}"
  end

  def test_rails_primary_database_install_migration_models_e_jobs
    exercise_mode("primary")
  end

  def test_rails_separate_database_connects_to_install_migration_models_e_jobs
    exercise_mode("separate")
  end

  def test_rails_separate_postgresql_database_migration_models_e_jobs
    skip "defina SUPERVISED_AGENTS_TEST_DATABASE_URL para testar Rails + PostgreSQL" unless postgres_test_mode?

    exercise_mode("postgres")
  end
end
