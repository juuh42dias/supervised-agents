# frozen_string_literal: true

require_relative "record"

module SupervisedAgents
  # Model ActiveRecord para a tabela supervised_agents_contexts.
  class Context < Record
    self.table_name = "supervised_agents_contexts"
    self.primary_key = "agent_id"

    serialize :data, coder: JSON

    belongs_to :agent, class_name: "SupervisedAgents::Agent", foreign_key: :agent_id, inverse_of: :context
  end
end
