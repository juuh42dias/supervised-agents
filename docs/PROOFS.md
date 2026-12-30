# Provas executáveis

Esta página registra as provas observáveis do `supervised-agents`: o que foi executado, contra quais condições e qual foi o resultado. O projeto é de **estudos e provas de conceito (PoC)**; estas provas existem para demonstrar e ensinar os mecanismos, não para atestar prontidão de produção. Tudo aqui é reproduzível localmente com `bundle exec rake test` ou com os comandos indicados.

## Reprodução

```bash
bundle install
bundle exec rake test
bundle exec bin/supervised-agents demo --latency-ms 0
```

Ambiente da última execução registrada:

- Ruby 4.0.10 (arm64-darwin27), Bundler 4.1.4, macOS
- `sqlite3` 2.12.0 (SQLite 3.54.1)
- Data: 2026-12-27

Saída da suíte completa:

```text
Run options: --seed 19637

# Running:

.............................................................
Finished in 21.674065s, 2.8144 runs/s, 47.1070 assertions/s.

61 runs, 1021 assertions, 0 failures, 0 errors, 0 skips
```

A suíte inclui testes de unidade, um teste do runtime com provedor OpenAI-compatible contra um servidor HTTP stub local e **quatro testes de integração que spawnam o processo SO real do CLI e enviam sinais Unix reais** (`USR1`, `USR2`, `TERM`, `KILL`).

## Prova 1 — demo: falha do subagente, spawn da geração 2 e contexto preservado

Comando:

```bash
bundle exec bin/supervised-agents demo --latency-ms 0
```

Saída real (o caminho do SQLite temporário foi normalizado para `<tmp>`):

```text
supervised-agents demo — Actor Model + GenServer-like + SQLite
Objetivo: Planeje o lançamento de um café gelado para uma cafeteria de bairro.
Cenário: mock/demo (o subagente 'pesquisador' falha de propósito na geração 1)
SQLite: <tmp>/supervised-agents-demo-20261227-64809-93145e/demo.db

run_id=run_9ea2e6078c54
Linha do tempo (30 eventos):
  #001 14:13:22.149  run_created                    -            {"goal":"Planeje o lançamento de um café gelado para uma cafeteria de bairro.","config":{"provider":"mock","scenario":"demo","latency_ms":0,"model":"gpt-4o-mini","base_url":null,"max_rest…
  #002 14:13:22.149  agent_created                  supervisor   {"name":"supervisor","role":"supervisor"}
  #003 14:13:22.151  supervisor_spawned             supervisor   {"name":"supervisor","generation":1,"mode":"initial"}
  #004 14:13:22.151  llm_requested                  supervisor   {"role":"supervisor","name":"supervisor","step":1,"generation":1}
  #005 14:13:22.151  llm_responded                  supervisor   {"role":"supervisor","name":"supervisor","step":1,"generation":1,"tool_calls":["delegate","delegate"]}
  #006 14:13:22.157  subagent_created               pesquisador  {"name":"pesquisador","task":"Investigar 3 ângulos de demanda para café gelado no bairro e registrar uma nota durável."}
  #007 14:13:22.157  subagent_spawned               pesquisador  {"name":"pesquisador","generation":1,"mode":"initial","restart_count":0}
  #008 14:13:22.158  llm_requested                  pesquisador  {"role":"subagent","name":"pesquisador","step":1,"generation":1}
  #009 14:13:22.158  llm_responded                  pesquisador  {"role":"subagent","name":"pesquisador","step":1,"generation":1,"tool_calls":["note"]}
  #010 14:13:22.159  tool_executed                  pesquisador  {"tool":"note","generation":1,"step":1}
  #011 14:13:22.159  llm_requested                  pesquisador  {"role":"subagent","name":"pesquisador","step":2,"generation":1}
  #012 14:13:22.159  subagent_crashed               pesquisador  {"name":"pesquisador","generation":1,"restart_count":0,"reason":"SupervisedAgents::LLM::Error: falha simulada do provedor no subagente 'pesquisador' (geração 1, pass…"}
  #013 14:13:22.159  subagent_restart_scheduled     pesquisador  {"name":"pesquisador","generation":1,"attempt":1,"max_restarts":3,"backoff_ms":100,"reason":"SupervisedAgents::LLM::Error: falha simulada do provedor no subagente 'pesquisador' (geração 1…
  #014 14:13:22.270  subagent_spawned               pesquisador  {"name":"pesquisador","generation":2,"mode":"respawn","restart_count":1}
  #015 14:13:22.271  llm_requested                  pesquisador  {"role":"subagent","name":"pesquisador","step":2,"generation":2}
  #016 14:13:22.271  llm_responded                  pesquisador  {"role":"subagent","name":"pesquisador","step":2,"generation":2,"tool_calls":["finish"]}
  #017 14:13:22.272  subagent_completed             pesquisador  {"name":"pesquisador","generation":2,"step":2,"result":"Relatório do pesquisador (geração 2, contexto retomado): Demanda por café gelado…"}
  #018 14:13:22.272  delegate_resolved              supervisor   {"tool":"delegate","generation":1,"step":1,"subagent":"pesquisador","from_store":true}
  #019 14:13:22.273  subagent_created               redator      {"name":"redator","task":"Esboçar uma oferta e um argumento de venda para o café gelado a partir da pesquisa."}
  #020 14:13:22.273  subagent_spawned               redator      {"name":"redator","generation":1,"mode":"initial","restart_count":0}
  #021 14:13:22.274  llm_requested                  redator      {"role":"subagent","name":"redator","step":1,"generation":1}
  #022 14:13:22.275  llm_responded                  redator      {"role":"subagent","name":"redator","step":1,"generation":1,"tool_calls":["note"]}
  #023 14:13:22.275  tool_executed                  redator      {"tool":"note","generation":1,"step":1}
  #024 14:13:22.275  llm_requested                  redator      {"role":"subagent","name":"redator","step":2,"generation":1}
  #025 14:13:22.276  llm_responded                  redator      {"role":"subagent","name":"redator","step":2,"generation":1,"tool_calls":["finish"]}
  #026 14:13:22.276  subagent_completed             redator      {"name":"redator","generation":1,"step":2,"result":"Texto do redator (geração 1, contexto retomado): Oferta: 'Café gelado da casa + …"}
  #027 14:13:22.276  delegate_resolved              supervisor   {"tool":"delegate","generation":1,"step":1,"subagent":"redator","from_store":true}
  #028 14:13:22.277  llm_requested                  supervisor   {"role":"supervisor","name":"supervisor","step":2,"generation":1}
  #029 14:13:22.277  llm_responded                  supervisor   {"role":"supervisor","name":"supervisor","step":2,"generation":1,"tool_calls":["finish"]}
  #030 14:13:22.277  run_completed                  supervisor   {"generation":1,"step":2,"result":"Plano de lançamento concluído pelo supervisor. pesquisador: Relatório do pesquis…"}

Resultado final:
Plano de lançamento concluído pelo supervisor. pesquisador: Relatório do pesquisador (geração 2, contexto retomado): Demanda por café gelado cresce no verão; público jovem busca opções menos açucaradas; combo com pão de queijo aumenta o ticket médio. [nota preservada em SQLite; passo 1 não foi refeito] | redator: Texto do redator (geração 1, contexto retomado): Oferta: 'Café gelado da casa + pão de queijo'; tom leve, local e direto, com chamada para o fim da tarde. [nota preservada em SQLite; passo 1 não foi refeito]

Subagentes:
  - pesquisador: status=completed geração=2 reinícios=1
  - redator: status=completed geração=1 reinícios=0
```

Verificações automatizadas correspondentes (`test/runtime_test.rb`):

- `llm_requested` do `pesquisador` no passo 1: exatamente 1 vez, geração 1;
- `tool_executed` (`note`) do `pesquisador`: exatamente 1 vez, passo 1, geração 1;
- `llm_requested` passo 2: 1 vez na geração 1 (chamada que falhou) e 1 vez na geração 2 (retomada);
- contexto final do `pesquisador`: `step=2`, `generation=2`, `pending=[]`, uma única chamada `note` e uma chamada `finish` cujo argumento cita a nota preservada;
- `subagent_crashed` 1 vez, `subagent_spawned` com `(geração 1, initial)` e `(geração 2, respawn)`.

## Prova 2 — sinais Unix em processo SO real

Arquivo: `test/integration/os_signals_test.rb`. O teste usa `Process.spawn` para rodar `bin/supervised-agents` como processo separado, acompanha o SQLite em disco e envia sinais via `Process.kill`.

### 2.1 `SIGUSR1` — interrompe subagentes vivos, supervisor faz spawn do checkpoint

Condição: `--scenario slow --latency-ms 300`; o sinal é enviado quando o evento `llm_requested (pesquisador, passo 2, geração 1)` aparece no SQLite (ou seja, a nota do passo 1 já foi commitada e a chamada do passo 2 está em andamento).

Resultado observado:

- processo termina com exit 0;
- `pesquisador`: `status=completed`, `generation=2`, `restart_count=1`;
- `redator`: `status=completed`, `generation=1`, `restart_count=0`;
- `supervisor`: `generation=1`;
- eventos: `signal_received` (`SIGUSR1`, target `subagents`), `signal_interrupt` (`agents=["pesquisador"]`), `subagent_crashed` com `Interrupted por sinal SIGUSR1`, `subagent_restart_scheduled`, `subagent_spawned` geração 2 (`respawn`);
- `tool_executed` do `pesquisador`: **1 vez** (a nota não foi refeita);
- `llm_requested` do `pesquisador`: passo 1 geração 1 = 1; passo 2 geração 1 = 1 (interrompida); passo 2 geração 2 = 1.

### 2.2 `SIGUSR2` — interrompe o supervisor, `RunSupervisor` reinicia root e subagentes

Mesma condição de janela do teste anterior; sinal `USR2`.

Resultado observado:

- processo termina com exit 0;
- `supervisor`: `status=completed`, `generation=2`, `restart_count=1`;
- `pesquisador`: `status=completed`, `generation=2`, `restart_count=0` (interrompido junto com o root e retomado sem consumir orçamento próprio);
- `redator`: `status=completed`, `generation=1`, `restart_count=0`;
- eventos: `signal_received` (`SIGUSR2`, target `supervisor`), `supervisor_crashed`, `supervisor_restart_scheduled`, `supervisor_spawned` (1 initial, 2 respawn), `subagent_spawned` do `pesquisador` (1 initial, 2 respawn);
- `tool_executed` do `pesquisador`: **1 vez**.

### 2.3 `SIGTERM` — shutdown gracioso e `resume` em novo processo

Condição: sinal `TERM` na mesma janela do passo 2 do `pesquisador`.

Resultado observado:

- processo sai com exit 0 e imprime `Execução interrompida por SIGTERM` e a instrução de `resume`;
- no SQLite: run `interrupted`; `supervisor` e `pesquisador` `interrupted`; `shutdown_requested` presente; `pesquisador` ainda na geração 1;
- `resume <run_id> --db ... --json` em um **novo processo** termina com exit 0 e stdout JSON;
- snapshot final: run `completed`, `pesquisador` geração 2 / `restart_count=0`, `supervisor` geração 2 / `restart_count=0`, `redator` geração 1 / `restart_count=0`;
- `tool_executed` do `pesquisador` continua **1**;
- histórico único: `run_resumed` 1 vez, `run_created` 1 vez, `run_completed` 1 vez (o run não foi recriado).

### 2.4 `SIGKILL` — crash abrupto e `resume` no novo processo

Condição: sinal `KILL` na mesma janela do passo 2 do `pesquisador`.

Resultado observado:

- o processo é morto pelo sinal 9 (`status.signaled?`, `termsig == 9`);
- antes do resume, o SQLite contém: run ainda `running`, `pesquisador` `running` na geração 1, `supervisor` geração 1, `tool_executed` do `pesquisador` = 1 (nota commitada);
- `resume <run_id> --db ... --json` em um novo processo termina com exit 0;
- snapshot final: run `completed`, resultado inclui `geração 2` e `nota preservada`; `pesquisador` geração 2 / `restart_count=0`; `supervisor` geração 2 / `restart_count=0`; `redator` geração 1;
- `tool_executed` do `pesquisador` continua **1** — a nota do passo 1 não foi refeita mesmo após morte abrupta do processo;
- `subagent_spawned` do `pesquisador`: `(1, initial)` e `(2, respawn)`; `supervisor_spawned`: `(1, initial)` e `(2, respawn)`; `run_resumed` 1 vez; `run_created` 1 vez; `run_completed` 1 vez.

Reprodução manual de `SIGUSR1`/`SIGTERM`/`SIGKILL`:

```bash
DB=./state.db
bundle exec bin/supervised-agents run "Planejar lançamento" --scenario slow --latency-ms 600 --db "$DB" &
PID=$!
# aguarde ~0.7s (supervisor delega e o pesquisador registra a nota; o passo 2 fica ~600ms em andamento)
kill -USR1 "$PID"     # ou kill -USR2 / kill -TERM / kill -KILL
wait "$PID"; echo "exit=$?"
bundle exec bin/supervised-agents inspect <run_id> --db "$DB"
bundle exec bin/supervised-agents resume --db "$DB"   # necessário após TERM/KILL
```

## Prova 3 — orçamento de reinícios esgotado e fallback

Teste: `RuntimeTest#test_always_fail_esgota_orcamento_dos_subagentes_e_supervisor_conclui_com_fallback` (`--scenario always_fail --max-restarts 2`).

Resultado observado:

- `pesquisador` e `redator`: `status=failed`, `generation=3`, `restart_count=2`, erro com `orçamento de reinícios esgotado`;
- por subagente: 3 `subagent_crashed`, 2 `subagent_restart_scheduled`, 3 `subagent_spawned`, 1 `subagent_failed`, 0 `tool_executed`;
- o run termina `completed` com fallback do supervisor: `"Plano concluído com fallback do supervisor. ... Falhas definitivas: ..."`;
- o supervisor (root) permanece na geração 1, sem crash.

## Prova 4 — supervisão de topo e orçamentos do supervisor

Testes em `test/supervision_test.rb`:

- **Crash do `RunSupervisor`** (interrompido com `RuntimeError` enquanto o `pesquisador` estava no passo 2): o run conclui; root e `pesquisador` vão para geração 2 com `restart_count=0`; `run_supervisor_crashed` 1 vez (`attempt=1`), `run_supervisor_restart_scheduled` 1 vez; a nota continua executada 1 vez.
- **Orçamento de topo esgotado** (`max_restarts=1`, dois crashes do `RunSupervisor`): run termina `failed` com `"orçamento de reinícios do supervisor de execução esgotado ... crash de topo 2"`; `run_supervisor_crashed` com `attempts=[1, 2]`; `run_supervisor_restart_scheduled` 1 vez; `run_failed` com `source=runtime_supervisor`; root `failed` com o mesmo erro.
- **Orçamento do agente supervisor** (`max_restarts=0`, um `SIGUSR2`): run `failed` com `"orçamento de reinícios do supervisor esgotado (max_restarts=0): Interrupted por sinal SIGUSR2"`; root `failed`, geração 1, `restart_count=0`; subagente ativo marcado `failed`; eventos `supervisor_restart_budget_exhausted` e `run_failed`; nenhum `supervisor_spawned` de geração 2.
- **Shutdown com restart de topo agendado**: após interromper o `RunSupervisor` e o callback agendar o restart, `runtime.shutdown` impede que o timer reviva o run; nenhum ator ativo permanece e o banco continua `running` (retomável por `resume`).

## Prova 5 — provedor OpenAI-compatible via HTTP real (stub local)

Teste: `test/openai_end_to_end_test.rb`. Sobe um `TCPServer` local que implementa `POST /v1/chat/completions` com function calling e configurado `provider=openai`, `base_url=http://127.0.0.1:<porta>/v1`, `model=modelo-stub`, `OPENAI_API_KEY=sk-stub-nao-real`.

Resultado observado:

- run `completed` com `"Resposta via OpenAI-compatible"`, `"Resultado OpenAI de pesquisador"` e `"Resultado OpenAI de redator"`;
- exatamente **6 requisições HTTP**: 2 do supervisor (tools `delegate`, `finish`) e 4 dos subagentes (tools `note`, `finish`);
- todas com `POST /v1/chat/completions`, header `Authorization: Bearer sk-stub-nao-real` e `model=modelo-stub`;
- a segunda chamada do supervisor recebe mensagens `role="tool"` com `tool_call_id` `call_sup_delegate_pesquisador` e `call_sup_delegate_redator`;
- subagentes concluem na geração 1, sem crashes.

Além disso, `test/llm_test.rb` cobre encoding de mensagens, decoding de respostas, argumentos JSON inválidos e erro HTTP 500 → `LLM::Error` usando o mesmo tipo de stub.

## Prova 6 — persistência e atomicidade no Store

Testes em `test/store_test.rb` (`8 runs, 112 assertions` no arquivo):

- `PRAGMA journal_mode` do arquivo é `wal`; dados persistem após fechar e reabrir a conexão;
- `find_or_create_subagent!` é idempotente por `(run_id, name)` e preserva a tarefa original;
- `checkpoint_agent!` atualiza `contexts` (passo, geração, JSON) e `agents` (status/erro/resultado) na mesma transação;
- `schedule_agent_restart!` incrementa `restart_count`, grava `subagent_restart_scheduled` e, ao esgotar, marca `failed` com `subagent_failed`;
- `complete_agent!` e `complete_run!` gravam contexto + status + evento;
- `interrupt_active_runs!` só afeta runs ativos (não toca runs concluídos), grava `shutdown_requested` e `reopen_run!` reabre apenas runs não terminais;
- `fail_run_system!` marca run e agentes ativos como `failed` e registra `run_failed` com `source="runtime_supervisor"`;
- `reset!` limpa as tabelas para testes.

## Prova 7 — capacidades registráveis (`Tools::Capability`)

Arquivo: `test/tools_capability_test.rb` (`7 runs, 133 assertions`). Cobre:

- registro de capabilities com nome/descrição/JSON Schema/papéis/handler e rejeição de nome reservado (`delegate`, `finish`, `note`), inválido ou duplicado;
- resolução por papel (`supervisor`/`subagent`) e por lista `capabilities` do run; schemas injetados apenas no papel permitido;
- handler que levanta exceção ou devolve valor não serializável em JSON vira `{"ok":false,"error":...}` sem derrubar o ator;
- `web_search` contra stub HTTP local: parsing do HTML (títulos com `<b>`, entidades, redirect `uddg`), limite `max_results`, formato `lite` como fallback, HTTP 500 e busca sem resultados;
- runtime com `scenario=capability`: executa a capability no subagente, persiste `capability_executed` (`ok`, `duration_ms`, `generation`, `step`) e a mensagem `tool` no contexto; capability de outro papel gera `tool_rejected`; nome desconhecido em `config["capabilities"]` falha antes de criar o run.

Validação ao vivo com LLM real (`glm-5.3-flash` via OpenCode Go, `--capability web_search`, run `run_dfe1d801928d`): o supervisor chamou `web_search` diretamente (`capability_executed ok=true duration_ms=627.1`), recebeu resultados reais do DuckDuckGo e respondeu com 3 títulos, URLs e resumos (ex.: `laptopfriendly.com/pt/brazil/curitiba/cafes`). Em outro run sem cidade informada (`run_5d9bff0b714e`), o supervisor preferiu perguntar a cidade antes de listar lugares (5 eventos, sem chamada de ferramenta). A busca ao vivo é *best-effort*; a suíte usa stub local para não depender de rede.

## Prova 8 — PostgreSQL, Rails e recursos inspirados no ajdc (0.2.0)

As seções anteriores registram a execução da versão 0.1.0 (somente SQLite). Na 0.2.0, o schema passou a usar tabelas `supervised_agents_*` e foram adicionados PostgreSQL, Rails, idempotência, halt/cancel e housekeeping.

Ambiente: Ruby 4.0.10, PostgreSQL 17.12 local (`postgresql:///supervised_agents_test`), Rails 8.1.4.1.

```bash
bundle exec rake test
SUPERVISED_AGENTS_TEST_DATABASE_URL=postgresql:///supervised_agents_test bundle exec rake test
```

Resultados observados:

```text
# SQLite + Rails (primary/separate SQLite)
76 runs, 1223 assertions, 0 failures, 0 errors, 1 skips

# PostgreSQL + Rails (primary/separate SQLite/separate PostgreSQL)
76 runs, 1137 assertions, 0 failures, 0 errors, 7 skips
```

- `test/database_test.rb` (6 testes): resolução de caminho/URL SQLite, URL PostgreSQL (host/porta/usuário/senha/sslmode/application_name, senha ausente do `to_s`), hash ActiveRecord, adapter/URL inválidos, configuração global e `Runtime.new(database:)`.
- `test/store_test.rb` e `test/runtime_test.rb`: idempotência (`:skip`/`:reject`/`:replace`), índice único parcial entre runs não-terminais, `halt_run!`/`reopen_run!`/`cancel_run!`/`cleanup_terminal_runs!` com cascata, cancelamento cooperativo externo e retomada de run pausado sem refazer a nota já commitada.
- `test/cli_test.rb`: `--db sqlite://`, `--idempotency-key`/`--on-conflict`, `halt`, `cancel`, `cleanup`.
- `test/integration/os_signals_test.rb` e demais testes de runtime rodam contra PostgreSQL quando a env de teste está definida (incluindo sinais Unix reais e crash/retomada).
- `test/rails_integration_test.rb`: em processos separados, uma app Rails mínima executa `Rails::Generators.invoke("supervised_agents:install")`, roda a migration e exercita `SupervisedAgents.runtime`, `Run`/`Agent`/`Context`/`Event` (scopes, associações, serialização), `RunJob`, `ResumeJob`, `HousekeepingJob` e `Run#halt!`/`cancel!`/`resume!` em três modos: banco primário SQLite, banco separado SQLite via `connects_to` e banco separado PostgreSQL via `connects_to`.
- Skips no modo PostgreSQL: `test_sqlite_usa_wal_e_foreign_keys` (PRAGMA/WAL é específico do SQLite) e os 6 testes de `test/ractor_experiment_test.rb` (experimento Ractor é SQLite-only). No modo SQLite, o skip é o teste Rails + PostgreSQL separado (precisa de `SUPERVISED_AGENTS_TEST_DATABASE_URL`).

Detalhes de uso, schema, decisões e limitações novos estão em [`docs/POSTGRES_AND_RAILS.md`](POSTGRES_AND_RAILS.md).

## Limitações das provas

- A demo e os testes de integração usam o provedor `mock` com latência simulada; o provedor OpenAI-compatible é provado contra um stub HTTP local, não contra uma API paga real.
- O `SIGKILL` é enviado ao processo Ruby do CLI; não há teste de queda de energia/kernel, mas o caminho de recuperação é o mesmo (WAL + `resume`).
- Os testes de integração dependem de sinais POSIX e de `Process.spawn`; foram executados em macOS. O código usa apenas APIs POSIX suportadas em Linux (`SIGUSR1`, `SIGUSR2`, `SIGTERM`, `SIGKILL`, `SIGHUP`, `SIGINT`).
- O tempo total da suíte pode variar conforme a máquina (as execuções de 0.1.0 levaram ~21,7 s; as de 0.2.0 com Rails/PostgreSQL levaram ~32–35 s, incluindo os testes de integração com latência e o experimento com Ractor).
- O experimento com Ractor tem provas próprias em [`docs/RACTOR_EXPERIMENT.md`](RACTOR_EXPERIMENT.md).
- A prova com LLM real (rede + chave `OPENCODE_API_KEY_SELF_AGENT` via OpenCode Go) está em [`docs/PROOFS_REAL_LLM.md`](PROOFS_REAL_LLM.md) e não faz parte da suíte automatizada.
