# frozen_string_literal: true

require "json"

module SupervisedAgents
  module LLM
    # Provedor determinístico para testes, demo e prova de recuperação.
    #
    # Cenários:
    # - "demo" / "fault": o subagente "pesquisador" falha de propósito no passo 2
    #   da geração 1; ao ser reiniciado (geração 2), usa a nota já persistida no
    #   contexto para concluir sem refazer o passo 1.
    # - "always_fail": todo subagente falha sempre, para exercitar o orçamento
    #   de reinícios e o fallback do supervisor.
    # - "fast" / "slow" (ou qualquer outro): sem falhas simuladas; "latency_ms"
    #   controla o sono por chamada.
    module Mock
      FAULT_SCENARIOS = %w[demo fault].freeze

      module_function

      def complete(messages, opts)
        latency = opts["latency_ms"].to_i
        sleep(latency / 1000.0) if latency.positive? && latency <= 60_000

        scenario = (opts["scenario"] || "demo").to_s
        role = (opts["role"] || "subagent").to_s
        agent = (opts["agent_name"] || "agente").to_s
        step = opts["step"].to_i
        generation = opts["generation"].to_i

        if %w[always_fail fail].include?(scenario) && role != "supervisor"
          raise LLM::Error, "falha simulada permanente do provedor para '#{agent}' (geração #{generation}, passo #{step + 1})"
        end

        if scenario == "capability"
          return capability_supervisor_response(messages, step, opts) if role == "supervisor"

          return capability_subagent_response(messages, step, opts)
        end

        if role == "supervisor"
          supervisor_response(messages, step, opts)
        else
          subagent_response(messages, step, generation, agent, scenario)
        end
      end

      def supervisor_response(messages, step, _opts)
        if step.zero?
          response([delegate_call("call_supervisor_1_pesquisador", "pesquisador",
                                  "Investigar 3 ângulos de demanda para café gelado no bairro e registrar uma nota durável."),
                    delegate_call("call_supervisor_1_redator", "redator",
                                  "Esboçar uma oferta e um argumento de venda para o café gelado a partir da pesquisa.")])
        else
          answer = build_supervisor_answer(messages)
          response([tool_call("call_supervisor_#{step + 1}_finish", "finish", { "answer" => answer })])
        end
      end

      def subagent_response(messages, step, generation, agent, scenario)
        fault = FAULT_SCENARIOS.include?(scenario) && agent == "pesquisador" && step == 1 && generation == 1
        if fault
          raise LLM::Error,
                "falha simulada do provedor no subagente 'pesquisador' (geração 1, passo 2) — o contexto já tem a nota"
        end

        if step.zero?
          response([tool_call("call_#{agent}_#{step + 1}_note", "note", { "note" => note_text(agent) })])
        else
          result = finish_text(agent, generation, extract_note(messages))
          response([tool_call("call_#{agent}_#{step + 1}_finish", "finish", { "result" => result })])
        end
      end

      def capability_supervisor_response(messages, step, opts)
        if step.zero?
          capability = Array(opts["capabilities"]).first.to_s
          response([delegate_call("call_supervisor_1_pesquisador", "pesquisador",
                                  "Use a capacidade '#{capability}' para pesquisar o tema e resuma os resultados.")])
        else
          response([tool_call("call_supervisor_#{step + 1}_finish", "finish", { "answer" => build_supervisor_answer(messages) })])
        end
      end

      def capability_subagent_response(messages, step, opts)
        capability = Array(opts["capabilities"]).first.to_s
        if capability.empty?
          raise LLM::Error, "cenário 'capability' exige ao menos uma capability habilitada em config['capabilities']"
        end

        if step.zero?
          response([tool_call("call_capability_#{step + 1}", capability,
                              { "query" => "cafeterias para trabalhar com notebook" })])
        else
          tool_message = messages.reverse.find { |message| message["role"] == "tool" && message["name"] == capability } ||
                         messages.reverse.find { |message| message["role"] == "tool" }
          content = tool_message ? tool_message["content"].to_s : "(sem resultado de ferramenta)"
          response([tool_call("call_capability_#{step + 1}_finish", "finish",
                              { "result" => "Resultado da capacidade #{capability}: #{content}" })])
        end
      end

      def response(tool_calls, content = "")
        { "content" => content, "tool_calls" => tool_calls }
      end

      def tool_call(id, name, arguments)
        { "id" => id, "name" => name, "arguments" => arguments }
      end

      def delegate_call(id, name, task)
        tool_call(id, "delegate", { "name" => name, "task" => task })
      end

      def note_text(agent)
        case agent
        when "pesquisador"
          "Demanda por café gelado cresce no verão; público jovem busca opções menos açucaradas; " \
            "combo com pão de queijo aumenta o ticket médio."
        when "redator"
          "Oferta: 'Café gelado da casa + pão de queijo'; tom leve, local e direto, com chamada para o fim da tarde."
        else
          "Nota durável de '#{agent}': achados principais registrados antes de concluir a tarefa."
        end
      end

      def extract_note(messages)
        messages.reverse_each do |message|
          next unless message["role"] == "assistant" && message["tool_calls"].is_a?(Array)

          call = message["tool_calls"].reverse.find { |tc| tc["name"] == "note" }
          next unless call

          note = (call["arguments"] || {})["note"]
          return note.to_s unless note.to_s.empty?
        end

        messages.reverse_each do |message|
          next unless message["role"] == "tool" && message["name"] == "note"

          parsed = JSON.parse(message["content"].to_s)
          noted = parsed.is_a?(Hash) && parsed["ok"]
          return "nota registrada (#{message["content"]})" if noted
        rescue JSON::ParserError
          next
        end

        nil
      end

      def finish_text(agent, generation, note)
        preserved = note ? note : "sem nota prévia no contexto"
        case agent
        when "pesquisador"
          "Relatório do pesquisador (geração #{generation}, contexto retomado): #{preserved} " \
            "[nota preservada em SQLite; passo 1 não foi refeito]"
        when "redator"
          "Texto do redator (geração #{generation}, contexto retomado): #{preserved} " \
            "[nota preservada em SQLite; passo 1 não foi refeito]"
        else
          "Resultado de #{agent} (geração #{generation}, contexto retomado): #{preserved}"
        end
      end

      def build_supervisor_answer(messages)
        results = messages.select { |m| m["role"] == "tool" && m["name"] == "delegate" }.filter_map do |message|
          parsed = JSON.parse(message["content"].to_s)
          parsed.is_a?(Hash) ? parsed : nil
        rescue JSON::ParserError
          nil
        end

        oks = results.select { |r| r["ok"] }
        errors = results.reject { |r| r["ok"] }

        if errors.empty? && !oks.empty?
          "Plano de lançamento concluído pelo supervisor. " +
            oks.map { |r| "#{r["agent"]}: #{r["result"]}" }.join(" | ")
        elsif !errors.empty?
          ok_text = oks.map { |r| "#{r["agent"]}: #{r["result"]}" }.join(" | ")
          err_text = errors.map { |r| "#{r["agent"]}: #{r["error"]}" }.join(" | ")
          "Plano concluído com fallback do supervisor. " \
            "#{ok_text.empty? ? "Nenhum subagente concluiu." : "Concluídos: #{ok_text}."} " \
            "Falhas definitivas: #{err_text}."
        else
          "Plano concluído pelo supervisor sem resultados de subagentes."
        end
      end
    end
  end
end
