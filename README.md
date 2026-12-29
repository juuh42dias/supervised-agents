# supervised-agents

[![CI](https://github.com/juuh42dias/supervised-agents/actions/workflows/ci.yml/badge.svg)](https://github.com/juuh42dias/supervised-agents/actions/workflows/ci.yml)
![Ruby](https://img.shields.io/badge/Ruby-%E2%89%A5%203.2-CC342D?logo=ruby&logoColor=white)
![SQLite](https://img.shields.io/badge/SQLite-WAL%20%2B%20FULL-003B57?logo=sqlite&logoColor=white)
![License](https://img.shields.io/badge/license-MIT-green)
![Estudos e PoC](https://img.shields.io/badge/projeto-estudos%20%26%20PoC-orange)

> **Projeto de estudos e provas de conceito (PoC).** Este repositório foi criado para aprender, experimentar e demonstrar conceitos de Actor Model, GenServer-like, supervision trees, execução durável, SQLite, Ractor e capacidades registráveis em Ruby. Não é um runtime de produção nem uma biblioteca madura para cargas críticas — use como referência educacional e base para novos experimentos.

Mini orquestrador agêntico supervisionado em Ruby, inspirado em **Actor Model**, **GenServer** e **supervision trees** do Elixir/Erlang.

Um **agente supervisor** planeja, delega para **subagentes** e monitora cada ator. Se um subagente — ou o próprio supervisor — falhar por exceção, crash ou **sinal Unix**, o supervisor faz *spawn* de uma nova geração. O novo processo carrega o último contexto persistido em **SQLite** e continua o trabalho sem refazer os passos já commitados.

> *Let it crash*, mas com contexto durável: a falha fica isolada no ator, o supervisor decide o restart e o SQLite guarda o que já foi consolidado.

📐 [Arquitetura e invariantes](docs/ARCHITECTURE.md) · 🧭 [Caderno de decisões arquiteturais (HTML + Mermaid)](docs/decisoes-arquiteturais.html) · 🧪 [Provas executáveis e saídas observadas](docs/PROOFS.md) · 🧵 [Experimento com Ractor](docs/RACTOR_EXPERIMENT.md) · 🤖 [Prova real com LLM](docs/PROOFS_REAL_LLM.md)

---

## Demo em 20 segundos

```bash
bundle install
bundle exec bin/supervised-agents demo --latency-ms 0
```

A demo pede ao supervisor que planeje o lançamento de um café gelado. O supervisor delega para dois subagentes (`pesquisador` e `redator`). O `pesquisador` registra uma nota durável no passo 1 e **falha de propósito** no passo 2 da geração 1. O `SupervisorAgent` detecta a morte do ator, agenda um backoff e faz spawn da geração 2, que lê o contexto do SQLite e conclui sem refazer a nota.

Trecho real da saída (linha do tempo completa em [`docs/PROOFS.md`](docs/PROOFS.md)):

```text
run_id=run_235763921f4b
Linha do tempo (30 eventos):
  #007 ... subagent_spawned             pesquisador  {"generation":1,"mode":"initial","restart_count":0}
  #008 ... llm_requested               pesquisador  {"step":1,"generation":1}
  #009 ... llm_responded               pesquisador  {"step":1,"generation":1,"tool_calls":["note"]}
  #010 ... tool_executed               pesquisador  {"tool":"note","generation":1,"step":1}
  #011 ... llm_requested               pesquisador  {"step":2,"generation":1}
  #012 ... subagent_crashed            pesquisador  {"generation":1,"reason":"SupervisedAgents::LLM::Error: falha simulada ..."}
  #013 ... subagent_restart_scheduled  pesquisador  {"attempt":1,"max_restarts":3,"backoff_ms":100}
  #014 ... subagent_spawned            pesquisador  {"generation":2,"mode":"respawn","restart_count":1}
  #015 ... llm_requested               pesquisador  {"step":2,"generation":2}
  #016 ... llm_responded               pesquisador  {"step":2,"generation":2,"tool_calls":["finish"]}
  #017 ... subagent_completed          pesquisador  {"generation":2,"step":2,"result":"Relatório do pesquisador (geração 2, contexto retomado): ..."}
  ...
  #030 ... run_completed               supervisor   {"generation":1,"step":2,"result":"Plano de lançamento concluído pelo supervisor. ..."}

Resultado final:
Plano de lançamento concluído pelo supervisor. pesquisador: Relatório do pesquisador (geração 2, contexto retomado):
Demanda por café gelado cresce no verão; ... [nota preservada em SQLite; passo 1 não foi refeito] | redator: ...

Subagentes:
  - pesquisador: status=completed geração=2 reinícios=1
  - redator: status=completed geração=1 reinícios=0
```

O que a linha do tempo mostra:

- `llm_requested step=1` do `pesquisador` aconteceu **uma única vez** (geração 1);
- `tool_executed note` aconteceu **uma única vez** (geração 1);
- o passo 2 foi tentado na geração 1, falhou, e foi repetido na geração 2 — agora com a nota já presente no contexto;
- `generation` e `restart_count` ficam no SQLite, não só na memória.

---

## Como funciona

### Árvore de supervisão

```text
Runtime (fachada + supervisão de topo + registro de runs)
└── RunSupervisor (Actor)                    orçamento de topo em memória; reinicia o SupervisorAgent
    └── SupervisorAgent (Actor/GenServer)    agente LLM supervisor + supervisor dos subagentes
        ├── Subagent "pesquisador" (Actor)   loop LLM + ferramentas note/finish
        └── Subagent "redator" (Actor)       loop LLM + ferramentas note/finish
```

| Camada | Papel | Quem a reinicia | Onde fica o orçamento |
| --- | --- | --- | --- |
| `Subagent` | Executa uma tarefa delegada; usa `note` e `finish` | `SupervisorAgent` (via callback `on_exit`) | `agents.restart_count` no SQLite (`max_restarts`) |
| `SupervisorAgent` | Agente LLM que delega, acompanha e consolida; também é o supervisor dos subagentes | `RunSupervisor` | `agents.restart_count` do root no SQLite (`max_restarts`) |
| `RunSupervisor` | Supervisiona o `SupervisorAgent`; encaminha sinais | `Runtime` (supervisão de topo) | tentativas em memória por run (`max_restarts`); ao esgotar, `run_failed` |
| `Runtime` / CLI | Processo SO; cria/retoma runs, aguarda conclusão e trata sinais | Operador (`resume`) | SQLite em disco |

O `Actor` ([`lib/supervised_agents/actor.rb`](lib/supervised_agents/actor.rb)) é um GenServer-like mínimo:

- cada ator tem **mailbox própria** (`Thread::Queue`) e processa mensagens sequencialmente;
- `cast` é assíncrono; `call` é síncrono com timeout e propaga exceções como `RemoteError`;
- o estado é privado da thread; não há lock compartilhado entre atores;
- falhas escapam do loop, ficam registradas em `exit_reason` e disparam `on_exit` para o pai — o equivalente a um sinal de saída monitorado;
- `interrupt!(exception)` lança uma exceção dentro da thread, interrompendo até um `sleep`/I/O em andamento (é assim que sinais Unix e shutdown derrubam atores vivos).

> **Nota de implementação:** os atores de um run são *processos leves* no sentido do Actor Model/GenServer (threads Ruby com mailbox e isolamento lógico), não processos do SO separados. O **processo SO** (CLI/Runtime) é a unidade de crash total e retomada via SQLite. Veja [Limitações](#limitações-e-decisões-de-design).

### Protocolo de checkpoint

A durabilidade não depende de capturar sinais: depende de **quando** cada fato vira transação no SQLite.

1. **Antes de chamar o LLM**, o ator grava `llm_requested` (passo, geração, agente).
2. **A resposta do LLM** (mensagem `assistant` + `tool_calls` pendentes + `contexts.step`) é commitada atomicamente **antes** de executar qualquer ferramenta. Se o ator morrer durante a chamada, a chamada é refeita; se morrer depois do commit, ela **não** é refeita.
3. **Cada ferramenta** executada atualiza o contexto, remove a pendência e registra `tool_executed`/`tool_rejected` na mesma transação. `note` é um efeito puramente lógico; `finish` conclui o subagente.
4. **`delegate(name, task)`** é idempotente por `(run_id, name)`: cria o subagente na primeira vez; se o mesmo nome já existe, reutiliza o resultado concluído ou retoma o subagente ativo do checkpoint.
5. **`finish` / conclusão do root** grava contexto + status do agente + status do run + evento em uma única transação (`complete_agent!` / `complete_run!`).

O SQLite roda em modo **WAL**, `synchronous=FULL`, `foreign_keys=ON` e `busy_timeout=10s`. Cada ator tem **sua própria conexão** (nenhuma conexão é compartilhada entre threads), transações de escrita usam `BEGIN IMMEDIATE` e retentam `SQLITE_BUSY`. O schema está em [`lib/supervised_agents/store.rb`](lib/supervised_agents/store.rb).

Consequências práticas:

- Passos já commitados não são refeitos após crash, `SIGKILL`, `SIGUSR1`, `SIGUSR2`, `SIGTERM` ou exceção.
- Trabalho **em voo** (por exemplo, uma chamada de LLM que ainda não retornou) pode ser repetido — o modelo atual é *at-least-once* para a chamada em voo.
- Um subagente que já terminou pode ser reutilizado pelo supervisor sem spawnar outro ator.

### Falhas, reinícios e orçamento

O backoff é exponencial com teto:

```text
delay_ms = min(base_backoff_ms * 2^(tentativa - 1), max_backoff_ms)
```

- `Subagent`: em falha, o `SupervisorAgent` registra `subagent_crashed`, chama `schedule_agent_restart!` (incrementa `restart_count` e marca `interrupted`) e agenda o respawn. Se `restart_count >= max_restarts`, o subagente vira `failed` definitivamente; o supervisor recebe esse erro como resultado da ferramenta `delegate` e pode concluir com fallback.
- `SupervisorAgent`: se morrer, o `RunSupervisor` registra `supervisor_crashed`, aplica o mesmo orçamento no agente root e agenda um novo `SupervisorAgent` (geração + 1), que recarrega o contexto e os subagentes pendentes do SQLite.
- `RunSupervisor`: se morrer, o callback de topo do `Runtime` registra `run_supervisor_crashed` e agenda um novo `RunSupervisor` com backoff. Se as tentativas de topo excederem `max_restarts`, o run é marcado `failed` com `fail_run_system!`.
- `resume` após queda do processo SO **não** consome `restart_count`: é recuperação de processo, não uma falha do agente. Gerações são incrementadas (`supervisor_spawned` / `subagent_spawned` com `mode="respawn"`) para deixar claro que houve nova instância.

### Tabela de falhas

| Falha | Quem detecta | Recuperação | Evidência |
| --- | --- | --- | --- |
| Exceção no subagente (ex.: erro do LLM) | `SupervisorAgent` via `on_exit` | backoff → spawn de nova geração → contexto do SQLite | `subagent_crashed`, `subagent_restart_scheduled`, `subagent_spawned`, `subagent_completed` |
| `SIGUSR1` no processo | `Signals` → `Runtime` → `RunSupervisor` → `SupervisorAgent` | interrompe subagentes vivos com `Signals::Interrupted`; cada um segue o fluxo de falha acima | `signal_received`, `signal_interrupt`, `subagent_crashed`, `subagent_spawned` geração 2 |
| `SIGUSR2` no processo | `RunSupervisor` | interrompe o `SupervisorAgent`; `RunSupervisor` agenda novo root; subagentes são retomados do checkpoint | `signal_received` (target `supervisor`), `supervisor_crashed`, `supervisor_restart_scheduled`, `supervisor_spawned` geração 2 |
| Crash do `RunSupervisor` | `Runtime#handle_run_supervisor_exit` | novo `RunSupervisor` + `SupervisorAgent` do SQLite, com orçamento de topo | `run_supervisor_crashed`, `run_supervisor_restart_scheduled` |
| Orçamento esgotado | `Store` / `Runtime` | subagente vira `failed` e o supervisor decide com fallback; root/topo sem orçamento marca o run `failed` | `subagent_failed`, `supervisor_restart_budget_exhausted`, `run_failed` |
| `SIGTERM` / `SIGINT` / `SIGHUP` | `Signals` | shutdown gracioso: runs/agentes ativos viram `interrupted` no SQLite, atores são encerrados, processo sai com código 0 | `shutdown_requested`; `resume` em novo processo continua |
| `SIGKILL` / queda de energia | ninguém (SO mata) | transações já commitadas estão no WAL; `resume` recarrega o contexto | `run_resumed`, novas gerações, sem refazer passos commitados |

### Sinais Unix

O mapa de sinais ([`lib/supervised_agents/signals.rb`](lib/supervised_agents/signals.rb)) usa *self-pipe*: o `Signal.trap` só escreve no pipe; uma thread dedicada lê e chama `Runtime#handle_os_signal` fora do contexto de trap, onde é seguro usar SQLite, filas e locks.

| Sinal | Efeito em processo vivo | Recuperação | Automático? |
| --- | --- | --- | --- |
| `SIGUSR1` | Interrompe subagentes vivos | `SupervisorAgent` faz spawn da nova geração a partir do checkpoint | Sim, no mesmo processo |
| `SIGUSR2` | Interrompe o `SupervisorAgent` | `RunSupervisor` faz spawn de novo root e subagentes a partir do checkpoint | Sim, no mesmo processo |
| `SIGTERM`, `SIGINT`, `SIGHUP` | Marca runs/agentes ativos como `interrupted` e encerra com exit 0 | `resume` (mesmo run_id) continua do último checkpoint | Não; requer `resume` |
| `SIGKILL` | Morte imediata do processo SO | `resume` recarrega o SQLite e incrementa gerações | Não; requer `resume` |

---

## Começando

Pré-requisitos: **Ruby ≥ 3.2** (testado com Ruby 4.0.10) e Bundler. A gem `sqlite3` compila/embute o SQLite; não há servidor externo.

```bash
bundle install
bundle exec rake test          # suíte completa (unidade + integração com sinais reais)
bundle exec bin/supervised-agents demo
```

### CLI

```text
bundle exec bin/supervised-agents demo [OBJETIVO]       # demo com falha simulada e retomada
bundle exec bin/supervised-agents run "OBJETIVO"        # cria e executa um run
bundle exec bin/supervised-agents resume [RUN_ID]       # retoma runs ativos/interrompidos
bundle exec bin/supervised-agents status [RUN_ID]       # lista runs ou status detalhado
bundle exec bin/supervised-agents inspect RUN_ID        # agentes + linha do tempo completa
bundle exec bin/supervised-agents version
bundle exec bin/supervised-agents help
```

Opções úteis de `run` (veja `run --help`):

| Opção | Default | Descrição |
| --- | --- | --- |
| `--db PATH` | `./supervised_agents.db` ou `$SUPERVISED_AGENTS_DB` | arquivo SQLite |
| `--provider mock\|openai` | `mock` | provedor de LLM |
| `--scenario demo\|fault\|fast\|slow\|always_fail\|capability` | `demo` | comportamento do provedor `mock` |
| `--capability NOME` | nenhuma | ativa uma capacidade registrada (repetível; ex.: `--capability web_search`) |
| `--latency-ms N` | `0` | latência simulada por chamada no `mock` |
| `--max-restarts N` | `3` | orçamento de reinícios (subagentes, root e topo) |
| `--max-steps N` | `12` | limite de passos de LLM por agente |
| `--base-backoff-ms` / `--max-backoff-ms` | `100` / `2000` | backoff exponencial |
| `--model`, `--base-url` | — | usados com `--provider openai` |
| `--timeout SEGUNDOS` | `120` | tempo máximo aguardando o run |
| `--json` | desligado | saída em JSON (stdout limpo) |

Exemplos:

```bash
# Run rápido sem falhas simuladas
bundle exec bin/supervised-agents run "Criar plano de testes" --scenario fast --db ./state.db

# Run com falha permanente nos subagentes: esgota o orçamento e o supervisor conclui com fallback
bundle exec bin/supervised-agents run "Testar fallback" --scenario always_fail --max-restarts 1 --db ./state.db

# Inspecionar depois
bundle exec bin/supervised-agents status --db ./state.db
bundle exec bin/supervised-agents inspect <run_id> --db ./state.db --json
```

`resume` sem `RUN_ID` retoma todos os runs em `running`/`interrupted`. As configurações do run (provedor, modelo, cenário, limites) ficam no SQLite; a chave da API **não** é persistida.

### Usando um LLM real (OpenAI-compatible)

O provedor `openai` fala Chat Completions com *function calling* e funciona com OpenAI, OpenRouter, Ollama, vLLM, LM Studio etc. O modelo precisa suportar *tools*.

```bash
export OPENAI_API_KEY="sk-..."
bundle exec bin/supervised-agents run "Pesquise e proponha um plano de lançamento" \
  --provider openai --model gpt-4o-mini --db ./state.db
```

Endpoint local sem chave (o runtime não envia header de autorização se a chave estiver vazia):

```bash
bundle exec bin/supervised-agents run "Planeje o lançamento" \
  --provider openai --base-url http://127.0.0.1:11434/v1 \
  --model qwen2.5:7b --db ./state.db
```

- Ferramentas do supervisor: `delegate(name, task)` e `finish(answer)`.
- Ferramentas do subagente: `note(note)` e `finish(result)`.
- `OPENAI_API_KEY` é lida do ambiente a cada chamada e nunca vai para o SQLite.
- Se o endpoint for `api.openai.com` e não houver `OPENAI_API_KEY`, o `run` falha na validação antes de criar o run.
- O provedor envia `User-Agent: supervised-agents/<versão>` e `x-opencode-session: ses_<24 hex>`. O `session_id` é gerado uma vez por run e persistido em `runs.config` (estável entre `resume`s; não é segredo).

O caminho HTTP do provedor é coberto por um servidor stub local em [`test/openai_end_to_end_test.rb`](test/openai_end_to_end_test.rb).

#### OpenCode Go (validado com LLM real)

O gateway do OpenCode Go expõe Chat Completions em `https://opencode.ai/inference/go/openai/v1` e aceita a chave `OPENCODE_API_KEY_SELF_AGENT` como Bearer token. Descoberta importante durante a prova: o tier **gratuito** do OpenCode recusa clientes externos com `HTTP 429 FreeUsageLimitError` (“Free models work in OpenCode”), e modelos pagos avulsos exigem saldo; para acesso fora do cliente oficial é preciso usar o plano **Go** (ou modelos pagos).

```bash
export OPENAI_API_KEY="$OPENCODE_API_KEY_SELF_AGENT"
bundle exec bin/supervised-agents run "Planeje o lançamento de um café gelado..." \
  --provider openai --base-url https://opencode.ai/inference/go/openai/v1 \
  --model glm-5.3-flash --db ./state.db
```

- O endpoint Go exige `x-opencode-session` (sem ele: `HTTP 400 MissingSessionID`); o header é enviado automaticamente pelo provedor.
- A chave continua sendo lida apenas de `OPENAI_API_KEY`/ambiente e nunca é gravada no SQLite, nos eventos ou nos relatórios.
- Prova real completa (3 execuções com `glm-5.3-flash`, `SIGUSR1` em subagente durante chamada HTTP real, `SIGUSR2` no supervisor com resultados já persistidos, 13/13 checks): [`docs/PROOFS_REAL_LLM.md`](docs/PROOFS_REAL_LLM.md); script reproduzível em [`scripts/real_llm_failure_proof.rb`](scripts/real_llm_failure_proof.rb).

### Capacidades (tools) extensíveis

Além das ferramentas de controle (`delegate`, `note`, `finish`), o runtime tem um registro de **capacidades** em [`lib/supervised_agents/tools.rb`](lib/supervised_agents/tools.rb). Cada capacidade é uma instância de `Tools::Capability` com nome, descrição, JSON Schema dos argumentos, papéis permitidos (`supervisor` e/ou `subagent`) e um handler Ruby. O registro é global e thread-safe (`Tools.register`, `Tools.capability`, `Tools.capabilities`, `Tools.unregister`).

Habilitando por run (CLI ou API):

```bash
bundle exec bin/supervised-agents run "Pesquise cafeterias para trabalhar com notebook em <cidade>" \
  --provider openai --base-url https://opencode.ai/inference/go/openai/v1 --model glm-5.3-flash \
  --capability web_search --db ./state.db
```

```ruby
runtime.start_run("...", config: { "capabilities" => ["web_search"] })
```

O que acontece:

- `Runtime#normalize_config` valida os nomes no registro (nome desconhecido → `ArgumentError` antes de criar o run) e persiste `capabilities` em `runs.config`;
- o provedor `openai` injeta os schemas das capacidades habilitadas **apenas nos papéis permitidos** (`Tools.openai_tools(role, capabilities: ...)`); os prompts também mencionam as capacidades quando habilitadas;
- quando o modelo chama uma capacidade habilitada/permitida, o ator executa o handler com `(arguments, context)` — `context` traz `run_id`, `agent_id`, `agent_name`, `role`, `generation`, `step`, `config` e `store`;
- o resultado vira uma mensagem `tool` JSON no contexto, é commitado no checkpoint (`capability_executed` com `capability`, `ok`, `duration_ms`, `generation`, `step`) e o LLM continua;
- capacidade desconhecida, desabilitada ou não permitida para o papel vira `tool_rejected`; exceção no handler ou resultado não serializável vira `{"ok" => false, "error" => ...}` para o LLM, sem derrubar o ator.

**Capacidade embutida `web_search`:** busca no DuckDuckGo HTML (com fallback para o endpoint lite), sem chave de API. Argumentos: `query` (obrigatório) e `max_results` (1–10, default 5). Retorna `{ok, query, source, count, results: [{rank, title, url, snippet}]}`. É *best-effort* (pode receber captcha/rate limit) e os resultados devem ser verificados nas URLs antes de confirmar horários/regras. Para testes/proxy, `SUPERVISED_AGENTS_SEARCH_ENDPOINT` sobrescreve o endpoint.

Validado com LLM real (`glm-5.3-flash` via OpenCode Go, `--capability web_search`): o supervisor chamou `web_search` diretamente (`capability_executed ok=true duration_ms=627.1`) e devolveu 3 resultados reais com URLs (`run_dfe1d801928d`).

Adicionando uma capacidade nova (antes de criar o `Runtime`):

```ruby
SupervisedAgents::Tools.register(
  name: "http_get",
  description: "Faz GET de uma URL http(s) e devolve status e corpo truncado.",
  parameters: {
    "type" => "object",
    "properties" => { "url" => { "type" => "string" } },
    "required" => ["url"]
  },
  roles: [:subagent]
) do |args, ctx|
  # ctx[:run_id], ctx[:agent_id], ctx[:step] podem compor idempotency keys
  { "ok" => true, "url" => args["url"] } # deve ser JSON-serializável
end
```

Regras do registro: nomes seguem `[a-z0-9][a-z0-9_-]{0,31}` e não podem colidir com `delegate`, `finish` ou `note`; registro duplicado levanta `ArgumentError`; use `Tools.unregister("nome")` para remover (útil em testes). Handlers podem ser chamados concorrentemente por vários atores, então precisam ser thread-safe. A execução da capacidade ocorre **antes** do checkpoint da mensagem `tool`: se o processo morrer durante/depois do efeito e antes do commit, ela roda de novo na retomada (*at-least-once*) — para efeitos externos, use `ctx[:run_id]`/`ctx[:agent_id]`/`ctx[:step]` como idempotency key ou um outbox no handler. O experimento com Ractor ainda não suporta capacidades (`ArgumentError` se configuradas).

### Testando sinais Unix na prática

Use `--scenario slow --latency-ms 600` para ter uma janela confortável em cada chamada de LLM:

```bash
DB=./state.db
bundle exec bin/supervised-agents run "Planejar lançamento" --scenario slow --latency-ms 600 --db "$DB" &
PID=$!

# 1) Interrompe subagentes vivos; o supervisor faz spawn do checkpoint e o run termina sozinho
kill -USR1 "$PID"

# 2) Interrompe o agente supervisor; o RunSupervisor reinicia root + subagentes do checkpoint
kill -USR2 "$PID"

# 3) Shutdown gracioso: marca interrupted e sai com código 0; continue depois
kill -TERM "$PID"
wait "$PID"
bundle exec bin/supervised-agents resume --db "$DB"

# 4) Crash abrupto: o processo morre sem cleanup; continue do último commit
kill -KILL "$PID"
bundle exec bin/supervised-agents resume --db "$DB"
```

A linha do tempo (`inspect RUN_ID --db "$DB"`) mostra `signal_received`, `signal_interrupt`, `subagent_crashed`, `supervisor_crashed`, `subagent_spawned`/`supervisor_spawned` com a nova geração, `shutdown_requested`, `run_resumed`, etc.

### Usando como biblioteca

```ruby
require "supervised_agents"

runtime = SupervisedAgents::Runtime.new(db_path: "state.db")
signals = SupervisedAgents::Signals.install!(runtime) # opcional em uso embutido

begin
  run_id = runtime.start_run(
    "Planeje o lançamento de um café gelado",
    config: { "provider" => "mock", "scenario" => "demo", "max_restarts" => 3 }
  )
  run = runtime.await(run_id, timeout: 60)
  puts run[:status]   # "completed" ou "failed"
  puts run[:result]

  # Depois de um crash do processo, um novo Runtime no mesmo banco retoma:
  # runtime2 = SupervisedAgents::Runtime.new(db_path: "state.db")
  # runtime2.resume            # => ["run_..."]
  # runtime2.await(run_id)
ensure
  signals&.uninstall!
  runtime.shutdown
end
```

Também é possível chamar `runtime.resume(run_id)`, `runtime.interrupt_subagents("SIGUSR1")`, `runtime.interrupt_supervisors("SIGUSR2")` e `runtime.handle_os_signal("SIGTERM")` diretamente (os testes de unidade usam esses métodos).

---

## Dados persistidos

Quatro tabelas em [`lib/supervised_agents/store.rb`](lib/supervised_agents/store.rb):

| Tabela | Conteúdo |
| --- | --- |
| `runs` | objetivo, status (`running`, `interrupted`, `completed`, `failed`), resultado/erro, `config` JSON, timestamps |
| `agents` | root e subagentes: `run_id`, `parent_id`, `name`, `role`, `task`, `status`, `result`, `error`, `generation`, `restart_count`, timestamps; `UNIQUE(run_id, name)` |
| `contexts` | por agente: `step`, `generation`, `data` JSON (`messages` + `pending`), `updated_at` |
| `events` | log append-only por run: `type`, `agent_id`, `payload` JSON, `created_at` |

Todo o histórico de mensagens (system, user, assistant com `tool_calls`, tool results), pendências e resultados fica em `contexts.data`. O DDL completo, a máquina de estados e o catálogo de eventos estão em [`docs/ARCHITECTURE.md`](docs/ARCHITECTURE.md).

---

## Testes e provas

```bash
bundle exec rake test
```

A suíte cobre unidade, integração e processo SO real:

| Arquivo | O que prova |
| --- | --- |
| `test/actor_test.rb` | mailbox serializada, `call`/`cast`, crash propaga `RemoteError` e dispara `on_exit`, `interrupt!` libera ator bloqueado e é seguro imediatamente após o `start` (inclusive antes da thread entrar no loop) |
| `test/store_test.rb` | WAL, persistência entre conexões, checkpoints atômicos, idempotência de subagente por nome, orçamento de reinícios, `interrupt_active_runs!`, `reopen_run!`, `fail_run_system!` |
| `test/llm_test.rb` | validação de nomes e schemas, encoding/decoding OpenAI-compatible, POST HTTP real contra stub local, erro HTTP → `LLM::Error`, respostas do mock |
| `test/tools_capability_test.rb` | registro/validação de `Tools::Capability`, resolução por papel e lista habilitada, schema OpenAI por papel, handler com exceção/resultado inválido → `ok:false`, `web_search` contra stub HTML (formato html e lite, redirect `uddg`, entidades, erro HTTP, sem resultados) e runtime mock com `--capability`/`capability_executed` |
| `test/openai_end_to_end_test.rb` | runtime completo usando `--provider openai` contra um endpoint OpenAI-compatible local: 6 chamadas HTTP, tools corretas, `tool_call_id`s correlacionados, subagentes concluindo |
| `test/runtime_test.rb` | demo com crash do `pesquisador` (nota não refeita), cenário sem falhas, `always_fail` com fallback, timeout/validações, `resume` após abandono, shutdown imediato após `start`, merge de configuração |
| `test/supervision_test.rb` | `SIGUSR1`/`SIGUSR2` em processo, crash do `RunSupervisor` com restart de topo, orçamento de topo esgotado, orçamento do root com `max_restarts=0`, shutdown bloqueando restart agendado |
| `test/cli_test.rb` | `demo`, `run --json`, `status`, `inspect`, `resume` sem pendências, exit code 1 em run falho, erros de opções/DB, ajuda/versão |
| `test/integration/os_signals_test.rb` | **processo SO real** com `SIGUSR1`, `SIGUSR2`, `SIGTERM` + `resume` e `SIGKILL` + `resume`, verificando gerações, eventos e que a nota do passo 1 foi executada exatamente uma vez |
| `test/ractor_experiment_test.rb` | experimento com Ractors: demo, `SIGUSR1` real, `SIGUSR2` com contexto pré-carregado, crash inesperado do Ractor supervisor, `SIGTERM` + `resume`, fallback; `Ractor.count` volta a 1 |

Resultado observado na última execução local (Ruby 4.0.10, macOS): **61 testes, 1021 asserções, 0 falhas** em ~21,7 s. As provas com sinais reais, os números atualizados e os comandos de reprodução estão em [`docs/PROOFS.md`](docs/PROOFS.md). A prova com LLM real (rede + chave, fora da suíte) está em [`docs/PROOFS_REAL_LLM.md`](docs/PROOFS_REAL_LLM.md).

### Experimento com Ractor

Além do runtime principal (atores em threads), o repositório traz um experimento executável que troca os atores por **Ractors** no Ruby 4.0 (`Ractor::Port` como mailbox, Ractors aninhados supervisor → subagentes, SQLite por Ractor, interrupção cooperativa em checkpoints):

```bash
bundle exec ruby experiments/ractor/demo.rb
bundle exec ruby -Ilib:test test/ractor_experiment_test.rb
```

O experimento reproduz a demo (falha do `pesquisador`, spawn da geração 2 e retomada do contexto), `SIGUSR1`/`SIGUSR2`/`SIGTERM` + `resume` e o fallback por orçamento esgotado, com `Ractor.count` voltando a 1 ao final. Achados e limitações (API experimental, `sqlite3 >= 2.12`, ausência de `Ractor#raise`/`kill` → interrupção só após o retorno da chamada em voo, constantes deep-shareable, `UnicodeNormalize` não-shareable) estão em [`docs/RACTOR_EXPERIMENT.md`](docs/RACTOR_EXPERIMENT.md). O runtime de threads continua sendo o padrão.

---

## Limitações e decisões de design

- **Projeto para estudos e provas de conceito.** O objetivo é aprender e demonstrar os mecanismos (atores, supervisão, checkpoints, sinais, Ractor, capacidades), não competir com runtimes de produção. As decisões abaixo refletem esse escopo didático.
- **Atores são threads, não processos SO por ator.** Cada ator tem mailbox e ciclo de vida próprios, mas todos vivem no processo Ruby do `Runtime`. `SIGKILL`/`SIGTERM`/`SIGUSR1`/`SIGUSR2` agem no processo SO; `SIGUSR1`/`SIGUSR2` são roteados pelo runtime para derrubar os atores correspondentes. Não é possível dar `kill -9` em um subagente individual sem matar o processo inteiro (use `SIGUSR1` ou mate o processo e faça `resume`).
- **Um runtime ativo por banco.** Não há lock distribuído/lease no SQLite. Dois processos fazendo `resume` no mesmo banco ao mesmo tempo podem executar o mesmo run em duplicidade. O modelo assume um supervisor de processo (CLI) por arquivo de estado.
- **LLM em voo é at-least-once.** Se o processo morrer durante a chamada ao provedor antes do commit da resposta, a chamada é repetida na retomada. Passos já commitados não são repetidos. As ferramentas atuais (`note`, `finish`, `delegate`) são idempotentes/lógicas; se você adicionar ferramentas com efeito externo (cobrança, e-mail etc.), use idempotency keys/outbox próprios.
- **`resume` não consome orçamento de reinício.** Um crash do processo SO não incrementa `restart_count`; apenas gerações. Já `SIGUSR1`/`SIGUSR2` e exceções consomem o orçamento configurado, para que um loop de falhas não fique mascarado por reinícios infinitos.
- **Provedor real não é testado com chave paga na suíte.** O caminho HTTP é validado contra um stub OpenAI-compatible local; modelos precisam suportar function calling. Não há provedor nativo Anthropic (use um gateway OpenAI-compatible, se necessário).
- **SQLite não é criptografado.** A chave da API não é gravada, mas mensagens e resultados ficam em texto no arquivo `.db`; proteja as permissões do arquivo. O diretório `.gitignore` ignora `*.db`, `*.db-wal`, `*.db-shm`.
- **Escopo deliberadamente pequeno.** É um mini orquestrador para estudar execução durável com Actor Model/OTP-like em Ruby — não um runtime distribuído multi-nó. Não há ferramentas arbitrárias (shell/browser) nem UI web.

---

## Referências

- [Erlang/OTP — Design Principles (supervision trees)](https://www.erlang.org/doc/system/design_principles.html)
- [Erlang/OTP — GenServer](https://www.erlang.org/doc/system/gen_server_concepts.html)
- [SQLite — Write-Ahead Logging](https://www.sqlite.org/wal.html)
- [OpenAI — Function calling](https://platform.openai.com/docs/guides/function-calling)

## Licença

MIT — veja [`LICENSE`](LICENSE).
