# frozen_string_literal: true

module SupervisedAgents
  # Definições de ferramentas expostas ao LLM e validações compartilhadas.
  module Tools
    NAME_PATTERN = /\A[a-z0-9][a-z0-9_-]{0,31}\z/.freeze

    # Transliteração simples e Ractor-safe (evita UnicodeNormalize, que usa
    # constantes não-shareable e falharia em Ractors não-main).
    ACCENT_FROM = "áàâãäåéèêëíìîïóòôõöúùûüçñýÿ".freeze
    ACCENT_TO = %w[aaaaaa eeee iiii ooooo uuuu c n yy].join.freeze

    # Constantes precisam ser deep-shareable para poderem ser lidas de
    # Ractors não-main (ver docs/RACTOR_EXPERIMENT.md).
    SUPERVISOR_TOOLS = Ractor.make_shareable([
      {
        "name" => "delegate",
        "description" => "Cria (ou retoma) um subagente durável para executar uma tarefa. " \
                         "Use nomes curtos em minúsculas (a-z, 0-9, _, -).",
        "parameters" => {
          "type" => "object",
          "properties" => {
            "name" => { "type" => "string", "description" => "Identificador do subagente, ex.: pesquisador" },
            "task" => { "type" => "string", "description" => "Tarefa completa e autocontida para o subagente" }
          },
          "required" => %w[name task]
        }
      },
      {
        "name" => "finish",
        "description" => "Encerra a execução e devolve a resposta final ao usuário.",
        "parameters" => {
          "type" => "object",
          "properties" => {
            "answer" => { "type" => "string", "description" => "Resposta final consolidada" }
          },
          "required" => %w[answer]
        }
      }
    ].freeze)

    SUBAGENT_TOOLS = Ractor.make_shareable([
      {
        "name" => "note",
        "description" => "Registra uma nota no contexto durável. Use para preservar descobertas antes de concluir.",
        "parameters" => {
          "type" => "object",
          "properties" => {
            "note" => { "type" => "string", "description" => "Conteúdo da nota" }
          },
          "required" => %w[note]
        }
      },
      {
        "name" => "finish",
        "description" => "Conclui a tarefa do subagente e devolve o resultado ao supervisor.",
        "parameters" => {
          "type" => "object",
          "properties" => {
            "result" => { "type" => "string", "description" => "Resultado final da tarefa" }
          },
          "required" => %w[result]
        }
      }
    ].freeze)

    module_function

    def schemas_for(role)
      role.to_s == "supervisor" ? SUPERVISOR_TOOLS : SUBAGENT_TOOLS
    end

    def openai_tools(role)
      schemas_for(role).map do |tool|
        {
          "type" => "function",
          "function" => {
            "name" => tool["name"],
            "description" => tool["description"],
            "parameters" => tool["parameters"]
          }
        }
      end
    end

    # Normaliza nomes de subagentes para algo estável no SQLite e na Registry.
    # Retorna nil quando não sobra um nome válido.
    def normalize_name(raw)
      ascii = raw.to_s.strip.downcase.tr(ACCENT_FROM, ACCENT_TO)
      candidate = ascii.gsub(/[^a-z0-9_-]+/, "_").gsub(/\A[_-]+|[_-]+\z/, "")
      candidate = candidate[0, 32].to_s.gsub(/[_-]+\z/, "")
      NAME_PATTERN.match?(candidate) ? candidate : nil
    end
  end
end
