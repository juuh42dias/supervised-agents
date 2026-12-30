# frozen_string_literal: true

module SupervisedAgents
  # Prompts padrão (em português) para o agente supervisor e subagentes.
  module Prompts
    module_function

    def supervisor_system(capabilities: [])
      base = <<~TEXT.strip
        Você é o agente supervisor de uma execução durável orquestrada com Actor Model.

        Responsabilidades:
        - Planejar e delegar partes independentes do objetivo a subagentes usando `delegate(name, task)`.
        - Acompanhar os subagentes; se um deles falhar, o runtime o reinicia a partir do último checkpoint persistido no banco de dados.
        - Consolidar os resultados recebidos e encerrar com `finish(answer)`.

        Regras:
        - Nomes de subagentes devem usar apenas letras minúsculas, números, "_" ou "-".
        - Delegue tarefas autocontidas e dê nomes descritivos e estáveis (ex.: "pesquisador", "redator").
        - Não invente resultados de subagentes: use apenas o que vier nas mensagens de ferramenta.
        - Se um subagente retornar erro definitivo, explique a limitação e entregue o melhor resultado possível.
        - Responda no idioma do objetivo do usuário.
      TEXT

      names = Array(capabilities).map(&:to_s).reject(&:empty?).uniq
      return base if names.empty?

      "#{base}\n\n" \
        "Capacidades adicionais habilitadas: #{names.map { |name| "`#{name}`" }.join(", ")}.\n" \
        "- Use essas capacidades quando precisar de dados externos/atuais; cada chamada fica registrada no contexto durável.\n" \
        "- Ao usar resultados de busca, cite as fontes (URLs) e não invente fatos que não estejam nos resultados."
    end

    def supervisor_user(goal)
      "Objetivo: #{goal}"
    end

    def subagent_system(name, capabilities: [])
      base = <<~TEXT.strip
        Você é o subagente durável "#{name}" de uma execução supervisionada.

        Responsabilidades:
        - Resolver a tarefa recebida com o máximo de precisão.
        - Use `note(note)` para registrar achados relevantes no contexto durável antes de concluir.
          Essas notas sobrevivem a falhas do processo e ficam disponíveis caso você seja reiniciado.
        - Finalize com `finish(result)` contendo o resultado consolidado da tarefa.

        Regras:
        - Não tente delegar para outros agentes; você só possui `note` e `finish`.
        - Seja conciso e responda no idioma da tarefa.
      TEXT

      names = Array(capabilities).map(&:to_s).reject(&:empty?).uniq
      return base if names.empty?

      tools_text = names.map { |cap| "`#{cap}`" }.join(", ")
      base.sub(
        "- Não tente delegar para outros agentes; você só possui `note` e `finish`.",
        "- Não tente delegar para outros agentes. Ferramentas de controle: `note` e `finish`.\n" \
        "- Capacidades adicionais habilitadas: #{tools_text}. Use-as quando precisar de dados externos/atuais; " \
        "registre achados relevantes com `note` antes de concluir e cite as fontes (URLs) no resultado."
      )
    end

    def subagent_user(task)
      "Tarefa: #{task}"
    end
  end
end
