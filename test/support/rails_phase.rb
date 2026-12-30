# frozen_string_literal: true

# Script auxiliar para o teste de integração com Rails.
# Roda em processo separado para não contaminar a suíte standalone.
#
# Uso:
#   ruby test/support/rails_phase.rb generate primary|separate ROOT
#   ruby test/support/rails_phase.rb verify   primary|separate ROOT

APP_ROOT = File.expand_path(ARGV[2] || abort("uso: rails_phase.rb generate|verify primary|separate ROOT"))
root = APP_ROOT
mode = ARGV[1] or abort "modo ausente"
phase = ARGV[0] or abort "fase ausente"

$LOAD_PATH.unshift File.expand_path("../../lib", __dir__)

ENV["RAILS_ENV"] = "test"

require "rails"
require "active_record/railtie"
require "active_job/railtie"
require "supervised_agents"

FAST_CONFIG = {
  "provider" => "mock",
  "scenario" => "fast",
  "latency_ms" => 0,
  "base_backoff_ms" => 10,
  "max_backoff_ms" => 30
}.freeze

class DummyRailsApp < Rails::Application
  config.root = APP_ROOT
  config.load_defaults Rails::VERSION::STRING.to_f
  config.eager_load = false
  config.secret_key_base = "x" * 64
  config.logger = Logger.new(File::NULL)
  config.active_job.queue_adapter = :inline
  config.active_record.maintain_test_schema = false if config.active_record.respond_to?(:maintain_test_schema=)
  config.supervised_agents.default_config = FAST_CONFIG
  config.supervised_agents.keep_terminal_runs_for = 3600
end
DummyRailsApp.initialize!

def assert!(condition, message)
  abort "FALHOU: #{message}" unless condition
end

SEPARATE_LIKE = %w[separate postgres].freeze

if phase == "generate"
  require "rails/generators"
  args = SEPARATE_LIKE.include?(mode) ? ["--database=agents"] : []
  Rails::Generators.invoke("supervised_agents:install", args, destination_root: root, behavior: :invoke)

  migration = Dir["#{root}/db/**/*create_supervised_agents_tables.rb"].first
  initializer = File.join(root, "config/initializers/supervised_agents.rb")
  assert!(migration, "migration não foi gerada")
  assert!(File.exist?(initializer), "initializer não foi gerado")
  if SEPARATE_LIKE.include?(mode)
    assert!(migration.include?("db/agents_migrate"), "migration deveria ir para db/agents_migrate (foi: #{migration})")
    content = File.read(initializer)
    assert!(content.include?("connects_to = { database: { writing: :agents } }"), "initializer sem connects_to")
  else
    assert!(migration.include?("db/migrate"), "migration deveria ir para db/migrate (foi: #{migration})")
  end
  assert!(File.read(initializer).include?("auto_migrate = false"), "initializer deveria desligar auto_migrate")
  puts "GENERATE OK mode=#{mode} migration=#{migration.delete_prefix("#{root}/")}"
  exit 0
end

# ---- fase verify -----------------------------------------------------------

assert!(SupervisedAgents.config.connects_to.nil? == (mode == "primary"),
        "connects_to inesperado: #{SupervisedAgents.config.connects_to.inspect}")
assert!(SupervisedAgents.config.auto_migrate == false, "auto_migrate deveria ser false via initializer")
assert!(SupervisedAgents.config.default_config["scenario"] == "fast", "default_config não veio do config da app")
assert!(SupervisedAgents.config.keep_terminal_runs_for == 3600, "keep_terminal_runs_for não veio do config da app")

# No modo separate/postgres, roda a migration na conexão agents.
if SEPARATE_LIKE.include?(mode)
  ActiveRecord::Base.establish_connection(:agents)
  if mode == "postgres"
    # Garante que a migration crie as tabelas do zero no PostgreSQL.
    ActiveRecord::Base.connection.execute(
      "DROP TABLE IF EXISTS supervised_agents_events, supervised_agents_contexts, " \
      "supervised_agents_agents, supervised_agents_runs CASCADE"
    )
  end
end
ActiveRecord::Migration.verbose = false
migration_file = Dir["#{root}/db/**/*create_supervised_agents_tables.rb"].first
abort "migration ausente" unless migration_file
load migration_file
CreateSupervisedAgentsTables.new.migrate(:up)

conn = ActiveRecord::Base.connection
%w[supervised_agents_runs supervised_agents_agents supervised_agents_contexts supervised_agents_events].each do |table|
  assert!(conn.table_exists?(table), "tabela #{table} ausente")
end

if mode == "postgres"
  pg_url = ENV.fetch("SUPERVISED_AGENTS_TEST_DATABASE_URL")
  expected_db = SupervisedAgents::Database.resolve(pg_url)
  actual_db = SupervisedAgents.default_database
  assert!(actual_db.postgresql?, "Store deveria usar PostgreSQL (usou #{actual_db.inspect})")
  assert!(actual_db.pg_params[:dbname] == expected_db.pg_params[:dbname],
          "Store deveria usar o banco #{expected_db.pg_params[:dbname]} (usou #{actual_db})")
  assert!(SupervisedAgents::Record.connection_db_config.adapter == "postgresql",
          "models deveriam usar PostgreSQL (usaram #{SupervisedAgents::Record.connection_db_config.adapter})")
  assert!(SupervisedAgents::Record.connection_db_config.database == expected_db.pg_params[:dbname],
          "models deveriam usar o banco #{expected_db.pg_params[:dbname]}")
else
  expected_db_suffix = mode == "separate" ? "agents.sqlite3" : "test.sqlite3"
  assert!(SupervisedAgents.default_database.path.end_with?(expected_db_suffix),
          "Store deveria usar #{expected_db_suffix} (usou #{SupervisedAgents.default_database.path})")
  assert!(SupervisedAgents::Record.connection_db_config.database.end_with?(expected_db_suffix),
          "models deveriam usar #{expected_db_suffix} (usaram #{SupervisedAgents::Record.connection_db_config.database})")
end

# ---- Runtime + Store usando a configuração do Rails ------------------------
runtime = SupervisedAgents.runtime
assert!(runtime.database == SupervisedAgents.default_database, "Runtime deveria usar o banco configurado")
run_id = runtime.start_run("Planeje um café gelado no Rails #{mode}", idempotency_key: "rails-#{mode}")
run = runtime.await(run_id, timeout: 15)
assert!(run[:status] == "completed", "run deveria completar: #{run[:error]}")
assert!(run[:result].include?("Relatório do pesquisador"), "resultado inesperado: #{run[:result]}")
assert!(run[:idempotency_key] == "rails-#{mode}", "idempotency_key não persistida")
runtime.shutdown

# ---- Models ActiveRecord ---------------------------------------------------
run_model = SupervisedAgents::Run.find(run_id)
assert!(run_model.status == "completed", "Run#status")
assert!(run_model.config["scenario"] == "fast", "Run#config serializado")
assert!(run_model.terminal? && !run_model.live?, "predicados de status")
assert!(run_model.agents.count == 3, "deveria ter 3 agentes, tem #{run_model.agents.count}")
assert!(run_model.supervisor_agent.role == "supervisor", "supervisor_agent")
assert!(run_model.subagents.completed.count == 2, "subagentes completed")
assert!(run_model.events.of_type("run_completed").count == 1, "evento run_completed")
assert!(run_model.events.of_type("run_created").first.payload["idempotency_key"] == "rails-#{mode}", "payload do evento")
context = run_model.supervisor_agent.context
assert!(context && context.data["messages"].is_a?(Array), "contexto do supervisor via association")
assert!(SupervisedAgents::Run.live.count.zero?, "nenhum run live")
assert!(SupervisedAgents::Run.terminal.for_key("rails-#{mode}").count == 1, "scope for_key")
assert!(SupervisedAgents::Run.newest_first.first.id == run_id, "scope newest_first")
assert!(SupervisedAgents::Agent.subagents.count == 2, "scope subagents")

# ---- RunJob (ActiveJob) ----------------------------------------------------
job_result = SupervisedAgents::RunJob.perform_now("Objetivo via RunJob", {}, { "idempotency_key" => "job-#{mode}" })
assert!(job_result["status"] == "completed", "RunJob deveria completar: #{job_result.inspect}")
assert!(job_result["run_id"].start_with?("run_"), "RunJob run_id")
job_run = SupervisedAgents::Run.find(job_result["run_id"])
assert!(job_run.events.of_type("run_created").first.payload["idempotency_key"] == "job-#{mode}", "chave no job")

# ---- Run#halt! + Run#resume! (ResumeJob inline) ----------------------------
slow_runtime = SupervisedAgents::Runtime.new(config: {
  "provider" => "mock", "scenario" => "slow", "latency_ms" => 80,
  "base_backoff_ms" => 10, "max_backoff_ms" => 30
})
slow_id = slow_runtime.start_run("Run para pausar e retomar no Rails")
sleep 0.12
paused = SupervisedAgents::Run.find(slow_id).halt!(reason: "revisão humana")
assert!(paused.status == "halted" && paused.halt_reason == "revisão humana", "Run#halt!: #{paused.attributes.inspect}")
halted_run = slow_runtime.await(slow_id, timeout: 5)
assert!(halted_run[:status] == "halted", "await deveria retornar halted (foi #{halted_run[:status]})")
deadline = Time.now + 5
sleep 0.02 while slow_runtime.active_run?(slow_id) && Time.now < deadline
assert!(!slow_runtime.active_run?(slow_id), "atores deveriam parar após halt")
slow_runtime.shutdown

ar_paused = SupervisedAgents::Run.find(slow_id)
ar_paused.resume! # enfileira ResumeJob (adapter inline => executa já)
ar_paused.reload
assert!(ar_paused.status == "completed", "Run#resume! deveria concluir o run (status=#{ar_paused.status}, erro=#{ar_paused.error})")

# ---- Run#cancel! em run ativo ----------------------------------------------
cancel_runtime = SupervisedAgents::Runtime.new(config: {
  "provider" => "mock", "scenario" => "slow", "latency_ms" => 80,
  "base_backoff_ms" => 10, "max_backoff_ms" => 30
})
cancel_id = cancel_runtime.start_run("Run para cancelar no Rails")
sleep 0.12
cancelled = SupervisedAgents::Run.find(cancel_id).cancel!(reason: "não precisa mais")
assert!(cancelled.status == "cancelled" && cancelled.terminal?, "Run#cancel!")
cancelled_run = cancel_runtime.await(cancel_id, timeout: 5)
assert!(cancelled_run[:status] == "cancelled", "await deveria retornar cancelled")
deadline = Time.now + 5
sleep 0.02 while cancel_runtime.active_run?(cancel_id) && Time.now < deadline
assert!(!cancel_runtime.active_run?(cancel_id), "atores deveriam parar após cancel")
cancel_runtime.shutdown
assert!(SupervisedAgents::Run.find(cancel_id).events.of_type("run_cancelled").count == 1, "evento run_cancelled")

# ---- HousekeepingJob -------------------------------------------------------
terminal_before = SupervisedAgents::Run.terminal.count
assert!(terminal_before >= 3, "deveria haver >= 3 runs terminais (tem #{terminal_before})")
deleted = SupervisedAgents::HousekeepingJob.perform_now(0)
assert!(deleted == terminal_before, "HousekeepingJob deveria remover #{terminal_before} runs (removeu #{deleted})")
assert!(SupervisedAgents::Run.terminal.count.zero?, "runs terminais deveriam ter sido removidos")
assert!(SupervisedAgents::Event.where(run_id: run_id).count.zero?, "eventos removidos em cascata")
assert!(SupervisedAgents::Agent.where(run_id: run_id).count.zero?, "agentes removidos em cascata")

puts "VERIFY OK mode=#{mode}"
