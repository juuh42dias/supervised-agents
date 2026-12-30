# frozen_string_literal: true

require "active_support/ordered_options"

module SupervisedAgents
  # Integração com Rails: expõe config.supervised_agents e aplica os valores em
  # SupervisedAgents.config depois que os initializers da aplicação rodarem.
  #
  #   # config/initializers/supervised_agents.rb
  #   Rails.application.config.supervised_agents.connects_to = { database: { writing: :agents } }
  #   Rails.application.config.supervised_agents.auto_migrate = false
  #   Rails.application.config.supervised_agents.default_config = { "provider" => "openai" }
  class Railtie < ::Rails::Railtie
    config.supervised_agents = ActiveSupport::OrderedOptions.new

    initializer "supervised_agents.config", after: :load_config_initializers do |app|
      app.config.supervised_agents.each do |name, value|
        SupervisedAgents.config.public_send(:"#{name}=", value)
      end

      # Se os models já foram carregados antes dos initializers (raro),
      # reaplica a configuração de conexão com os valores finais.
      if SupervisedAgents.autoload?(:Record).nil? && defined?(SupervisedAgents::Record)
        SupervisedAgents::Record.configure_connection!
      end
    end
  end
end
