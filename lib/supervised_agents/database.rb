# frozen_string_literal: true

require "pathname"
require "uri"

module SupervisedAgents
  # Descreve a origem do banco de dados usada pelo Store/Runtime.
  #
  # Aceita:
  # - caminho de arquivo SQLite ("state.db", "./state.db", Pathname)
  # - URL SQLite ("sqlite:///tmp/state.db", "sqlite3:storage/state.sqlite3")
  # - URL PostgreSQL ("postgres://user:pass@host:5432/db", "postgresql:///db")
  # - Hash no estilo ActiveRecord ("adapter" => "postgresql", "database" => ...)
  # - símbolo com o nome de um banco do ActiveRecord (ex.: :primary, :agents)
  # - objeto de configuração do ActiveRecord (#configuration_hash)
  class Database
    class Error < StandardError; end

    SQLITE = :sqlite
    POSTGRESQL = :postgresql

    POSTGRES_SCHEMES = %w[postgres postgresql].freeze
    SQLITE_SCHEMES = %w[sqlite sqlite3].freeze
    POSTGRES_ADAPTERS = %w[postgresql postgres pg].freeze
    SQLITE_ADAPTERS = %w[sqlite sqlite3].freeze

    # Parâmetros de conexão aceitos pelo libpq (via PG.connect).
    PG_CONNINFO_KEYS = %i[
      host hostaddr port dbname user password passfile channel_binding connect_timeout
      client_encoding options application_name fallback_application_name keepalives
      keepalives_idle keepalives_interval keepalives_count tcp_user_timeout sslmode
      requiressl sslcompression sslcert sslkey sslpassword sslrootcert sslcrl requirepeer
      ssl_min_protocol_version ssl_max_protocol_version krbsrvname gsslib gssencmode
      target_session_attrs
    ].freeze

    PG_KEY_ALIASES = {
      database: :dbname,
      username: :user,
      encoding: :client_encoding
    }.freeze

    attr_reader :adapter, :path, :params

    class << self
      # Resolve qualquer representação aceita em uma instância de Database.
      def resolve(value = nil, root: nil)
        if value.nil?
          value = SupervisedAgents.default_database
          raise Error, "informe o banco de dados: caminho SQLite ou URL PostgreSQL" if value.nil?
        end
        return value if value.is_a?(self)

        value = value.configuration_hash if !value.is_a?(Hash) && value.respond_to?(:configuration_hash)

        case value
        when Symbol
          from_active_record(value, root: root)
        when Hash
          from_hash(value, root: root)
        when String
          from_string(value, root: root)
        else
          return from_string(value.to_path, root: root) if value.respond_to?(:to_path)

          raise Error, "banco de dados inválido: #{value.inspect}"
        end
      end

      def from_string(value, root: nil)
        str = value.to_s.strip
        raise Error, "banco de dados vazio" if str.empty?

        if str.match?(%r{\A(?:postgres|postgresql)://}i)
          from_postgres_url(str)
        elsif str.match?(%r{\Asqlite3?:}i)
          path = str.sub(%r{\Asqlite3?:(?://)?}i, "")
          raise Error, "URL SQLite sem caminho: #{value.inspect}" if path.empty?

          from_sqlite_path(path, root: root)
        elsif str.include?("://")
          raise Error, "esquema de banco não suportado: #{value.inspect} (use sqlite ou postgresql)"
        else
          from_sqlite_path(str, root: root)
        end
      rescue URI::InvalidURIError => e
        raise Error, "URL de banco inválida (#{value.inspect}): #{e.message}"
      end

      def from_sqlite_path(path, root: nil)
        str = path.to_s
        raise Error, "Store exige um caminho/URL de banco (não use :memory:)" if str.empty? || str == ":memory:"

        base = root ? File.expand_path(root.to_s) : Dir.pwd
        new(adapter: SQLITE, path: File.expand_path(str, base))
      end

      def from_postgres_url(url)
        uri = URI.parse(url.to_s)
        unless POSTGRES_SCHEMES.include?(uri.scheme&.downcase)
          raise Error, "URL PostgreSQL inválida: #{url.inspect}"
        end

        params = {}
        params[:host] = uri.host if uri.host && !uri.host.empty?
        params[:port] = uri.port if uri.port
        params[:user] = decode_uri_component(uri.user) if uri.user && !uri.user.empty?
        params[:password] = decode_uri_component(uri.password) if uri.password
        dbname = uri.path.to_s.sub(%r{\A/}, "")
        params[:dbname] = decode_uri_component(dbname) unless dbname.empty?

        if uri.query && !uri.query.empty?
          uri.query.split("&").each do |pair|
            key, val = pair.split("=", 2)
            sym = normalize_pg_key(decode_uri_component(key))
            params[sym] = decode_uri_component(val.to_s) if sym && PG_CONNINFO_KEYS.include?(sym)
          end
        end

        new(adapter: POSTGRESQL, params: normalize_pg_params(params))
      end

      def from_hash(hash, root: nil)
        h = stringify_keys(hash)
        url = h["url"] || h["URL"]
        adapter_name = h["adapter"]&.to_s&.downcase
        adapter_name ||= infer_adapter_from_url(url) if url && !url.to_s.empty?
        adapter_name ||= infer_adapter_from_hash(h)

        raise Error, "adapter do banco não informado (use sqlite3 ou postgresql)" if adapter_name.nil?

        if SQLITE_ADAPTERS.include?(adapter_name)
          from_sqlite_hash(h, url, root: root)
        elsif POSTGRES_ADAPTERS.include?(adapter_name)
          from_postgres_hash(h, url)
        else
          raise Error, "adapter de banco não suportado: #{adapter_name} (use sqlite3 ou postgresql)"
        end
      end

      # Resolve um banco nomeado do ActiveRecord (config/database.yml).
      def from_active_record(name, root: nil, env: nil)
        unless defined?(ActiveRecord::Base)
          raise Error, "ActiveRecord não está carregado; não é possível resolver o banco #{name.inspect}"
        end

        configs = ActiveRecord::Base.configurations
        env_name = (env || current_env).to_s
        db_config = configs&.configs_for(env_name: env_name, name: name.to_s, include_hidden: true)
        if db_config.nil? && name.to_s == "primary" && configs.respond_to?(:configurations)
          # Configurações antigas (um único banco por ambiente).
          db_config = configs.configs_for(env_name: env_name, include_hidden: true)
        end
        unless db_config
          raise Error, "banco #{name.inspect} não configurado em config/database.yml (env=#{env_name})"
        end

        from_hash(db_config.configuration_hash, root: root || rails_root)
      end

      # Extrai o nome do banco de escrita de um connects_to no estilo Rails/ajdc:
      #   { database: { writing: :agents } } ou { database: :agents }
      def database_name_from_connects_to(connects_to)
        h = stringify_keys(connects_to)
        database = h["database"] || h["shards"]
        database = database.values.first if database.is_a?(Hash) && database["writing"].nil?
        database = database["writing"] if database.is_a?(Hash)
        value = database.is_a?(Hash) ? database.values.first : database
        return value.to_sym if value.is_a?(Symbol) || value.is_a?(String)

        raise Error, "connects_to inválido: #{connects_to.inspect} (use { database: { writing: :agents } })"
      end

      def sqlite_adapter?(name)
        SQLITE_ADAPTERS.include?(name.to_s.downcase)
      end

      def postgres_adapter?(name)
        POSTGRES_ADAPTERS.include?(name.to_s.downcase)
      end

      private

      def from_sqlite_hash(h, url, root:)
        database = h["database"]
        if (database.nil? || database.to_s.empty?) && url && !url.to_s.empty?
          parsed = from_string(url.to_s, root: root)
          return parsed if parsed.sqlite?

          raise Error, "url não é SQLite: #{url.inspect}"
        end
        from_sqlite_path(database.to_s, root: root)
      end

      def from_postgres_hash(h, url)
        base = if url && !url.to_s.empty?
                 from_postgres_url(url.to_s)
               else
                 new(adapter: POSTGRESQL, params: {})
               end
        overrides = {}
        h.each do |key, value|
          next if value.nil? || (value.respond_to?(:empty?) && value.empty?)

          sym = normalize_pg_key(key)
          overrides[sym] = value if sym && PG_CONNINFO_KEYS.include?(sym)
        end
        # Em hashes do ActiveRecord, "database" é o nome do banco.
        overrides[:dbname] = overrides.delete(:dbname) if overrides.key?(:dbname)
        new(adapter: POSTGRESQL, params: normalize_pg_params(base.params.merge(overrides)))
      end

      def normalize_pg_key(key)
        sym = key.to_s.strip.downcase.to_sym
        PG_KEY_ALIASES.fetch(sym, sym)
      end

      def normalize_pg_params(params)
        out = {}
        params.each do |key, value|
          next if value.nil?
          next if value.is_a?(String) && value.empty?

          sym = normalize_pg_key(key)
          out[sym] = sym == :port ? value.to_i : value
        end
        out
      end

      def infer_adapter_from_url(url)
        scheme = URI.parse(url.to_s).scheme&.downcase
        return "postgresql" if POSTGRES_SCHEMES.include?(scheme)
        return "sqlite3" if SQLITE_SCHEMES.include?(scheme)

        nil
      rescue URI::InvalidURIError
        nil
      end

      def infer_adapter_from_hash(h)
        return "postgresql" if h["host"] || h["port"] || h["username"] || h["user"]
        return "sqlite3" if h["database"]

        nil
      end

      def stringify_keys(hash)
        hash.each_with_object({}) { |(key, value), acc| acc[key.to_s] = value }
      end

      def decode_uri_component(value)
        if URI.respond_to?(:decode_uri_component)
          URI.decode_uri_component(value.to_s)
        else
          value.to_s.gsub(/%([0-9a-fA-F]{2})/) { Regexp.last_match(1).hex.chr }
        end
      rescue ArgumentError
        value.to_s
      end

      def current_env
        if defined?(Rails) && Rails.respond_to?(:env)
          Rails.env
        else
          ENV["RAILS_ENV"] || ENV["RACK_ENV"] || "development"
        end
      end

      def rails_root
        defined?(Rails) && Rails.respond_to?(:root) ? Rails.root : nil
      end
    end

    def initialize(adapter:, path: nil, params: {})
      @adapter = adapter
      @path = path
      @params = params.freeze
    end

    def sqlite?
      @adapter == SQLITE
    end

    def postgresql?
      @adapter == POSTGRESQL
    end

    # Hash de parâmetros aceito por PG.connect.
    def pg_params
      @params.dup
    end

    # Configuração equivalente para ActiveRecord::Base.establish_connection.
    def to_active_record_config
      if sqlite?
        { adapter: "sqlite3", database: @path }
      else
        config = { adapter: "postgresql" }
        @params.each do |key, value|
          case key
          when :dbname then config[:database] = value
          when :user then config[:username] = value
          when :host, :port, :password, :sslmode, :connect_timeout, :application_name, :options
            config[key] = value
          end
        end
        config
      end
    end

    # Identificador seguro para logs (sem senha).
    def to_s
      if sqlite?
        @path.to_s
      else
        host = @params[:host] || "localhost"
        port = @params[:port] || 5432
        dbname = @params[:dbname] || "(sem nome)"
        "postgresql://#{host}:#{port}/#{dbname}"
      end
    end

    def label
      sqlite? ? "SQLite" : "PostgreSQL"
    end

    def ==(other)
      other.is_a?(Database) && other.adapter == adapter && other.path == path && other.params == params
    end
    alias eql? ==

    def hash
      [adapter, path, params].hash
    end
  end
end
