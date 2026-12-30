# frozen_string_literal: true

require "active_record"

module SupervisedAgents
  # Base dos models ActiveRecord que leem as tabelas do supervised-agents.
  #
  # Por padrão herda a conexão primária do Rails. Para usar um banco separado:
  #
  #   Rails.application.config.supervised_agents.connects_to =
  #     { database: { writing: :agents } }
  #
  # (a mesma configuração aponta o Store/Runtime para esse banco).
  class Record < ActiveRecord::Base
    self.abstract_class = true
    self.strict_loading_by_default = false if respond_to?(:strict_loading_by_default=)

    class << self
      def configure_connection!
        cfg = SupervisedAgents.config
        if cfg.connects_to
          connects_to(**cfg.connects_to)
        elsif cfg.database
          value = cfg.database
          if active_record_database_name?(value)
            establish_connection(value.to_sym)
          else
            descriptor = Database.resolve(value, root: SupervisedAgents.rails_root)
            establish_connection(descriptor.to_active_record_config)
          end
        end
      end

      private

      # Símbolo ou nome de um banco declarado em config/database.yml (ex.: :primary, :agents).
      def active_record_database_name?(value)
        return true if value.is_a?(Symbol)
        return false unless value.is_a?(String)
        return false if value.match?(%r{\A(?:postgres(?:ql)?|sqlite3?):}i)
        return false if value.include?("/") || value.include?("\\") || value.end_with?(".db", ".sqlite3", ".sqlite")

        defined?(ActiveRecord::Base) &&
          !ActiveRecord::Base.configurations&.configs_for(env_name: current_env, name: value).nil?
      end

      def current_env
        defined?(Rails) && Rails.respond_to?(:env) ? Rails.env : ENV["RAILS_ENV"] || "development"
      end
    end

    configure_connection!
  end
end
