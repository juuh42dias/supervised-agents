# frozen_string_literal: true

require_relative "record"

module SupervisedAgents
  # Model ActiveRecord para a tabela supervised_agents_events.
  class Event < Record
    self.table_name = "supervised_agents_events"
    # "type" aqui é o tipo do evento (run_completed, llm_requested, ...), não STI.
    self.inheritance_column = nil

    serialize :payload, coder: JSON

    belongs_to :run, class_name: "SupervisedAgents::Run", foreign_key: :run_id, inverse_of: :events

    scope :newest_first, -> { order(id: :desc) }
    scope :of_type, ->(type) { where(type: type.to_s) }
  end
end
