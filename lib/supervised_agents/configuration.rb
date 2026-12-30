# frozen_string_literal: true

module SupervisedAgents
  # Configuração global do gem.
  #
  # Em Rails, os mesmos nomes podem ser definidos em
  # `Rails.application.config.supervised_agents` (inclusive em initializers):
  #
  #   config.supervised_agents.connects_to = { database: { writing: :agents } }
  #   config.supervised_agents.auto_migrate = false
  #   config.supervised_agents.default_config = { "provider" => "openai" }
  class Configuration
    DEFAULT_KEEP_TERMINAL_RUNS_FOR = 14 * 24 * 60 * 60 # 14 dias (segundos)

    # Banco padrão do runtime: caminho SQLite, URL PostgreSQL, hash ou símbolo
    # de um banco nomeado no ActiveRecord (:primary, :agents, ...).
    attr_accessor :database

    # Hash no formato `connects_to` do ActiveRecord (estilo ajdc):
    #   { database: { writing: :agents } }
    attr_accessor :connects_to

    # Quando true, o Store cria as tabelas automaticamente ao abrir.
    # Default: true no uso standalone. Em Rails, o gerador grava false no
    # initializer para que as migrations sejam a fonte da verdade.
    attr_accessor :auto_migrate

    # Configuração mesclada em todo Runtime criado via SupervisedAgents.runtime
    # (e nos jobs do ActiveJob).
    attr_accessor :default_config

    # Retenção de runs terminais para SupervisedAgents.clean_up.
    # Aceita segundos (Integer) ou qualquer objeto que responda #to_i.
    attr_accessor :keep_terminal_runs_for

    def initialize
      @database = nil
      @connects_to = nil
      @auto_migrate = true
      @default_config = {}
      @keep_terminal_runs_for = DEFAULT_KEEP_TERMINAL_RUNS_FOR
    end

    def keep_terminal_runs_for_seconds
      value = keep_terminal_runs_for
      return nil if value.nil?

      value.respond_to?(:to_i) ? value.to_i : Integer(value)
    end
  end

  class << self
    def config
      @config ||= Configuration.new
    end

    def configure
      yield config if block_given?
      config
    end

    def reset_config!
      @config = Configuration.new
    end

    # Resolve o banco configurado (ou o padrão do Rails / variáveis de ambiente).
    def default_database
      cfg = config
      root = rails_root

      return Database.resolve(cfg.database, root: root) if cfg.database
      if cfg.connects_to
        name = Database.database_name_from_connects_to(cfg.connects_to)
        return Database.from_active_record(name, root: root)
      end
      return Database.from_active_record(:primary, root: root) if rails_application?

      env_db = ENV["SUPERVISED_AGENTS_DATABASE_URL"] || ENV["SUPERVISED_AGENTS_DB"]
      env_db && Database.resolve(env_db, root: root)
    end

    # Instancia um Runtime com o banco e a configuração padrão do gem.
    def runtime(database: nil, config: {})
      merged = (self.config.default_config || {}).transform_keys(&:to_s)
                                                      .merge((config || {}).transform_keys(&:to_s))
      Runtime.new(database: database, config: merged)
    end

    # Remove runs terminais (completed/failed/cancelled) mais antigos que o
    # limite de retenção. Retorna a quantidade de runs removidos.
    def clean_up(database: nil, older_than: nil)
      retention = older_than.nil? ? config.keep_terminal_runs_for_seconds : older_than
      return 0 if retention.nil?

      unless retention.is_a?(Time)
        retention = retention.respond_to?(:to_i) ? retention.to_i : Integer(retention)
      end
      Store.open(database || default_database) do |store|
        store.cleanup_terminal_runs!(older_than: retention)
      end
    end

    def rails_application?
      defined?(Rails) && Rails.respond_to?(:application) && !Rails.application.nil?
    end

    def rails_root
      defined?(Rails) && Rails.respond_to?(:root) ? Rails.root : nil
    end
  end
end
