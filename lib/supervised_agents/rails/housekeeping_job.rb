# frozen_string_literal: true

require "active_job" unless defined?(ActiveJob::Base)
require_relative "../../supervised_agents" unless defined?(SupervisedAgents::Runtime)

module SupervisedAgents
  # Job ActiveJob de housekeeping: remove runs terminais mais antigos que a
  # retenção configurada (config.supervised_agents.keep_terminal_runs_for).
  #
  #   SupervisedAgents::HousekeepingJob.perform_later
  #   SupervisedAgents::HousekeepingJob.perform_later(7 * 24 * 60 * 60) # segundos
  class HousekeepingJob < ActiveJob::Base
    queue_as :default

    def perform(older_than = nil)
      if older_than.is_a?(Hash)
        older_than = older_than[:older_than] || older_than["older_than"]
      end
      SupervisedAgents.clean_up(older_than: older_than)
    end
  end
end
