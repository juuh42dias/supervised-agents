# frozen_string_literal: true

require "rails/generators"
require "rails/generators/active_record"

module SupervisedAgents
  # Gera a migration das tabelas do supervised-agents e o initializer:
  #
  #   bin/rails generate supervised_agents:install
  #   bin/rails generate supervised_agents:install --database=agents
  #
  # Com --database, a migration vai para o migrations_paths desse banco (em
  # config/database.yml) e o initializer aponta o gem para ele via connects_to.
  class InstallGenerator < Rails::Generators::Base
    include ActiveRecord::Generators::Migration

    source_root File.expand_path("templates", __dir__)

    class_option :database, type: :string, aliases: %i[--db],
                            desc: "Banco onde as tabelas serão criadas (default: banco primário do ambiente atual)"

    def create_migration_file
      migration_template "create_supervised_agents_tables.rb.tt",
                         File.join(db_migrate_path, "create_supervised_agents_tables.rb")
    end

    def create_initializer
      template "initializer.rb.tt", "config/initializers/supervised_agents.rb"
    end

    def show_database_instructions
      return unless options[:database]
      return if database_configured?

      say <<~TEXT

        Adicione o banco "#{options[:database]}" em config/database.yml e rode bin/rails db:prepare:

          #{options[:database]}:
            <<: *default
            database: storage/#{options[:database]}.sqlite3   # ou as configurações do seu PostgreSQL
            migrations_paths: db/#{options[:database]}_migrate

      TEXT
    end

    private

    def db_migrate_path
      return super if options[:database].nil? || database_configured?

      "db/#{options[:database]}_migrate"
    end

    def database_configured?
      ActiveRecord::Base.configurations.configs_for(env_name: Rails.env, name: options[:database]).present?
    rescue StandardError
      false
    end
  end
end
