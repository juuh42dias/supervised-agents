#!/usr/bin/env ruby
# frozen_string_literal: true

# Prova real ponta a ponta: LLM via HTTP (OpenAI-compatible) + falhas causadas
# por sinais Unix reais (SIGUSR1 em subagentes e SIGUSR2 no supervisor),
# verificando retomada pelo contexto persistido no SQLite.
#
# Uso típico (OpenCode Go):
#   export OPENAI_API_KEY="$OPENCODE_API_KEY_SELF_AGENT"
#   bundle exec ruby scripts/real_llm_failure_proof.rb
#
# Variáveis opcionais:
#   REAL_BASE_URL  (default: https://opencode.ai/inference/go/openai/v1)
#   REAL_MODEL     (default: glm-5.3-flash)
#   PROOF_DB       (default: tmp/real/failure-proof-<timestamp>.db)
#   PROOF_JSON     (default: <PROOF_DB sem .db>.json)
#   PROOF_TIMEOUT  (default: 240 segundos)
#   PROOF_FRESH=1  remove PROOF_DB/WAL/SHM antes de começar
#
# A chave NUNCA é impressa nem gravada no SQLite.

$LOAD_PATH.unshift(File.expand_path("../lib", __dir__))
require "supervised_agents"
require "fileutils"
require "json"

class RealLLMFailureProof
  class ProofError < StandardError; end

  GOAL = "Planeje o lançamento de um café gelado para uma cafeteria de bairro. " \
         "Delegue a pesquisa de mercado e a redação do plano a subagentes."

  def initialize
    @api_key = (ENV["OPENAI_API_KEY"] || ENV["OPENCODE_API_KEY"]).to_s
    @base_url = ENV.fetch("REAL_BASE_URL", "https://opencode.ai/inference/go/openai/v1")
    @model = ENV.fetch("REAL_MODEL", "glm-5.3-flash")
    @timeout = Float(ENV.fetch("PROOF_TIMEOUT", "240"))
    stamp = Time.now.utc.strftime("%Y%m%d-%H%M%S")
    @db_path = File.expand_path(ENV.fetch("PROOF_DB", File.join(Dir.pwd, "tmp", "real", "failure-proof-#{stamp}.db")))
    @json_path = File.expand_path(ENV.fetch("PROOF_JSON", @db_path.sub(/\.db\z/, ".json")))
    @triggers = []
    @checks = []
    @started_at = monotonic
  end

  def run
    if @api_key.empty?
      warn "erro: defina OPENAI_API_KEY (ex.: export OPENAI_API_KEY=\"$OPENCODE_API_KEY_SELF_AGENT\")"
      return 1
    end

    prepare_files
    @runtime = SupervisedAgents::Runtime.new(
      db_path: @db_path,
      config: {
        "provider" => "openai",
        "base_url" => @base_url,
        "model" => @model,
        "max_restarts" => 2,
        "max_steps" => 12,
        "base_backoff_ms" => 500,
        "max_backoff_ms" => 4_000,
        "llm_timeout_ms" => 180_000
      }
    )
    @dispatcher = SupervisedAgents::Signals.install!(@runtime)
    @run_id = @runtime.start_run(GOAL)
    @reader = SupervisedAgents::Store.new(@db_path, migrate: false)

    puts "== supervised-agents · prova real de falha com LLM =="
    puts "run_id: #{@run_id}"
    puts "modelo: #{@model} @ #{@base_url}"
    puts "sqlite: #{@db_path}"
    puts

    phase_sigusr1_subagent
    phase_sigusr2_supervisor
    final = @runtime.await(@run_id, timeout: remaining_timeout, poll_interval: 0.02)
    snapshot = @reader.snapshot(@run_id)

    verify(snapshot)
    write_report(snapshot, final)
    print_summary(snapshot, final)
    @checks.all? { |check| check["ok"] } ? 0 : 1
  rescue ProofError, SupervisedAgents::Runtime::TimeoutError, SupervisedAgents::LLM::Error => e
    warn "\nprova interrompida: #{e.class}: #{e.message}"
    print_summary(@reader&.snapshot(@run_id), nil) if @run_id
    write_report(@reader.snapshot(@run_id), nil) if @run_id && @reader
    1
  ensure
    @dispatcher&.uninstall!
    @runtime&.shutdown
    @reader&.close
  end

  private

  def prepare_files
    FileUtils.mkdir_p(File.dirname(@db_path))
    FileUtils.mkdir_p(File.dirname(@json_path))
    return unless ENV["PROOF_FRESH"] == "1"

    [@db_path, "#{@db_path}-wal", "#{@db_path}-shm"].each { |path| File.delete(path) if File.exist?(path) }
  end

  def phase_sigusr1_subagent
    puts "[1/4] aguardando o primeiro LLM real de um subagente (geração 1)..."
    _snapshot, trigger = wait_until(timeout: remaining_timeout, label: "primeiro llm_requested de subagente") do |snap|
      raise ProofError, "run terminou antes de um subagente chamar o LLM" if terminal_run?(snap[:run][:status])

      names = agent_names(snap)
      snap[:events].find do |event|
        event[:type] == "llm_requested" &&
          names[event[:agent_id]] &&
          !supervisor_id?(snap, event[:agent_id]) &&
          event[:payload]["role"] == "subagent" &&
          event[:payload]["step"].to_i == 1 &&
          event[:payload]["generation"].to_i == 1
      end
    end

    agent = agent_names(_snapshot)[trigger[:agent_id]]
    puts "[1/4] chamada real em andamento para '#{agent}' (evento ##{trigger[:id]}); enviando SIGUSR1 ao processo #{Process.pid}..."
    send_signal("USR1", phase: "sigusr1_subagent", trigger: trigger, agent: agent)

    wait_until(timeout: 45, label: "subagent_crashed SIGUSR1 + subagent_spawned geração 2") do |snap|
      crashed = snap[:events].any? do |event|
        event[:type] == "subagent_crashed" && event[:payload]["reason"].to_s.include?("SIGUSR1")
      end
      respawned = snap[:events].any? do |event|
        event[:type] == "subagent_spawned" && event[:payload]["mode"] == "respawn" &&
          event[:payload]["generation"].to_i >= 2
      end
      crashed && respawned
    end
    puts "[2/4] SIGUSR1 tratado: subagente interrompido e nova geração spawned do checkpoint."
  end

  def phase_sigusr2_supervisor
    puts "[2/4] aguardando subagentes concluírem e o supervisor iniciar a próxima chamada real (geração 1)..."
    _snapshot, trigger = wait_until(timeout: remaining_timeout, label: "llm_requested do supervisor após subagentes") do |snap|
      if terminal_run?(snap[:run][:status])
        raise ProofError, "run terminou antes do supervisor iniciar uma nova chamada real (status=#{snap[:run][:status]})"
      end

      completed = snap[:events].select { |event| event[:type] == "subagent_completed" }
      next if completed.empty?

      last_completed_id = completed.map { |event| event[:id] }.max
      snap[:events].find do |event|
        event[:type] == "llm_requested" &&
          supervisor_id?(snap, event[:agent_id]) &&
          event[:payload]["role"] == "supervisor" &&
          event[:payload]["generation"].to_i == 1 &&
          event[:id] > last_completed_id
      end
    end

    puts "[2/4] supervisor fará a chamada real de passo #{trigger[:payload]["step"]} (evento ##{trigger[:id]}) " \
         "com resultados já persistidos; enviando SIGUSR2 ao processo #{Process.pid}..."
    send_signal("USR2", phase: "sigusr2_supervisor", trigger: trigger, agent: "supervisor")

    wait_until(timeout: 60, label: "supervisor_crashed SIGUSR2 + supervisor_spawned geração 2") do |snap|
      crashed = snap[:events].any? do |event|
        event[:type] == "supervisor_crashed" && event[:payload]["reason"].to_s.include?("SIGUSR2")
      end
      respawned = snap[:events].any? do |event|
        event[:type] == "supervisor_spawned" && event[:payload]["mode"] == "respawn" &&
          event[:payload]["generation"].to_i >= 2
      end
      crashed && respawned
    end
    puts "[3/4] SIGUSR2 tratado: supervisor interrompido e nova geração spawned com o contexto do SQLite."
    puts "[3/4] aguardando a nova geração concluir as chamadas reais restantes (timeout restante: #{remaining_timeout.round(1)}s)..."
  end

  def send_signal(signal, phase:, trigger:, agent:)
    Process.kill(signal, Process.pid)
    @triggers << {
      "phase" => phase,
      "signal" => "SIG#{signal}",
      "sent_at" => Time.now.utc.iso8601(3),
      "trigger_event_id" => trigger[:id],
      "trigger_agent" => agent,
      "trigger_payload" => trigger[:payload]
    }
  end

  def verify(snapshot)
    run = snapshot[:run]
    agents = snapshot[:agents]
    events = snapshot[:events]
    root = agents.find { |agent| agent[:name] == "supervisor" }
    subagents = agents.reject { |agent| agent[:name] == "supervisor" }
    recovered_subagents = subagents.select do |agent|
      agent[:generation].to_i >= 2 && agent[:status] == "completed"
    end
    crashed_subagents = events.select do |event|
      event[:type] == "subagent_crashed" && event[:payload]["reason"].to_s.include?("SIGUSR1")
    end
    respawned_subagents = events.select do |event|
      event[:type] == "subagent_spawned" && event[:payload]["mode"] == "respawn" && event[:payload]["generation"].to_i >= 2
    end
    supervisor_crash = events.find do |event|
      event[:type] == "supervisor_crashed" && event[:payload]["reason"].to_s.include?("SIGUSR2")
    end
    supervisor_respawn = events.find do |event|
      event[:type] == "supervisor_spawned" && event[:payload]["mode"] == "respawn" && event[:payload]["generation"].to_i >= 2
    end
    root_calls = events.select do |event|
      event[:type] == "llm_requested" && event[:agent_id] == root[:id] && event[:payload]["role"] == "supervisor"
    end

    trigger_respawn_id = supervisor_respawn ? supervisor_respawn[:id] : Float::INFINITY
    root_calls_after_respawn = root_calls.select { |event| event[:id] > trigger_respawn_id }
    completed_after_respawn = events.any? do |event|
      event[:type] == "run_completed" && event[:id] > trigger_respawn_id
    end

    root_delegate_results = []
    root_context = root[:context] || {}
    root_context.fetch(:data, {}).fetch("messages", []).each do |message|
      next unless message["role"] == "tool" && message["name"] == "delegate"

      parsed = JSON.parse(message["content"].to_s)
      root_delegate_results << parsed if parsed.is_a?(Hash)
    rescue JSON::ParserError
      nil
    end
    ok_results = root_delegate_results.select { |result| result["ok"] && result["result"].to_s.strip.length.positive? }

    check("run terminou completed", run[:status] == "completed", "status=#{run[:status]} erro=#{run[:error]}")
    check("resultado final real não vazio", run[:result].to_s.strip.length > 80, "tamanho=#{run[:result].to_s.length}")
    check("SIGUSR1 interrompeu subagente real", !crashed_subagents.empty?,
          "subagent_crashed(SIGUSR1)=#{crashed_subagents.length}")
    check("subagente teve nova geração spawned", !respawned_subagents.empty?,
          "subagent_spawned(respawn)=#{respawned_subagents.map { |e| [e[:payload]["name"], e[:payload]["generation"]] }.inspect}")
    check("subagente retomado concluiu com o mesmo agente lógico", !recovered_subagents.empty?,
          recovered_subagents.map { |a| "#{a[:name]}=#{a[:status]} geração=#{a[:generation]} reinícios=#{a[:restart_count]}" }.join(", "))
    check("todos os subagentes concluíram", subagents.all? { |agent| agent[:status] == "completed" },
          subagents.map { |a| "#{a[:name]}=#{a[:status]}/geração #{a[:generation]}" }.join(", "))
    check("SIGUSR2 interrompeu o supervisor real", !supervisor_crash.nil?,
          supervisor_crash ? "evento ##{supervisor_crash[:id]}" : "sem supervisor_crashed(SIGUSR2)")
    check("supervisor teve nova geração spawned", !supervisor_respawn.nil?,
          supervisor_respawn ? "geração #{supervisor_respawn[:payload]["generation"]} (evento ##{supervisor_respawn[:id]})" : "sem respawn")
    check("supervisor final é a geração 2", root[:status] == "completed" && root[:generation].to_i == 2,
          "status=#{root[:status]} geração=#{root[:generation]} reinícios=#{root[:restart_count]}")
    check("nova geração do supervisor chamou o LLM real novamente", !root_calls_after_respawn.empty?,
          root_calls_after_respawn.map { |e| "passo #{e[:payload]["step"]}/geração #{e[:payload]["generation"]}" }.join(", "))
    check("run_completed emitido depois do respawn do supervisor", completed_after_respawn)
    check("contexto do root contém resultados reais de delegate", !ok_results.empty?,
          "resultados ok=#{ok_results.length}/#{root_delegate_results.length}: " \
          "#{ok_results.map { |r| "#{r["agent"]}(#{r["result"].to_s.length} chars)" }.join(", ")}")
    check("subagentes não foram reiniciados pelo SIGUSR2",
          subagents.none? { |agent| agent[:error].to_s.include?("SIGUSR2") })

    @snapshot = snapshot
  end

  def write_report(snapshot, _final)
    report = {
      "run_id" => @run_id,
      "model" => @model,
      "base_url" => @base_url,
      "db_path" => @db_path,
      "elapsed_seconds" => (monotonic - @started_at).round(2),
      "triggers" => @triggers,
      "checks" => @checks,
      "run" => snapshot && snapshot[:run] && snapshot[:run].reject { |key, _| key == :result },
      "agents" => snapshot ? snapshot[:agents].map { |agent| summarize_agent(agent) } : [],
      "events" => snapshot ? snapshot[:events].map { |event| summarize_event(event) } : []
    }
    File.write(@json_path, JSON.pretty_generate(report))
  end

  def print_summary(snapshot, final)
    puts
    puts "== Resultado =="
    @checks.each do |check|
      ok = check["ok"]
      puts "  [#{ok ? "OK" : "FALHOU"}] #{check["name"]}#{check["detail"] ? " — #{check["detail"]}" : ""}"
    end
    if final
      puts
      puts "run: #{final[:id]} status=#{final[:status]} (erro=#{final[:error].inspect})"
      puts "resultado final (primeiros 700 chars):"
      puts final[:result].to_s[0, 700].gsub(/\s+/, " ")
    elsif snapshot
      puts "run: #{snapshot[:run][:id]} status=#{snapshot[:run][:status]} (prova não concluiu)"
    end
    if snapshot
      puts
      puts "agentes:"
      snapshot[:agents].each do |agent|
        puts "  - #{agent[:name]} [#{agent[:role]}] status=#{agent[:status]} geração=#{agent[:generation]} " \
             "reinícios=#{agent[:restart_count]} passo=#{agent.dig(:context, :step)}"
      end
      puts
      puts "linha do tempo (eventos-chave):"
      important = %w[
        supervisor_spawned subagent_spawned llm_requested subagent_crashed subagent_restart_scheduled
        subagent_completed supervisor_crashed supervisor_restart_scheduled delegate_resolved
        signal_received signal_interrupt tool_executed run_completed run_failed run_resumed
      ]
      snapshot[:events].select { |event| important.include?(event[:type]) }.each do |event|
        payload = summarize_payload(event[:payload])
        puts format("  #%03d %s  %-30s %s", event[:id], event[:created_at].to_s[11, 12], event[:type], payload)
      end
    end
    puts
    puts "relatório JSON: #{@json_path}"
    puts "sqlite completo: #{@db_path}"
    puts "tempo total: #{(monotonic - @started_at).round(2)}s"
  end

  def summarize_agent(agent)
    context = agent[:context] || {}
    data = context[:data] || {}
    {
      "name" => agent[:name],
      "role" => agent[:role],
      "status" => agent[:status],
      "generation" => agent[:generation],
      "restart_count" => agent[:restart_count],
      "step" => context[:step],
      "messages" => Array(data["messages"]).length,
      "pending" => Array(data["pending"]).map { |item| item["name"] },
      "result_chars" => agent[:result].to_s.length,
      "error" => agent[:error]
    }
  end

  def summarize_event(event)
    payload = event[:payload].each_with_object({}) do |(key, value), acc|
      acc[key] = value.is_a?(String) && value.length > 240 ? "#{value[0, 237]}..." : value
    end
    {
      "id" => event[:id],
      "created_at" => event[:created_at],
      "type" => event[:type],
      "agent_id" => event[:agent_id],
      "payload" => payload
    }
  end

  def summarize_payload(payload)
    compact = payload.dup
    %w[result reason error].each do |key|
      compact[key] = "#{compact[key][0, 85]}…" if compact[key].is_a?(String) && compact[key].length > 85
    end
    text = JSON.generate(compact)
    text.length > 190 ? "#{text[0, 187]}…" : text
  end

  def check(name, condition, detail = nil)
    @checks << { "name" => name, "ok" => !!condition, "detail" => detail }
  end

  def wait_until(timeout:, interval: 0.01, label:)
    deadline = monotonic + timeout
    loop do
      snapshot = @reader.snapshot(@run_id)
      value = yield(snapshot)
      return [snapshot, value] if value

      raise ProofError, "timeout aguardando #{label}" if monotonic >= deadline

      sleep(interval)
    end
  end

  def agent_names(snapshot)
    snapshot[:agents].each_with_object({}) { |agent, acc| acc[agent[:id]] = agent[:name] }
  end

  def supervisor_id?(snapshot, agent_id)
    snapshot[:agents].any? { |agent| agent[:id] == agent_id && agent[:name] == "supervisor" }
  end

  def terminal_run?(status)
    %w[completed failed].include?(status.to_s)
  end

  def remaining_timeout
    remaining = @timeout - (monotonic - @started_at)
    raise ProofError, "timeout total de #{@timeout}s esgotado" if remaining <= 1

    remaining
  end

  def monotonic
    Process.clock_gettime(Process::CLOCK_MONOTONIC)
  end
end

exit RealLLMFailureProof.new.run if $PROGRAM_NAME == __FILE__
