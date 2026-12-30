# frozen_string_literal: true

$LOAD_PATH.unshift File.expand_path("../lib", __dir__)

require "minitest/autorun"
require "tmpdir"
require "fileutils"
require "json"
require "timeout"
require "supervised_agents"

# Helpers compartilhados pelos testes de unidade e de integração.
module TestHelpers
  FAST_CONFIG = {
    "provider" => "mock",
    "scenario" => "fast",
    "latency_ms" => 0,
    "max_restarts" => 3,
    "max_steps" => 12,
    "base_backoff_ms" => 10,
    "max_backoff_ms" => 40
  }.freeze

  # Quando SUPERVISED_AGENTS_TEST_DATABASE_URL está definido, a suíte inteira
  # roda contra PostgreSQL (resetando as tabelas antes de cada teste).
  def postgres_test_url
    url = ENV["SUPERVISED_AGENTS_TEST_DATABASE_URL"].to_s.strip
    url.empty? ? nil : url
  end

  def postgres_test_mode?
    !postgres_test_url.nil?
  end

  def setup
    @runtimes = []
    if postgres_test_mode?
      @db_path = postgres_test_url
      SupervisedAgents::Store.open(@db_path).reset!
    else
      @tmp_root = Dir.mktmpdir("supervised-agents-test-")
      @db_path = File.join(@tmp_root, "state.db")
    end
  end

  def teardown
    (@runtimes || []).reverse_each do |runtime|
      runtime.shutdown
    rescue StandardError
      nil
    end
    SupervisedAgents::Store.open(@db_path).reset! if postgres_test_mode? && @db_path
    FileUtils.remove_entry(@tmp_root) if @tmp_root && Dir.exist?(@tmp_root)
  end

  def new_runtime(overrides = {})
    config = FAST_CONFIG.merge(overrides.transform_keys(&:to_s))
    runtime = SupervisedAgents::Runtime.new(db_path: @db_path, config: config)
    @runtimes << runtime
    runtime
  end

  def store_snapshot(run_id, db_path: @db_path)
    SupervisedAgents::Store.open(db_path, migrate: false) { |store| store.snapshot(run_id) }
  end

  def store_run(run_id, db_path: @db_path)
    SupervisedAgents::Store.open(db_path, migrate: false) { |store| store.get_run(run_id) }
  end

  def store_agent(run_id, name, db_path: @db_path)
    SupervisedAgents::Store.open(db_path, migrate: false) do |store|
      store.get_agent_by_name(run_id, name)
    end
  end

  def store_events(run_id, db_path: @db_path)
    SupervisedAgents::Store.open(db_path, migrate: false) { |store| store.events(run_id) }
  end

  def store_context(agent_id, db_path: @db_path)
    SupervisedAgents::Store.open(db_path, migrate: false) { |store| store.get_context(agent_id) }
  end

  def events_of(snapshot, type, agent_name: nil)
    names = snapshot[:agents].each_with_object({}) { |agent, acc| acc[agent[:id]] = agent[:name] }
    snapshot[:events].select do |event|
      event[:type] == type.to_s && (agent_name.nil? || names[event[:agent_id]] == agent_name)
    end
  end

  def monotonic
    Process.clock_gettime(Process::CLOCK_MONOTONIC)
  end

  def wait_until(timeout: 6.0, interval: 0.01, message: nil)
    deadline = monotonic + timeout
    last_error = nil
    loop do
      begin
        result = yield
        return result if result
      rescue StandardError => e
        last_error = e
      end

      if monotonic >= deadline
        detail = +"wait_until timeout (#{timeout}s)"
        detail << ": #{message}" if message
        detail << " (último erro: #{last_error.class}: #{last_error.message})" if last_error
        raise Minitest::Assertion, detail
      end
      sleep(interval)
    end
  end

  # Espera um evento existir em qualquer run do banco (ou em um run específico).
  def wait_for_event(type:, run_id: nil, agent_name: nil, payload: {}, db_path: @db_path, timeout: 8.0)
    wait_until(timeout: timeout, interval: 0.015, message: "evento #{type} #{payload.inspect} de #{agent_name || "qualquer agente"}") do
      SupervisedAgents::Store.open(db_path, migrate: false) do |store|
        runs = run_id ? [store.get_run(run_id)].compact : store.list_runs
        runs.any? do |run|
          names = store.list_agents(run[:id]).each_with_object({}) { |agent, acc| acc[agent[:id]] = agent[:name] }
          store.events(run[:id]).any? do |event|
            event[:type] == type.to_s &&
              (agent_name.nil? || names[event[:agent_id]] == agent_name) &&
              payload.all? { |key, value| event[:payload][key.to_s] == value }
          end
        end
      end
    end
  end

  def wait_for_run_id(db_path: @db_path, timeout: 8.0)
    wait_until(timeout: timeout, message: "run criado no banco") do
      SupervisedAgents::Store.open(db_path, migrate: false) { |store| store.list_runs.first&.fetch(:id) }
    end
  end
end

# Binário e utilitários para testes de integração via processo SO.
module CLITestHelpers
  ROOT = File.expand_path("..", __dir__)
  BIN = File.join(ROOT, "bin", "supervised-agents")
  LIB = File.join(ROOT, "lib")

  SpawnedProcess = Struct.new(:pid, :out_io, :err_io, keyword_init: true)
  ProcessResult = Struct.new(:status, :stdout, :stderr, keyword_init: true)

  def spawn_cli(*args, env: {})
    out_r, out_w = IO.pipe
    err_r, err_w = IO.pipe
    child_env = { "SUPERVISED_AGENTS_DEBUG" => nil }.merge(env)
    pid = Process.spawn(
      child_env,
      RbConfig.ruby, "-I#{LIB}", BIN, *args.map(&:to_s),
      out: out_w, err: err_w
    )
    out_w.close
    err_w.close
    SpawnedProcess.new(pid: pid, out_io: out_r, err_io: err_r)
  end

  def collect_cli(process, timeout: 20.0)
    out_thread = Thread.new { process.out_io.read }
    err_thread = Thread.new { process.err_io.read }
    status = nil
    timed_out = false
    begin
      Timeout.timeout(timeout) { _pid, status = Process.wait2(process.pid) }
    rescue Timeout::Error
      timed_out = true
      begin
        Process.kill("KILL", process.pid)
      rescue Errno::ESRCH
        nil
      end
      Process.wait2(process.pid) rescue nil
    end

    stdout = out_thread.value rescue ""
    stderr = err_thread.value rescue ""
    [process.out_io, process.err_io].each { |io| io.close unless io.closed? }
    if timed_out
      raise Minitest::Assertion, "processo CLI não terminou em #{timeout}s (stdout=#{stdout[0, 500]})"
    end

    ProcessResult.new(status: status, stdout: stdout, stderr: stderr)
  end

  def drain_cli(process, timeout: 8.0)
    out_thread = Thread.new { process.out_io.read }
    err_thread = Thread.new { process.err_io.read }
    begin
      stdout = Timeout.timeout(timeout) { out_thread.value }
      stderr = Timeout.timeout(timeout) { err_thread.value }
    ensure
      process.out_io.close unless process.out_io.closed?
      process.err_io.close unless process.err_io.closed?
    end
    [stdout, stderr]
  end

  def cleanup_cli(process)
    return unless process

    waited = begin
      Process.wait2(process.pid, Process::WNOHANG)
    rescue Errno::ECHILD
      :already_reaped
    end

    if waited.nil?
      begin
        Process.kill("KILL", process.pid)
      rescue Errno::ESRCH
        nil
      end
      begin
        Process.wait2(process.pid)
      rescue Errno::ECHILD
        nil
      end
    end

    [process.out_io, process.err_io].each do |io|
      io.close unless io.closed?
    rescue IOError
      nil
    end
  end

  # Espera o processo terminar (sem timeout), para cenários em que enviamos
  # sinal e queremos confirmar o exit code/status. Depois use #drain_cli.
  def wait_for_exit(process, timeout: 8.0)
    deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + timeout
    loop do
      waited = Process.wait2(process.pid, Process::WNOHANG)
      return waited[1] if waited

      if Process.clock_gettime(Process::CLOCK_MONOTONIC) >= deadline
        begin
          Process.kill("KILL", process.pid)
        rescue Errno::ESRCH
          nil
        end
        Process.wait2(process.pid) rescue nil
        raise Minitest::Assertion, "processo #{process.pid} não terminou em #{timeout}s"
      end
      sleep 0.01
    end
  end
end
