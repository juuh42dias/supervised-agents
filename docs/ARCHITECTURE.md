# Arquitetura e invariantes

Este documento descreve o modelo de atores, o protocolo de durabilidade, a máquina de estados, o schema SQL (SQLite/PostgreSQL) e o catálogo de eventos do `supervised-agents`. Para visão geral e uso, veja o [README](../README.md). Para PostgreSQL, Rails, idempotência, halt/cancel e housekeeping (inspirados no ajdc), veja [POSTGRES_AND_RAILS.md](POSTGRES_AND_RAILS.md). Para o raciocínio por trás de cada escolha, com diagramas Mermaid e trade-offs, abra o [Caderno de decisões arquiteturais](decisoes-arquiteturais.html).

> **Projeto de estudos e provas de conceito (PoC).** O `supervised-agents` existe para estudar e demonstrar Actor Model, GenServer-like, supervisão, durabilidade e tolerância a falhas em Ruby. Não é um runtime de produção; as escolhas abaixo priorizam clareza, experimentação e provas executáveis.

## 1. Objetivo e não-objetivos

**Natureza do projeto:** projeto de estudos e provas de conceito (PoC), sem compromisso de estabilidade de API ou uso em produção.

**Objetivo:** um mini orquestrador local, didático e executável, que une:

- **Actor Model / GenServer-like**: agentes como atores com mailbox, estado privado, `call`/`cast`, links lógicos via `on_exit` e supervisão hierárquica;
- **execução durável**: o que foi consolidado vira transação no banco (SQLite ou PostgreSQL) antes de continuar; uma nova instância retoma do último checkpoint;
- **tolerância a falhas**: exceções, crashes de ator, crashes do supervisor de topo e sinais Unix (`SIGUSR1`, `SIGUSR2`, `SIGTERM`, `SIGINT`, `SIGHUP`, `SIGKILL`) são tratados com orçamento de reinícios, backoff e retomada de contexto.

**Não-objetivos:** runtime distribuído multi-nó, garantia *exactly-once* de efeitos externos arbitrários, UI web, isolamento de processo SO por ator, consenso ou coordenação entre múltiplos processos escrevendo o mesmo run.

## 2. Componentes

| Componente | Arquivo | Responsabilidade |
| --- | --- | --- |
| `Actor` | `lib/supervised_agents/actor.rb` | Loop de ator: mailbox `Thread::Queue`, `call`/`cast`, `init_actor`, `handle_cast`, `handle_call`, `terminate_actor`, `on_exit`, `interrupt!` |
| `Runtime` | `lib/supervised_agents/runtime.rb` | API pública: `start_run` (com `idempotency_key`/`on_conflict`), `resume`, `halt`, `cancel`, `await`, `cleanup`, `shutdown`; registro de `RunSupervisor`; supervisão de topo; tradução de sinais; validação/normalização de config |
| `RunSupervisor` | `lib/supervised_agents/run_supervisor.rb` | Ator por run que supervisiona o `SupervisorAgent`: crash, orçamento do root, backoff, respawn |
| `SupervisorAgent` | `lib/supervised_agents/supervisor_agent.rb` | Agente LLM supervisor + supervisor de subagentes: loop de planejamento, `delegate`, `finish`, `child_exit`, restart de subagentes, `SIGUSR1` |
| `Subagent` | `lib/supervised_agents/subagent.rb` | Ator de subagente: loop LLM + `note` + `finish`, checkpoints por passo |
| `Store` | `lib/supervised_agents/store.rb`, `store/sqlite_adapter.rb`, `store/postgres_adapter.rb` | Persistência SQLite/PostgreSQL: schema, transações, checkpoints atômicos, eventos, consultas, idempotência, halt/cancel, housekeeping |
| `Database` / `Configuration` | `lib/supervised_agents/database.rb`, `configuration.rb` | Resolve caminho/URL/hash/banco nomeado do ActiveRecord; configuração global do gem |
| Rails | `lib/supervised_agents/railtie.rb`, `rails/*`, `lib/generators/supervised_agents/install/*` | Railtie, generator de migration/initializer, models ActiveRecord (`Run`, `Agent`, `Context`, `Event`) e jobs ActiveJob (`RunJob`, `ResumeJob`, `HousekeepingJob`) |
| `Signals` / `Dispatcher` | `lib/supervised_agents/signals.rb` | Self-pipe de sinais Unix + `Signals::Interrupted` |
| `LLM` / `Mock` / `OpenAI` | `lib/supervised_agents/llm*.rb` | Contrato de provedor, mock determinístico, cliente OpenAI-compatible com function calling |
| `Tools` / `Prompts` | `lib/supervised_agents/tools.rb`, `tools/web_search.rb`, `prompts.rb` | Ferramentas de controle, registro de capacidades (`Tools::Capability`/`Registry`), capacidade embutida `web_search`, normalização de nomes e prompts |
| `CLI` | `lib/supervised_agents/cli.rb` | `demo`, `run`, `resume`, `cancel`, `halt`, `cleanup`, `status`, `inspect`, `version`, `help` |
| `bin/supervised-agents` | `bin/supervised-agents` | Executável de entrada |

### 2.1 Árvore de supervisão

```text
Runtime (processo SO; conexão SQLite própria)
  ├── @runs[run_id] = RunSupervisor (Actor/thread)
  │     └── @supervisor_agent = SupervisorAgent (Actor/thread)
  │           └── @workers[agent_id] = Subagent (Actor/thread)
  └── callbacks on_exit ligam cada filho ao seu supervisor imediato
```

- `SupervisorAgent` e `RunSupervisor` usam `Actor#on_exit` como sinal de término do filho. O callback apenas enfileira `cast({type: :child_exit, actor:, reason:})` no mailbox do pai; o tratamento acontece no loop do pai, serializado com as demais mensagens.
- `Actor#interrupt!(exception)` usa `Thread#raise` na thread do filho. `Actor::Stopped` (shutdown vindo de fora) e `Signals::Interrupted` (sinal Unix) são exceções próprias que herdam de `Exception` para não serem capturadas por `rescue StandardError` acidental; o wrapper do ator captura tudo, registra `exit_reason` e chama `on_exit`.
- `Actor::Stop` é usada internamente quando o próprio ator decide encerrar com `:normal`.
- Ao terminar, `SupervisorAgent` interrompe todos os subagentes vivos (`Actor::Stopped.new(:shutdown)`) e aguarda `join(1s)` antes de fechar sua conexão. `RunSupervisor` faz o mesmo com o `SupervisorAgent`.

### 2.2 Por que threads?

O modelo de atores do BEAM mapeia processos leves para threads do SO; em Ruby, cada ator é uma `Thread` com mailbox própria. Durante `sleep` e I/O de rede (LLM), o GVL é liberado, então subagentes realmente progridem em paralelo. O processo Ruby inteiro é a unidade de crash de SO e retomada via `resume`.

## 3. Fluxos

### 3.1 Execução normal e delegação

```mermaid
sequenceDiagram
    autonumber
    participant CLI as CLI / Runtime
    participant RS as RunSupervisor
    participant SA as SupervisorAgent
    participant P as Subagent pesquisador
    participant DB as Banco

    CLI->>DB: create_run! (run, root, contexto inicial, eventos)
    CLI->>RS: start(fresh=true)
    RS->>SA: spawn SupervisorAgent
    SA->>DB: begin_root_attempt(initial) -> geração 1
    SA->>DB: llm_requested (passo 1)
    SA->>SA: LLM.complete -> delegate(pesquisador), delegate(redator)
    SA->>DB: checkpoint: assistant + pending tool calls (passo 1)
    SA->>DB: find_or_create_subagent! + begin_agent_attempt(initial)
    SA->>P: spawn Subagent
    SA->>DB: checkpoint root waiting
    P->>DB: llm_requested (passo 1)
    P->>P: LLM.complete -> note
    P->>DB: checkpoint: assistant + pending note
    P->>DB: tool_executed note + remove pending (checkpoint)
    P->>DB: llm_requested (passo 2)
    P->>P: LLM.complete -> finish
    P->>DB: checkpoint: assistant + pending finish
    P->>DB: complete_agent! (contexto + status completed + evento)
    P-->>SA: on_exit(:normal)
    SA->>DB: delegate_resolved (mensagem tool + checkpoint)
    Note over SA: com todos os delegates resolvidos,<br/>chama o LLM para consolidar
    SA->>SA: LLM.complete -> finish(answer)
    SA->>DB: complete_run! (contexto root + run completed + evento)
    SA-->>RS: on_exit(:normal)
    RS-->>CLI: on_exit(:normal) -> Runtime remove do registro
```

Observações:

- `note` e `finish` são ferramentas locais: `note` só registra no contexto; `finish` só finaliza. `delegate` cria/reutiliza um subagente por nome e deixa a chamada pendente até o resultado chegar.
- O root pode ter várias chamadas `delegate` na mesma resposta. Todas são processadas em ordem; as que ainda não têm resultado ficam em `contexts.data.pending` e o root vai para `waiting`. Quando um filho termina, o evento `child_exit` reativa `advance`, que resolve as pendências e, quando não sobra nenhuma, chama o LLM novamente.
- Se o LLM devolver texto sem `tool_calls`, o runtime trata como conclusão: `finish` implícito no root e resultado final no subagente.

### 3.2 Falha de subagente (exceção ou `SIGUSR1`)

```mermaid
sequenceDiagram
    autonumber
    participant Sig as Signals / Dispatcher
    participant RT as Runtime
    participant RS as RunSupervisor
    participant SA as SupervisorAgent
    participant P as Subagent (geração 1)
    participant DB as Banco

    alt exceção no subagente
        P-->>SA: on_exit(LLM::Error ou outra exceção)
    else SIGUSR1
        Sig->>RT: handle_os_signal("SIGUSR1")
        RT->>RS: cast interrupt_subagents
        RS->>SA: cast interrupt_subagents
        SA->>DB: signal_received + signal_interrupt
        SA->>P: interrupt!(Signals::Interrupted)
        P-->>SA: on_exit(Signals::Interrupted)
    end
    SA->>DB: lê agente; status não terminal
    SA->>DB: subagent_crashed + schedule_agent_restart!
    Note over SA,DB: restart_count+1, status interrupted,<br/>ou failed se orçamento esgotou
    SA->>SA: agenda timer (backoff exponencial)
    SA->>DB: checkpoint root waiting (se aplicável)
    Note over SA: após o backoff
    SA->>DB: begin_agent_attempt(respawn) -> generation+1, status running
    SA->>P: spawn Subagent (geração 2)
    P->>DB: carrega contexto (passo 1 + nota já commitados)
    P->>DB: llm_requested (passo 2, geração 2)
    P->>P: LLM.complete -> finish
    P->>DB: complete_agent! -> completed
    P-->>SA: on_exit(:normal)
    SA->>DB: delegate_resolved (tool message com result do agente)
    SA->>SA: LLM.complete -> finish(answer)
    SA->>DB: complete_run!
```

Se o orçamento (`restart_count >= max_restarts`) acabou, `schedule_agent_restart!` marca o agente como `failed`, grava `subagent_failed` e o `SupervisorAgent` transforma isso em resultado de ferramenta `{"ok":false,"error":...}`. O root continua o loop e pode concluir com fallback (`MOCK` cenário `always_fail`).

Se o subagente já estava terminal no banco quando o `child_exit` chegou (por exemplo, commitou `completed` e morreu logo em seguida por um sinal), o supervisor **não** reinicia: apenas resolve o `delegate` com o resultado persistido. Por isso um sinal durante a janela de conclusão não gera trabalho duplicado nem reinício desnecessário.

### 3.3 Crash do `SupervisorAgent` (`SIGUSR2` ou exceção)

```mermaid
sequenceDiagram
    autonumber
    participant Sig as Signals / Dispatcher
    participant RT as Runtime
    participant RS as RunSupervisor
    participant SA as SupervisorAgent (geração 1)
    participant DB as Banco

    Sig->>RT: SIGUSR2
    RT->>RS: cast interrupt_supervisor
    RS->>DB: signal_received (target supervisor)
    RS->>SA: interrupt!(Signals::Interrupted)
    SA->>SA: terminate: interrompe subagentes vivos (Stopped :shutdown)
    SA-->>RS: on_exit(Interrupted)
    RS->>DB: supervisor_crashed + schedule_supervisor_restart!
    Note over RS,DB: restart_count do root +1, status interrupted,<br/>ou failed + run failed se orçamento esgotou
    RS->>RS: agenda timer (backoff)
    Note over RS: após o backoff
    RS->>SA: spawn SupervisorAgent (fresh=false)
    SA->>DB: begin_root_attempt(respawn) -> root geração 2
    SA->>DB: recarrega contexto root (pending delegates) e step
    SA->>DB: ensure_subagent_worker -> begin_agent_attempt(respawn)
    SA->>SA: spawn subagentes a partir dos checkpoints
    Note over SA: o fluxo normal continua do ponto pendente
```

O mesmo tratamento vale para qualquer exceção não capturada no `SupervisorAgent` (por exemplo, `LLM::Error` no root). Um `SIGUSR2` interrompe o root e, por consequência, os subagentes vivos; o novo root recarrega `contexts.data.pending` e recria os subagentes ativos a partir do último checkpoint.

### 3.4 Crash do `RunSupervisor` (supervisão de topo)

Se o `RunSupervisor` morrer (exceção ou `interrupt!` de teste), sua thread executa `terminate_actor`, que interrompe o `SupervisorAgent` com `Stopped :shutdown`; o `SupervisorAgent`, por sua vez, interrompe os subagentes. Em seguida `Runtime#handle_run_supervisor_exit(run_id, actor, reason)`:

1. remove o ator do registro (somente se ainda for o atual);
2. se o run não está terminal e o runtime não está em shutdown, incrementa a tentativa de topo em memória;
3. grava `run_supervisor_crashed` e, se `tentativa <= max_restarts`, `run_supervisor_restart_scheduled` e agenda um timer com backoff;
4. o timer cria um novo `RunSupervisor(fresh: false)`;
5. se o orçamento de topo acabou, chama `Store#fail_run_system!`: run e agentes ativos viram `failed`, com eventos `run_failed` (`source="runtime_supervisor"`).

`fresh: false` faz o novo `RunSupervisor` criar um `SupervisorAgent` que chama `begin_root_attempt!(mode: "respawn")` e retoma tudo do SQLite.

### 3.5 `SIGTERM`/`SIGINT`/`SIGHUP` e `resume`

```mermaid
sequenceDiagram
    autonumber
    participant Sig as Signals / Dispatcher
    participant RT as Runtime
    participant DB as Banco
    participant CLI as CLI
    participant RS as RunSupervisor
    participant SA as SupervisorAgent

    Sig->>RT: graceful_shutdown!("SIGTERM")
    RT->>DB: interrupt_active_runs! (runs/agentes ativos -> interrupted + shutdown_requested)
    RT->>RT: @shutdown_signal = "SIGTERM"
    CLI->>RT: await retorna run interrupted
    CLI->>RS: shutdown! (Stopped :shutdown)
    RS->>SA: Stopped :shutdown
    SA->>SA: interrompe subagentes e fecha store
    CLI-->>CLI: imprime instrução de resume e sai com código 0
    Note over CLI,DB: depois, em outro processo
    CLI->>RT: novo Runtime + resume(run_id)
    RT->>DB: reopen_run! (running + run_resumed)
    RT->>RS: novo RunSupervisor(fresh=false)
    RS->>SA: novo SupervisorAgent
    SA->>DB: begin_root_attempt(respawn) + contexto/pending
    Note over SA,DB: subagentes ativos sem worker são recriados do checkpoint
```

`SIGKILL` não executa nada disso: o processo morre e o SQLite permanece com `runs.status = 'running'` e agentes ativos (`running`/`waiting`). O próximo `resume` lista runs em `running` ou `interrupted`, chama `reopen_run!` e segue o mesmo fluxo. O WAL garante que somente transações completas sejam visíveis após a recuperação automática do SQLite.

### 3.6 `resume` e gerações

| Situação | Status no banco antes do resume | Root | Subagente | `restart_count` |
| --- | --- | --- | --- | --- |
| `SIGTERM`/`SIGINT`/`SIGHUP` | run/agentes `interrupted` | `respawn` (geração +1) | `respawn` (geração +1) | não muda |
| `SIGKILL`/queda do processo | run `running`, agentes `running`/`waiting` | `respawn` (geração +1) | `respawn` (geração +1) | não muda |
| Crash do `RunSupervisor` | run `running` | `respawn` (geração +1) | `respawn` (geração +1) | não muda |
| Crash do `SupervisorAgent` | run `running`, root `interrupted` | `respawn` (geração +1) | `respawn` (geração +1) | root +1 |
| Crash do `Subagent` / `SIGUSR1` | run `running`, subagente `interrupted` | não muda | `respawn` (geração +1) | subagente +1 |

`resume` também funciona para runs que já estão `running` no banco (caso do `SIGKILL`) e para runs `halted` (pausa explícita via `Runtime#halt`/`CLI halt`). Runs terminais (`completed`/`failed`/`cancelled`) são ignorados.

## 4. Invariantes de durabilidade

1. **Contexto e status juntos.** `contexts` e o status do agente são atualizados na mesma transação (`checkpoint_agent!`, `complete_agent!`, `fail_agent!`, `complete_run!`, `fail_run!`).
2. **Resposta antes do efeito.** A mensagem `assistant` com `tool_calls` e a lista `pending` são commitadas antes de qualquer ferramenta ser executada. Um crash depois do commit não repete a chamada ao LLM; um crash antes repete apenas a chamada em voo.
3. **Ferramentas são idempotentes por passo.** Cada ferramenta remove sua entrada de `pending` e grava o resultado no contexto na mesma transação. `note` não é refeita se já commitada; `finish` conclui o agente; `delegate` é idempotente por `(run_id, name)`.
4. **Resultado concluído é reutilizável.** Se um subagente já está `completed`/`failed` no banco quando o supervisor processa (ou reprocessa) um `delegate`, o resultado é lido do SQLite; nenhum novo worker é criado.
5. **Estados terminais são imutáveis.** `Store` não reabre runs terminais nem agenda restart de agentes terminais.
6. **Toda escrita pertence a um ator e a uma geração.** Cada thread tem sua própria conexão SQLite. `contexts.generation` registra qual geração escreveu o último checkpoint; `agents.generation` é incrementada antes do spawn de uma nova instância.
7. **Conclusão do run é atômica.** `complete_run!` grava contexto do root + agente root `completed` + run `completed` + `run_completed` em uma transação.
8. **Somente transações committed são visíveis.** `PRAGMA synchronous=FULL` com WAL: um `SIGKILL` pode perder apenas trabalho em voo, nunca uma transação confirmada.

### 4.1 O que é repetido após uma falha?

| Momento da falha | O que acontece na retomada |
| --- | --- |
| Antes de `llm_requested` | Nada foi iniciado; o passo é feito do zero |
| Durante a chamada `LLM.complete` (antes do commit da resposta) | A chamada é repetida na nova geração (custo/latência *at-least-once*) |
| Depois do commit da resposta, antes de processar `pending` | A resposta é lida do contexto; `pending` é executado sem nova chamada ao LLM |
| Depois de `note` commitada, antes do próximo LLM | A nota já está no contexto e não é executada de novo; o próximo LLM é chamado |
| Depois de `subagent_completed`, antes de resolver o `delegate` no root | O root lê o subagente concluído do banco e resolve a ferramenta sem spawnar outro worker |
| Depois de `run_completed` | Run terminal; `resume` ignora |

## 5. Orçamentos, gerações e backoff

```text
delay_ms = min(base_backoff_ms * 2^(tentativa - 1), max_backoff_ms)
```

- **Subagente:** `restart_count` persistido em `agents`. A cada crash/sinal, se `restart_count < max_restarts`, incrementa e agenda; senão marca `failed` e grava `subagent_failed`. `generation = 1 + número de respawns` (o spawn inicial usa geração 1).
- **Agente supervisor (root):** mesmo esquema via `schedule_supervisor_restart!`. Ao esgotar, grava `supervisor_restart_budget_exhausted`, marca root e run como `failed` (e agentes ativos do run como failed).
- **Supervisão de topo (`RunSupervisor`):** tentativas ficam em `Runtime@top_restarts[run_id]` (memória do processo). Ao esgotar, `fail_run_system!` marca o run e os agentes ativos como `failed`.
- **`resume`:** reinicia o contador de topo (novo processo) e não altera `restart_count` dos agentes; apenas gerações e status voltam a `running`.

Configurações relevantes (`runs.config` JSON): `max_restarts` (default 3), `max_steps` (default 12), `base_backoff_ms` (100), `max_backoff_ms` (2000), `llm_timeout_ms` (120000), `latency_ms` (0, mock), `scenario` (`demo`), `provider` (`mock`), `model`, `base_url`, `session_id` (`ses_<24 hex>`, gerado no `start_run`), `capabilities` (lista de nomes de capacidades habilitadas; default `[]`). `api_key` é removida da configuração antes de persistir.

## 6. Máquinas de estado

### Run (`runs.status`)

```text
running ── complete_run! ──▶ completed (terminal)
   │
   ├── fail_run! / fail_run_system! / budget root ──▶ failed (terminal)
   ├── cancel_run! ──▶ cancelled (terminal)
   ├── halt_run! ──▶ halted ── reopen_run! (resume) ──▶ running
   └── interrupt_active_runs! ──▶ interrupted ── reopen_run! ──▶ running
```

Runs não-terminais (`running`, `interrupted`, `halted`) formam os *live runs*: apenas eles ocupam uma `idempotency_key` (índice único parcial). `halt` e `cancel` são cooperativos: os atores checam o status do run antes/depois da chamada de LLM e em cada checkpoint; um run `halted`/`cancelled` faz o ator encerrar com `:normal` sem gerar `crashed`/restart.

### Agente (`agents.status`)

```text
pending ── begin_*_attempt(initial) ──▶ running ──▶ waiting (root com delegates pendentes)
                                          ▲             │
                                          └─────────────┘
                                          │
                                          ├── complete_* ──▶ completed (terminal)
                                          └── fail_* ──────▶ failed (terminal)

running / waiting / pending ── schedule_*_restart! ──▶ interrupted ── begin_*_attempt(respawn) ──▶ running
interrupt_active_runs! / halt_run! ──▶ interrupted ── begin_*_attempt(respawn) no resume ──▶ running
qualquer status ativo ── cancel_run! ──▶ cancelled (terminal)
```

- Subagentes não usam `waiting`; o root usa `waiting` quando `contexts.data.pending` tem delegate sem resultado.
- `begin_root_attempt!`/`begin_agent_attempt!(mode: "initial")` não incrementam geração; `mode: "respawn"` incrementam.
- `restart_count` é incrementado no momento em que o restart é **agendado** (e persistido), não no spawn; assim o orçamento sobrevive a um crash durante o backoff.

## 7. Pipeline de sinais Unix

```text
SIGUSR1/2/TERM/INT/HUP
   │  (Signal.trap — só write_nonblock em @write_io)
   ▼
self-pipe ──▶ thread "signals" ──▶ Runtime#handle_os_signal(signal)
                                      ├── SIGUSR1 → interrupt_subagents
                                      ├── SIGUSR2 → interrupt_supervisors
                                      └── SIGTERM/INT/HUP → graceful_shutdown!
```

- `Signal.trap` roda em contexto restrito; por isso só escreve no pipe. A thread leitora executa código Ruby normal (SQLite, casts, etc.).
- `Signals.install!` é chamado pelo CLI nos comandos que iniciam atores (`run`, `resume`, `demo`). A biblioteca não instala traps automaticamente; use `Signals.install!(runtime)` se quiser o comportamento embutido.
- O dispatcher de sinais não usa o `Runtime#shutdown` diretamente: em `SIGUSR1`/`SIGUSR2` ele apenas enfileira casts nos `RunSupervisor`s; em `SIGTERM`/`SIGINT`/`SIGHUP` ele grava o estado `interrupted` no SQLite e marca `@shutdown_signal`; o `CLI` vê o flag em `await`, sai do loop e chama `runtime.shutdown` no `ensure`, encerrando os atores e saindo com código 0.
- `Runtime#shutdown` marca `@stopped = true`: timers de restart de topo pendentes não revive o run depois do shutdown.

## 8. Persistência

### 8.1 Conexões e transações

- `Database.resolve` aceita caminho/URL SQLite, URL PostgreSQL, hash estilo ActiveRecord ou símbolo de banco nomeado; `Store.new(database)` escolhe o adapter (`SQLiteAdapter` ou `PostgresAdapter`). Detalhes em [POSTGRES_AND_RAILS.md](POSTGRES_AND_RAILS.md).
- **SQLite:** `SQLiteAdapter` abre uma `SQLite3::Database` exclusiva da thread que a criou (`results_as_hash: true`), com `busy_timeout = 10_000`, `journal_mode = WAL`, `synchronous = FULL`, `foreign_keys = ON`. `write_tx` executa `BEGIN IMMEDIATE`, o bloco, `COMMIT`; em `SQLite3::BusyException`, faz rollback e retenta com backoff curto.
- **PostgreSQL:** `PostgresAdapter` (gem `pg`) abre uma conexão por Store/ator. `write_tx` executa `BEGIN`/`COMMIT` e retenta a transação inteira em `deadlock_detected`/`serialization_failure`; leituras dentro de `write_tx` usam `SELECT ... FOR UPDATE` (`row_lock`). Violações de unicidade viram `Store::Conflict` (usado para tratar corridas de idempotência e `find_or_create_subagent!`).
- `Runtime`, cada `RunSupervisor`, cada `SupervisorAgent` e cada `Subagent` têm sua própria instância de `Store`. Nenhuma conexão é compartilhada entre threads.
- `:memory:` é rejeitado explicitamente porque cada ator teria um banco isolado.
- Em Rails, `SupervisedAgents.config` resolve o banco primário ou um banco separado via `connects_to` (o mesmo usado pelos models ActiveRecord), e `auto_migrate` pode ser desligado para que as migrations sejam a fonte da verdade.

### 8.2 Schema

```sql
CREATE TABLE IF NOT EXISTS supervised_agents_runs (
  id TEXT PRIMARY KEY,
  goal TEXT NOT NULL,
  status TEXT NOT NULL,
  result TEXT,
  error TEXT,
  config TEXT NOT NULL DEFAULT '{}',
  idempotency_key TEXT,
  halt_reason TEXT,
  created_at TEXT NOT NULL,
  updated_at TEXT NOT NULL,
  completed_at TEXT
);
CREATE INDEX IF NOT EXISTS idx_supervised_agents_runs_status ON supervised_agents_runs(status);
CREATE UNIQUE INDEX IF NOT EXISTS idx_supervised_agents_runs_idempotency_live
  ON supervised_agents_runs(idempotency_key)
  WHERE idempotency_key IS NOT NULL AND status IN ('running', 'interrupted', 'halted');

CREATE TABLE IF NOT EXISTS supervised_agents_agents (
  id TEXT PRIMARY KEY,
  run_id TEXT NOT NULL REFERENCES supervised_agents_runs(id) ON DELETE CASCADE,
  parent_id TEXT REFERENCES supervised_agents_agents(id) ON DELETE SET NULL,
  name TEXT NOT NULL,
  role TEXT NOT NULL,
  task TEXT,
  status TEXT NOT NULL,
  result TEXT,
  error TEXT,
  generation INTEGER NOT NULL DEFAULT 1,
  restart_count INTEGER NOT NULL DEFAULT 0,
  created_at TEXT NOT NULL,
  updated_at TEXT NOT NULL,
  UNIQUE(run_id, name)
);
CREATE INDEX IF NOT EXISTS idx_supervised_agents_agents_run ON supervised_agents_agents(run_id);

CREATE TABLE IF NOT EXISTS supervised_agents_contexts (
  agent_id TEXT PRIMARY KEY REFERENCES supervised_agents_agents(id) ON DELETE CASCADE,
  step INTEGER NOT NULL DEFAULT 0,
  generation INTEGER NOT NULL DEFAULT 1,
  data TEXT NOT NULL,
  updated_at TEXT NOT NULL
);

CREATE TABLE IF NOT EXISTS supervised_agents_events (
  id INTEGER PRIMARY KEY AUTOINCREMENT, -- BIGSERIAL PRIMARY KEY no PostgreSQL
  run_id TEXT NOT NULL REFERENCES supervised_agents_runs(id) ON DELETE CASCADE,
  agent_id TEXT,
  type TEXT NOT NULL,
  payload TEXT NOT NULL DEFAULT '{}',
  created_at TEXT NOT NULL
);
CREATE INDEX IF NOT EXISTS idx_supervised_agents_events_run ON supervised_agents_events(run_id, id);
```

`contexts.data` tem o formato:

```json
{
  "messages": [
    { "role": "system", "content": "..." },
    { "role": "user", "content": "..." },
    {
      "role": "assistant",
      "content": "",
      "tool_calls": [
        { "id": "call_...", "name": "delegate", "arguments": { "name": "pesquisador", "task": "..." } }
      ]
    },
    { "role": "tool", "tool_call_id": "call_...", "name": "delegate", "content": "{\"ok\":true,...}" }
  ],
  "pending": [
    { "id": "call_...", "name": "delegate", "arguments": { "..." : "..." }, "agent_id": "agt_...", "agent_name": "pesquisador" }
  ]
}
```

### 8.3 Catálogo de eventos

| Evento | `agent_id` | Quando |
| --- | --- | --- |
| `run_created` | `nil` | Criação do run |
| `agent_created` | root | Criação do agente supervisor |
| `run_resumed` | `nil` | `resume` reabre um run |
| `shutdown_requested` | `nil` | `interrupt_active_runs!` grava o sinal de parada |
| `run_halted` | `nil` | `halt_run!` pausa o run (payload: `reason`, se houver) |
| `run_cancelled` | `nil` | `cancel_run!` / `on_conflict: :replace` cancela o run (payload: `reason`, se houver) |
| `supervisor_spawned` | root | `begin_root_attempt!` (payload: `generation`, `mode`) |
| `subagent_created` | subagente | `find_or_create_subagent!` cria um novo subagente |
| `subagent_spawned` | subagente | `begin_agent_attempt!` (payload: `generation`, `mode`, `restart_count`) |
| `llm_requested` | agente | Antes de `LLM.complete` (payload: `role`, `name`, `step`, `generation`) |
| `llm_responded` | agente | Checkpoint da resposta (payload: `step`, `generation`, `tool_calls`) |
| `tool_executed` | agente | Ferramenta `note` executada e commitada |
| `capability_executed` | agente | Capacidade registrada executada (payload: `capability`, `ok`, `duration_ms`, `generation`, `step`, `tool`) |
| `tool_rejected` | agente | Ferramenta desconhecida, desabilitada, não permitida ao papel ou com argumentos inválidos |
| `delegate_resolved` | root | Resultado de `delegate` (do banco ou de subagente concluído) virou mensagem `tool` |
| `subagent_completed` | subagente | `complete_agent!` (payload: `generation`, `step`, `result`) |
| `subagent_failed` | subagente | `fail_agent!` ou orçamento esgotado em `schedule_agent_restart!` |
| `subagent_crashed` | subagente | `child_exit` anormal com agente ainda ativo |
| `subagent_restart_scheduled` | subagente | Restart permitido pelo orçamento (payload: `attempt`, `max_restarts`, `backoff_ms`, `reason`) |
| `signal_received` | root | Sinal roteado para subagentes (pelo `SupervisorAgent`) ou supervisor (pelo `RunSupervisor`) |
| `signal_interrupt` | root | `SupervisorAgent` interrompeu um ou mais subagentes (payload: `signal`, `agents`, `count`) |
| `supervisor_crashed` | root | `RunSupervisor` detectou a morte do `SupervisorAgent` |
| `supervisor_restart_scheduled` | root | Restart do root permitido pelo orçamento |
| `supervisor_restart_budget_exhausted` | root | Orçamento do root esgotado; run marcado `failed` |
| `run_supervisor_crashed` | `nil` | Supervisão de topo detectou a morte do `RunSupervisor` |
| `run_supervisor_restart_scheduled` | `nil` | Novo `RunSupervisor` agendado pela supervisão de topo |
| `run_completed` | root | `complete_run!` |
| `run_failed` | root ou `nil` | `fail_run!`, `fail_run_system!` ou orçamento do root esgotado |

Além desses, o `RunJob`/`ResumeJob`/`HousekeepingJob` não criam eventos próprios: usam `run_created`/`run_resumed`/etc. via Runtime/Store.

Os payloads são JSON; a CLI trunca textos longos apenas na impressão da linha do tempo.

## 9. LLM e ferramentas

Contrato `LLM.complete(messages, opts)`:

```ruby
# Retorno
{ "content" => "texto ou string vazia", "tool_calls" => [{ "id" => "...", "name" => "...", "arguments" => { ... } }] }
# Erro: levanta LLM::Error (o ator morre e o supervisor decide o restart)
```

- `Mock` (`"provider" => "mock"`): determinístico, sem rede. Cenários:
  - `demo` / `fault`: `pesquisador` falha no passo 2 da geração 1; ao retomar, usa a nota do contexto para concluir;
  - `always_fail`: todo subagente falha em toda geração (testa orçamento + fallback);
  - `fast` / `slow` / outros: sem falhas simuladas; `latency_ms` controla o `sleep` por chamada.
- `OpenAI` (`"provider" => "openai"`): `POST {base_url}/chat/completions` com `Authorization: Bearer $OPENAI_API_KEY` (se a chave existir), `User-Agent: supervised-agents/<versão>`, `x-opencode-session: <session_id>` (quando houver `session_id`/`OPENCODE_SESSION_ID`), `tools` no formato function calling e mensagens convertidas de/para o formato interno. O gateway OpenCode Go (`https://opencode.ai/inference/go/openai/v1`) exige `x-opencode-session`; o `session_id` é gerado uma vez por run e persistido em `runs.config`, permanecendo estável entre resumes. `arguments` JSON inválido vira `{"__raw": "..."}` e é rejeitado pela validação de ferramenta, virando `tool_rejected` e dando chance ao modelo de corrigir.
- O `OpenAI` não persiste a chave; `Runtime#normalize_config` remove `api_key` antes de gravar `runs.config`. A validação de `start_run` exige `OPENAI_API_KEY` apenas quando o host é `api.openai.com`.

Schemas em `Tools.schemas_for(role, capabilities: ...)`:

| Papel | Ferramentas de controle | Capacidades (se habilitadas e permitidas ao papel) |
| --- | --- | --- |
| `supervisor` | `delegate(name: string, task: string)`, `finish(answer: string)` | ex.: `web_search(query, max_results)` |
| `subagent` | `note(note: string)`, `finish(result: string)` | ex.: `web_search(query, max_results)` |

### 9.1 Capacidades registráveis

`Tools::Capability` encapsula nome, descrição, JSON Schema, papéis (`roles: [:supervisor, :subagent]`, `[:subagent]`, `[:supervisor]`) e um handler `(arguments, context) -> Hash`. `Tools::Registry` mantém o registro global thread-safe (`Tools.register`, `Tools.unregister`, `Tools.capability`, `Tools.capabilities`). O runtime valida os nomes em `normalize_config` (desconhecido → `ArgumentError`), persiste-os em `runs.config["capabilities"]` e os propaga via `opts["capabilities"]` ao provedor; `Tools.openai_tools(role, capabilities:)` adiciona somente as capacidades habilitadas e permitidas àquele papel.

Quando o modelo chama uma capacidade, `SupervisorAgent#process_capability` ou `Subagent#execute_capability` usa `Tools.invoke_capability(name, arguments, role:, enabled:, context:)`. O `context` entregue ao handler contém `run_id`, `agent_id`, `agent_name`, `role`, `generation`, `step`, `config` e `store`. O resultado (`Hash` JSON-serializável; `{"ok"=>false,"error"=>...}` em exceção/resultado inválido) vira mensagem `tool` e é commitado com `capability_executed` (`capability`, `ok`, `duration_ms`). Capacidade não habilitada ou de outro papel vira `tool_rejected`. Como a capability roda antes do checkpoint da mensagem `tool`, a execução é *at-least-once* em caso de crash nessa janela; efeitos externos devem usar idempotência/outbox.

Capacidade embutida `web_search` (`tools/web_search.rb`): GET no DuckDuckGo HTML (fallback para `lite`), parsing de título/URL/snippet, decodificação de redirect `uddg` e entidades HTML, `max_results` 1–10. `SUPERVISED_AGENTS_SEARCH_ENDPOINT` substitui o endpoint (usado nos testes com stub HTTP local). O experimento Ractor não suporta capacidades ainda — `RactorExperiment::Runtime` rejeita `capabilities` não vazias.

Nomes de subagentes são normalizados (`Tools.normalize_name`): minúsculas, ASCII, espaços/não-alfanuméricos viram `_`, limite de 32 caracteres, regex `[a-z0-9][a-z0-9_-]{0,31}`. Isso permite reutilizar o mesmo nome de forma idempotente e evita colisões/entradas estranhas no SQLite.

## 10. Concorrência e encerramento

- `Actor#actor_loop` processa `:cast`/`:call` sequencialmente. `call` usa uma fila de resposta; se a thread morrer durante um `call`, o wrapper responde erro às chamadas pendentes na fila e o chamador recebe `RemoteError` (ou `CallTimeout` se o timeout estourar antes).
- `Actor#interrupt!` pode interromper a thread em qualquer ponto Ruby; `terminate_actor` roda em `ensure`. Em `Subagent`/`SupervisorAgent`, o `Store#close` fecha a conexão SQLite; se havia transação aberta, o SQLite faz rollback.
- Segurança no ciclo de vida da thread: se `interrupt!` chega antes de a thread entrar no loop, a exceção fica pendente e é lançada dentro de `run_actor`; se o ator já está finalizando, a interrupção é ignorada. Um wrapper externo (`thread_main`) captura uma eventual exceção assíncrona que caia durante o `ensure` e conclui a finalização de forma idempotente. `Actor#join` não re-lança exceções da thread — a causa fica em `exit_reason` e é entregue via `on_exit`.
- Ordem de encerramento: `Runtime#shutdown` interrompe `RunSupervisor` → `RunSupervisor#terminate_actor` interrompe `SupervisorAgent` e faz `join(1.5s)` → `SupervisorAgent#terminate_actor` interrompe subagentes e faz `join(1.0s)` → fecha stores. Se uma thread não terminar no prazo, `thread.kill` é usado como último recurso.
- Timers de backoff são threads curtas e não são aguardados no shutdown; elas tentam `cast` no ator dono e ignoram `DeadActor`. O flag `@stopped` do `Runtime` impede que timers de topo revivam runs após shutdown.
- `@runs`, `@top_restarts`, `@shutdown_signal` e `@stopped` são protegidos por `@mutex` no `Runtime`. `@workers` e `@restarting` pertencem ao `SupervisorAgent` e só são acessados na thread dele.

## 11. Pontos de extensão

- **Novo provedor:** implemente um módulo com `complete(messages, opts)` e adicione o dispatch em `LLM.complete` e `LLM::PROVIDERS`.
- **Novas ferramentas:** adicione o schema em `Tools`, trate no loop do ator correspondente (`SupervisorAgent#process_tool` ou `Subagent#process_pending`) e persista o resultado via `checkpoint_agent!`. Para ferramentas com efeito externo, adicione idempotency key/outbox própria.
- **Outra política de supervisão:** ajuste `max_restarts`, `base_backoff_ms`, `max_backoff_ms` na configuração do run. Estratégias diferentes (one_for_one, rest_for_one, permanent/transient) podem ser mapeadas nos callbacks `on_exit` de `RunSupervisor`/`SupervisorAgent`.
- **Sinais adicionais:** adicione o nome em `Signals::Dispatcher::SIGNALS`/`SIGNAL_NAMES` e trate em `Runtime#handle_os_signal`.

## 12. Estratégia de testes

- **Unidade de ator** (`test/actor_test.rb`): mailbox, timeout, crash, `on_exit`, `interrupt!`.
- **Store** (`test/store_test.rb`): persistência, schema, transações, orçamento, estados.
- **LLM** (`test/llm_test.rb`, `test/openai_end_to_end_test.rb`): parsing/encoding, HTTP com stub, tools, chamadas reais de rede no runtime com `provider=openai`.
- **Capacidades** (`test/tools_capability_test.rb`): registro/validação, resolução por papel/lista habilitada, schemas, tratamento de erro, `web_search` com stub HTML/lite e fluxo de runtime com `capability_executed`/`tool_rejected`.
- **Runtime/supervisão** (`test/runtime_test.rb`, `test/supervision_test.rb`): demo, fallback, timeout, validações, `resume` in-process, `SIGUSR1`/`SIGUSR2`, crash de `RunSupervisor`, orçamentos.
- **Processo SO real** (`test/integration/os_signals_test.rb`): `Process.spawn` do CLI, `Process.kill` com `USR1`, `USR2`, `TERM`, `KILL`, leitura do SQLite em disco e `resume` em novo processo.
- **CLI** (`test/cli_test.rb`): comandos, JSON, códigos de saída e mensagens de erro.
- **Experimento Ractor** (`test/ractor_experiment_test.rb` + `docs/RACTOR_EXPERIMENT.md`): mesma semântica de supervisão/retomada usando Ractors, `Ractor::Port` e interrupção cooperativa; verificado também `Ractor.count == 1` após shutdown.
- **Prova real com LLM** (`scripts/real_llm_failure_proof.rb` + `docs/PROOFS_REAL_LLM.md`): execução manual com rede/chave contra OpenCode Go, injetando `SIGUSR1`/`SIGUSR2` reais durante chamadas HTTP reais.
