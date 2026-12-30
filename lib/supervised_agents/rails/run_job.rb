# frozen_string_literal: true

require "active_job" unless defined?(ActiveJob::Base)
require_relative "../../supervised_agents" unless defined?(SupervisedAgents::Runtime)

module SupervisedAgents
  # Job ActiveJob para executar/retomar um run dentro de um worker Rails.
  #
  #   SupervisedAgents::RunJob.perform_later("Planeje o lançamento", { "provider" => "mock" })
  #   SupervisedAgents::RunJob.perform_later("Planeje", { "provider" => "openai" },
  #     { "idempotency_key" => "lancamento-2026", "on_conflict" => "skip", "timeout" => 300 })
  #   SupervisedAgents::RunJob.perform_later(nil, {}, { "run_id" => run_id })
  #
  # O banco vem da configuração do gem/Rails (config.supervised_agents). O job
  # aguarda o run terminar (ou o timeout) e retorna um Hash com run_id/status/
  # result/error. Se o worker for interrompido, o run fica não-terminal no banco
  # e pode ser retomado com ResumeJob ou Runtime#resume.
  class RunJob < ActiveJob::Base
    queue_as :default

    def perform(goal = nil, config = {}, options = {})
      config = (config || {}).transform_keys(&:to_s)
      opts = (options || {}).transform_keys(&:to_sym)
      runtime = SupervisedAgents.runtime(config: config)
      timeout = (opts[:timeout] || config["timeout"] || runtime.default_config["timeout"] || 300).to_f

      begin
        run_id = if opts[:run_id]
                   requested_id = opts[:run_id].to_s
                   runtime.resume(requested_id)
                   requested_id
                 else
                   runtime.start_run(
                     goal.to_s,
                     config: config,
                     idempotency_key: opts[:idempotency_key],
                     on_conflict: (opts[:on_conflict] || :skip).to_sym
                   )
                 end

        run = runtime.await(run_id, timeout: timeout)
        {
          "run_id" => run[:id],
          "status" => run[:status],
          "result" => run[:result],
          "error" => run[:error]
        }
      ensure
        runtime.shutdown
      end
    end
  end
end
