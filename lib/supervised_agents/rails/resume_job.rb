# frozen_string_literal: true

require "active_job" unless defined?(ActiveJob::Base)
require_relative "../../supervised_agents" unless defined?(SupervisedAgents::Runtime)

module SupervisedAgents
  # Job ActiveJob para retomar runs pendentes (running/interrupted/halted).
  #
  #   SupervisedAgents::ResumeJob.perform_later              # todos os runs pendentes
  #   SupervisedAgents::ResumeJob.perform_later(run_id)       # um run específico
  #   SupervisedAgents::ResumeJob.perform_later(nil, { "timeout" => 600 })
  #
  # Pode ser agendado periodicamente (ex.: recurring job do Solid Queue) para
  # recuperar runs órfãos após queda de worker/processo.
  class ResumeJob < ActiveJob::Base
    queue_as :default

    def perform(run_id = nil, options = {})
      opts = (options || {}).transform_keys(&:to_sym)
      timeout = (opts[:timeout] || 300).to_f
      runtime = SupervisedAgents.runtime

      begin
        ids = runtime.resume(run_id&.to_s)
        results = {}
        ids.each do |id|
          run = runtime.await(id, timeout: timeout)
          results[id] = {
            "status" => run[:status],
            "result" => run[:result],
            "error" => run[:error]
          }
        end
        { "resumed" => ids, "runs" => results }
      ensure
        runtime.shutdown
      end
    end
  end
end
