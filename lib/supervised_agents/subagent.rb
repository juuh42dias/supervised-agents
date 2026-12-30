# frozen_string_literal: true

require "json"

module SupervisedAgents
  # Ator de subagente (GenServer-like).
  #
  # O subagente executa um loop próprio de LLM + ferramentas ("note" e "finish").
  # Todo avanço é persistido em SQLite ANTES de efeitos/continuação:
  #   resposta do LLM + ferramentas pendentes -> checkpoint atômico
  #   execução de cada ferramenta                -> checkpoint atômico + evento
  # Assim, se o processo morrer em qualquer ponto, a próxima geração carrega
  # o contexto e continua exatamente de onde parou (sem refazer passos já
  # commitados).
  class Subagent < Actor
    def initialize(run_id:, agent_id:, on_exit:, database: nil, migrate: true, db_path: nil)
      super(name: "subagent:#{agent_id}", on_exit: on_exit)
      @run_id = run_id
      @agent_id = agent_id
      @database = database || db_path
      @auto_migrate = migrate
      @store = nil
    end

    private

    def init_actor(_args)
      @store = Store.new(@database, migrate: @auto_migrate)
      @agent = @store.get_agent(@agent_id) or raise Store::Error, "subagente inexistente: #{@agent_id}"
      @run = @store.get_run(@run_id) or raise Store::Error, "run inexistente: #{@run_id}"
      @context = @store.get_context(@agent_id) or raise Store::Error, "contexto inexistente: #{@agent_id}"

      stop(:normal) unless Store.running_run?(@run[:status])
      @config = @run[:config]
      @data = @context[:data]
      @data["messages"] ||= []
      @data["pending"] ||= []
      @step = @context[:step].to_i
      @generation = @agent[:generation].to_i
      @agent_name = @agent[:name]
      @task = @agent[:task]
      @goal = @run[:goal]

      cast(:advance)
    end

    def handle_cast(message)
      case message
      when :advance
        advance
      else
        raise Error, "mensagem inesperada para subagente: #{message.inspect}"
      end
    end

    def terminate_actor(_reason)
      @store&.close
    rescue StandardError
      nil
    end

    def advance
      ensure_run_running!
      run = @store.get_run(@run_id)
      if run.nil? || !Store.running_run?(run[:status]) || Store.terminal_agent?(@agent[:status])
        stop(:normal)
      end

      process_pending

      if @step >= max_steps
        fail_permanently!("limite de max_steps (#{max_steps}) atingido no subagente '#{@agent_name}'")
      end

      request_llm
    end

    def process_pending
      loop do
        item = @data["pending"].first
        break unless item

        case item["name"].to_s
        when "note"
          execute_note(item)
        when "finish"
          execute_finish(item)
        else
          execute_capability(item)
        end
      end
    end

    def execute_capability(item)
      arguments = item["arguments"].is_a?(Hash) ? item["arguments"] : {}
      outcome = Tools.invoke_capability(
        item["name"], arguments,
        role: "subagent",
        enabled: @config["capabilities"] || [],
        context: {
          run_id: @run_id, agent_id: @agent_id, agent_name: @agent_name, role: "subagent",
          generation: @generation, step: @step, config: @config, store: @store
        }
      )
      if outcome.nil?
        return resolve_tool(item, { "ok" => false, "error" => "ferramenta desconhecida ou não permitida: #{item["name"]}" },
                            event_type: "tool_rejected")
      end

      result = outcome[:result]
      resolve_tool(item, result, event_type: "capability_executed", extra: {
        "capability" => outcome[:capability].name,
        "ok" => result["ok"] == true,
        "duration_ms" => outcome[:duration_ms]
      })
    end

    def execute_note(item)
      args = item["arguments"].is_a?(Hash) ? item["arguments"] : {}
      note = args["note"].to_s
      if note.strip.empty?
        resolve_tool(item, { "ok" => false, "error" => "note exige o campo 'note' não vazio" },
                     event_type: "tool_rejected")
      else
        resolve_tool(item, { "ok" => true, "noted" => true },
                     event_type: "tool_executed", extra: { "tool" => "note" })
      end
    end

    def execute_finish(item)
      args = item["arguments"].is_a?(Hash) ? item["arguments"] : {}
      raw = args.key?("result") ? args["result"] : args["answer"]
      result = raw.nil? ? "" : raw.to_s
      if result.strip.empty?
        resolve_tool(item, { "ok" => false, "error" => "finish exige o campo 'result' não vazio" },
                     event_type: "tool_rejected")
        return
      end

      @data["messages"] << {
        "role" => "tool",
        "tool_call_id" => item["id"].to_s,
        "name" => "finish",
        "content" => JSON.generate({ "ok" => true, "finished" => true })
      }
      @data["pending"].shift
      complete_with_result(result)
    end

    def resolve_tool(item, payload, event_type:, extra: {})
      ensure_run_running!
      @data["messages"] << {
        "role" => "tool",
        "tool_call_id" => item["id"].to_s,
        "name" => item["name"].to_s,
        "content" => JSON.generate(payload)
      }
      @data["pending"].shift
      @agent = @store.checkpoint_agent!(
        @agent_id,
        generation: @generation,
        step: @step,
        data: @data,
        status: "running",
        event: {
          "type" => event_type,
          "payload" => {
            "tool" => item["name"].to_s, "generation" => @generation, "step" => @step
          }.merge(extra)
        }
      )
    end

    def request_llm
      ensure_run_running!
      requested_step = @step + 1
      @store.add_event(@run_id, @agent_id, "llm_requested", {
        "role" => "subagent", "name" => @agent_name,
        "step" => requested_step, "generation" => @generation
      })

      response = LLM.complete(@data["messages"], llm_opts)
      # Cancelado/pausado durante a chamada em voo: descarta a resposta.
      ensure_run_running!
      @step += 1

      content = response["content"].to_s
      calls = Array(response["tool_calls"])
      assistant = { "role" => "assistant", "content" => content, "tool_calls" => calls }
      @data["messages"] << assistant

      if calls.empty?
        @data["pending"] = []
        result = content.strip.empty? ? "(subagente concluiu sem texto)" : content
        complete_with_result(result)
      else
        @data["pending"] = calls.map do |call|
          {
            "id" => call["id"].to_s,
            "name" => call["name"].to_s,
            "arguments" => call["arguments"].is_a?(Hash) ? call["arguments"] : {}
          }
        end
        @agent = @store.checkpoint_agent!(
          @agent_id,
          generation: @generation,
          step: @step,
          data: @data,
          status: "running",
          event: {
            "type" => "llm_responded",
            "payload" => {
              "role" => "subagent", "name" => @agent_name, "step" => @step,
              "generation" => @generation,
              "tool_calls" => @data["pending"].map { |pending| pending["name"] }
            }
          }
        )
        advance
      end
    end

    def complete_with_result(result)
      ensure_run_running!
      @data["pending"] = []
      @agent = @store.complete_agent!(
        agent_id: @agent_id, generation: @generation, step: @step, data: @data, result: result
      )
      stop(:normal)
    end

    def fail_permanently!(error)
      ensure_run_running!
      @store.fail_agent!(agent_id: @agent_id, generation: @generation, step: @step, data: @data, error: error)
      stop(:normal)
    end

    # Interrompe o ator (Actor::Stop) se o run deixou de estar "running".
    def ensure_run_running!
      run = @store.get_run(@run_id)
      stop(:normal) unless run && Store.running_run?(run[:status])
    end

    def llm_opts
      @config.merge(
        "role" => "subagent",
        "agent_name" => @agent_name,
        "generation" => @generation,
        "step" => @step,
        "task" => @task,
        "goal" => @goal
      )
    end

    def max_steps
      (@config["max_steps"] || 12).to_i
    end
  end
end
