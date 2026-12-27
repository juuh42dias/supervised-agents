#!/usr/bin/env ruby
# frozen_string_literal: true

# Demo do experimento Ractor: mesmo cenário da demo principal (falha simulada
# do 'pesquisador' no passo 2 da geração 1 e retomada do contexto em SQLite),
# mas com cada ator rodando em um Ractor próprio.
#
#   bundle exec ruby experiments/ractor/demo.rb
#   bundle exec ruby experiments/ractor/demo.rb --db tmp/ractor-demo.db
#
# Requer Ruby 4.0+ (Ractor::Port) e sqlite3 >= 2.12 (Ractor-safe).

require "fileutils"
require "json"
require "optparse"
require "tmpdir"
require_relative "lib/ractor_runtime"

options = { db: nil, latency_ms: 0, timeout: 20.0 }
parser = OptionParser.new do |opts|
  opts.banner = "Uso: bundle exec ruby experiments/ractor/demo.rb [opções]"
  opts.on("--db PATH", "Persiste o SQLite neste caminho (default: temporário)") { |value| options[:db] = value }
  opts.on("--latency-ms N", Integer, "Latência simulada por chamada de LLM no mock (default: 0)") { |value| options[:latency_ms] = value }
  opts.on("--timeout SEGUNDOS", Float, "Timeout total (default: 20)") { |value| options[:timeout] = value }
  opts.on("-h", "--help", "Mostra esta ajuda") do
    puts opts
    exit 0
  end
end
parser.parse!

temp_dir = options[:db] ? nil : Dir.mktmpdir("supervised-agents-ractor-")
at_exit do
  FileUtils.remove_entry(temp_dir) if temp_dir && Dir.exist?(temp_dir)
end
db_path = options[:db] ? File.expand_path(options[:db]) : File.join(temp_dir, "ractor-demo.db")
FileUtils.rm_f([db_path, "#{db_path}-wal", "#{db_path}-shm"])
FileUtils.mkdir_p(File.dirname(db_path))

Warning[:experimental] = false if Warning.respond_to?(:[]=)

runtime = SupervisedAgents::RactorExperiment::Runtime.new(
  db_path: db_path,
  config: {
    "provider" => "mock",
    "scenario" => "demo",
    "latency_ms" => options[:latency_ms],
    "base_backoff_ms" => 80,
    "max_backoff_ms" => 400,
    "max_restarts" => 3,
    "max_steps" => 12
  }
)

started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
puts "supervised-agents · experimento Ractor"
puts "Cenário: mock/demo (falha simulada do 'pesquisador' na geração 1)"
puts "SQLite: #{db_path}"
puts

run_id = runtime.start_run("Planeje o lançamento de um café gelado para uma cafeteria de bairro.")
puts "run_id=#{run_id}"
run = runtime.await(run_id, timeout: options[:timeout])
snapshot = SupervisedAgents::Store.open(db_path, migrate: false) { |store| store.snapshot(run_id) }

names = snapshot[:agents].each_with_object({}) { |agent, acc| acc[agent[:id]] = agent[:name] }
puts
puts "Linha do tempo (#{snapshot[:events].length} eventos):"
snapshot[:events].each do |event|
  next unless %w[
    supervisor_spawned subagent_spawned llm_requested subagent_crashed subagent_restart_scheduled
    subagent_completed delegate_resolved tool_executed run_completed run_failed
  ].include?(event[:type])

  agent = event[:agent_id] ? names[event[:agent_id]] : "-"
  summary = JSON.generate(event[:payload])
  summary = "#{summary[0, 150]}…" if summary.length > 150
  puts format("  #%03d %-30s %-12s %s", event[:id], event[:type], agent, summary)
end

puts
puts "Agentes:"
snapshot[:agents].each do |agent|
  context = agent[:context] || {}
  puts "  - #{agent[:name]} [#{agent[:role]}] status=#{agent[:status]} geração=#{agent[:generation]} " \
       "reinícios=#{agent[:restart_count]} passo=#{context[:step]}"
end
puts
puts "Resultado final:"
puts run[:result].to_s
puts
puts "status=#{run[:status]} erro=#{run[:error].inspect} tempo=#{(Process.clock_gettime(Process::CLOCK_MONOTONIC) - started).round(2)}s"

runtime.shutdown(grace: 4)
deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 4
sleep 0.02 while Ractor.count > 1 && Process.clock_gettime(Process::CLOCK_MONOTONIC) < deadline
puts "Ractors vivos ao final: #{Ractor.count} (1 = apenas o Ractor principal)"
