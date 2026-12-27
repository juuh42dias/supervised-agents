# frozen_string_literal: true

require "cgi"
require "net/http"
require "uri"

module SupervisedAgents
  module Tools
    # Capacidade embutida de busca na web (best-effort) usando o HTML do
    # DuckDuckGo (endpoint html com fallback para lite). Não requer chave de
    # API. Retorna título, URL e snippet dos primeiros resultados; o conteúdo
    # de cada página deve ser verificado pelo modelo/usuário antes de decisões
    # importantes.
    #
    # Para testes ou proxy interno, aponte SUPERVISED_AGENTS_SEARCH_ENDPOINT
    # para outro endpoint que responda HTML no formato html ou lite.
    class WebSearch < Capability
      DEFAULT_ENDPOINT = "https://html.duckduckgo.com/html/"
      LITE_ENDPOINT = "https://lite.duckduckgo.com/lite/"
      USER_AGENT = "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 " \
                   "(KHTML, like Gecko) Chrome/124.0.0.0 Safari/537.36"
      DEFAULT_MAX_RESULTS = 5
      MAX_RESULTS_LIMIT = 10
      NETWORK_ERRORS = [
        SocketError, Timeout::Error, Net::OpenTimeout, Net::ReadTimeout,
        Errno::ECONNREFUSED, Errno::EHOSTUNREACH, EOFError, OpenSSL::SSL::SSLError
      ].freeze

      def initialize
        super(
          name: "web_search",
          description: "Busca na web (DuckDuckGo HTML) e retorna os primeiros resultados com título, URL e snippet. " \
                       "Use para pesquisar informações atuais; sempre verifique/abra as fontes antes de confirmar fatos.",
          parameters: {
            "type" => "object",
            "properties" => {
              "query" => { "type" => "string", "description" => "Termos de busca" },
              "max_results" => {
                "type" => "integer", "minimum" => 1, "maximum" => MAX_RESULTS_LIMIT,
                "description" => "Quantidade de resultados (1 a 10; default #{DEFAULT_MAX_RESULTS})"
              }
            },
            "required" => ["query"]
          },
          roles: %i[supervisor subagent]
        ) do |arguments, _context|
          WebSearch.search(arguments)
        end
      end

      def self.search(arguments)
        query = (arguments["query"] || arguments[:query]).to_s.strip
        return { "ok" => false, "error" => "web_search exige o campo 'query' não vazio" } if query.empty?

        max_results = normalize_max_results(arguments["max_results"] || arguments[:max_results])
        endpoints = search_endpoints
        errors = []

        endpoints.each_with_index do |endpoint, index|
          source = endpoints.length == 1 || index.zero? ? "duckduckgo_html" : "duckduckgo_lite"
          begin
            response = http_get(endpoint, query)
            unless response.is_a?(Net::HTTPSuccess)
              errors << "#{source}: HTTP #{response.code}"
              next
            end

            results = parse_results(response.body.to_s, max_results)
            if results.empty?
              errors << "#{source}: nenhum resultado encontrado/parseado (possível bloqueio, captcha ou consulta sem resultados)"
              next
            end

            return {
              "ok" => true,
              "query" => query,
              "source" => source,
              "count" => results.length,
              "results" => results
            }
          rescue *NETWORK_ERRORS, URI::InvalidURIError => e
            errors << "#{source}: #{e.class}: #{e.message}"
          end
        end

        { "ok" => false, "query" => query, "error" => "busca falhou: #{errors.join(" | ")}" }
      end

      def self.search_endpoints
        override = ENV["SUPERVISED_AGENTS_SEARCH_ENDPOINT"].to_s.strip
        return [override] unless override.empty?

        [DEFAULT_ENDPOINT, LITE_ENDPOINT]
      end

      def self.http_get(endpoint, query)
        uri = build_uri(endpoint, query)
        raise URI::InvalidURIError, "endpoint de busca inválido: #{endpoint.inspect}" unless %w[http https].include?(uri.scheme) && uri.host

        http = Net::HTTP.new(uri.host, uri.port)
        http.use_ssl = uri.scheme == "https"
        http.open_timeout = 8
        http.read_timeout = 15

        request = Net::HTTP::Get.new(uri.request_uri)
        request["User-Agent"] = USER_AGENT
        request["Accept"] = "text/html,application/xhtml+xml,application/xml;q=0.9,*/*;q=0.8"
        request["Accept-Language"] = "pt-BR,pt;q=0.9,en;q=0.8"
        http.request(request)
      end

      def self.normalize_max_results(raw)
        value = begin
          Integer(raw || DEFAULT_MAX_RESULTS)
        rescue ArgumentError, TypeError
          DEFAULT_MAX_RESULTS
        end
        [[value, 1].max, MAX_RESULTS_LIMIT].min
      end

      def self.build_uri(endpoint, query)
        uri = URI.parse(endpoint)
        params = URI.decode_www_form(uri.query.to_s).reject { |key, _value| key == "q" }
        params << ["q", query]
        uri.query = URI.encode_www_form(params)
        uri
      end

      def self.parse_results(html, max_results)
        parse_html_results(html, max_results).then do |results|
          results.empty? ? parse_lite_results(html, max_results) : results
        end
      end

      def self.parse_html_results(html, max_results)
        blocks = html.split(/<div[^>]*class="[^"]*result__body[^"]*"[^>]*>/i).drop(1)
        collect_results(blocks, max_results) do |block|
          open_tag = block[/<a\b[^>]*class="[^"]*result__a[^"]*"[^>]*>/m]
          next unless open_tag

          href = open_tag[/href="([^"]*)"/, 1]
          title_html = block[/#{Regexp.escape(open_tag)}(.*?)<\/a>/m, 1]
          snippet_open = block[/<(a|div)\b[^>]*class="[^"]*result__snippet[^"]*"[^>]*>/m]
          snippet_html = extract_element_body(block, snippet_open)
          [href, title_html, snippet_html]
        end
      end

      def self.parse_lite_results(html, max_results)
        blocks = html.split(/(?=<a\b[^>]*class=['"]result-link['"])/).drop(1)
        collect_results(blocks, max_results) do |block|
          open_tag = block[/\A<a\b[^>]*>/m]
          next unless open_tag

          href = open_tag[/href=['"]([^'"]+)['"]/, 1]
          title_html = block[/\A#{Regexp.escape(open_tag)}(.*?)<\/a>/m, 1]
          snippet_html = block[/<td[^>]*class=['"][^'"]*result-snippet[^'"]*['"][^>]*>(.*?)<\/td>/m, 1]
          [href, title_html, snippet_html]
        end
      end

      def self.collect_results(blocks, max_results)
        results = []
        blocks.each do |block|
          break if results.length >= max_results

          href, title_html, snippet_html = yield(block)
          next if href.to_s.empty? || title_html.to_s.strip.empty?

          results << {
            "rank" => results.length + 1,
            "title" => clean_html(title_html),
            "url" => decode_url(href),
            "snippet" => clean_html(snippet_html)
          }
        end
        results
      end

      def self.extract_element_body(block, open_tag)
        return "" unless open_tag

        index = block.index(open_tag)
        return "" unless index

        tag = open_tag[/\A<(\w+)/, 1]
        rest = block[(index + open_tag.length)..] || ""
        rest.split("</#{tag}>", 2).first.to_s
      end

      def self.clean_html(fragment)
        text = fragment.to_s.dup.force_encoding(Encoding::UTF_8)
        text = text.scrub(" ") unless text.valid_encoding?
        CGI.unescapeHTML(text.gsub(/<[^>]+>/, " "))
           .gsub(/\s+/, " ")
           .gsub(/\s+([,.;:!?])/, '\1')
           .strip
      end

      def self.decode_url(href)
        value = CGI.unescapeHTML(href.to_s.strip)
        value = "https:#{value}" if value.start_with?("//")
        uri = URI.parse(value)
        if uri.host&.end_with?("duckduckgo.com") && uri.path.to_s.start_with?("/l/")
          target = URI.decode_www_form(uri.query.to_s).to_h["uddg"]
          return target if target && !target.empty?
        end
        value
      rescue URI::InvalidURIError, ArgumentError
        value
      end

      private_class_method :normalize_max_results, :build_uri, :parse_results, :parse_html_results,
                           :parse_lite_results, :collect_results, :extract_element_body,
                           :clean_html, :decode_url, :search_endpoints, :http_get
    end
  end
end

SupervisedAgents::Tools.register(SupervisedAgents::Tools::WebSearch.new) unless SupervisedAgents::Tools.capability("web_search")
