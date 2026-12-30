# frozen_string_literal: true

require_relative "record"

module SupervisedAgents
  # Model ActiveRecord para a tabela supervised_agents_runs.
  class Run < Record
    self.table_name = "supervised_agents_runs"

    serialize :config, coder: JSON

    has_many :agents, class_name: "SupervisedAgents::Agent", foreign_key: :run_id, inverse_of: :run
    has_many :events, class_name: "SupervisedAgents::Event", foreign_key: :run_id, inverse_of: :run

    scope :newest_first, -> { order(created_at: :desc, id: :desc) }
    scope :live, -> { where(status: Store::LIVE_RUN_STATUSES) }
    scope :terminal, -> { where(status: Store::TERMINAL_RUN_STATUSES) }
    Store::RUN_STATUSES.each { |status| scope status, -> { where(status: status) } }
    scope :for_key, ->(key) { where(idempotency_key: key.to_s) }
    # Runs "running" sem atualização há mais de duration (útil para detectar
    # workers mortos; use com cautela, pois uma chamada de LLM longa também
    # não atualiza updated_at).
    scope :stuck_for, ->(duration) {
      cutoff = Store.format_time(Time.now.utc - duration.to_f)
      where(status: "running").where("updated_at < ?", cutoff)
    }

    def live?
      Store.live_run?(status)
    end

    def terminal?
      Store.terminal_run?(status)
    end

    def running?
      status == "running"
    end

    def supervisor_agent
      agents.find_by(role: "supervisor")
    end

    def subagents
      agents.where(role: "subagent")
    end

    # Cancela o run (terminal). Retorna o model recarregado.
    def cancel!(reason: nil)
      Store.open(SupervisedAgents.default_database, migrate: false) do |store|
        store.cancel_run!(id, reason: reason)
      end
      reload
    end

    # Pausa o run (halted, retomável). Retorna o model recarregado.
    def halt!(reason: nil)
      Store.open(SupervisedAgents.default_database, migrate: false) do |store|
        store.halt_run!(id, reason: reason)
      end
      reload
    end

    # Enfileira SupervisedAgents::ResumeJob para retomar este run em background.
    def resume!
      SupervisedAgents::ResumeJob.perform_later(id)
      self
    end
  end
end
