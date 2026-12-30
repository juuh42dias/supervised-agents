# frozen_string_literal: true

require_relative "record"

module SupervisedAgents
  # Model ActiveRecord para a tabela supervised_agents_agents.
  class Agent < Record
    self.table_name = "supervised_agents_agents"

    belongs_to :run, class_name: "SupervisedAgents::Run", foreign_key: :run_id, inverse_of: :agents
    belongs_to :parent, class_name: "SupervisedAgents::Agent", foreign_key: :parent_id, optional: true
    has_one :context, class_name: "SupervisedAgents::Context", foreign_key: :agent_id, inverse_of: :agent

    scope :supervisors, -> { where(role: "supervisor") }
    scope :subagents, -> { where(role: "subagent") }
    Store::AGENT_STATUSES.each { |status| scope status, -> { where(status: status) } }

    def terminal?
      Store.terminal_agent?(status)
    end

    def live?
      !terminal?
    end
  end
end
