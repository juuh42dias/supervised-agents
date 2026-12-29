# Experimento: atores com Ractor (Ruby 4.0)

Este documento registra o experimento de trocar as threads de ator por **Ractors** no modo agêntico supervisionado. É uma exploração dentro do projeto de estudos e provas de conceito (PoC) `supervised-agents`. O runtime principal (threads + GenServer-like) continua sendo o padrão do projeto; o experimento vive em [`experiments/ractor/`](../experiments/ractor) e é testado em [`test/ractor_experiment_test.rb`](../test/ractor_experiment_test.rb).

## Como rodar

Requer **Ruby 4.0+** (por causa de `Ractor::Port`) e **sqlite3 >= 2.12** (a 2.10 não é Ractor-safe — veja abaixo). Com Bundler:

```bash
bundle exec ruby experiments/ractor/demo.rb
bundle exec ruby experiments/ractor/demo.rb --db tmp/ractor-demo.db
bundle exec ruby -Ilib:test test/ractor_experiment_test.rb
```

A demo executa o mesmo cenário da demo principal (falha simulada do `pesquisador` no passo 2 da geração 1, respawn da geração 2 e retomada pelo contexto no SQLite), mas com **cada ator em um Ractor próprio**:

```text
supervised-agents · experimento Ractor
...
  #012 subagent_crashed               pesquisador  {"generation":1,"reason":"...falha simulada..."}
  #013 subagent_restart_scheduled     pesquisador  {"attempt":1,"max_restarts":3,"backoff_ms":80,...}
  #014 subagent_spawned               pesquisador  {"generation":2,"mode":"respawn","restart_count":1}
  #015 llm_requested                  pesquisador  {"step":2,"generation":2}
  #017 subagent_completed             pesquisador  {"generation":2,"step":2,...}
  ...
  #030 run_completed                  supervisor   {"generation":1,"step":2,...}

Agentes:
  - supervisor [supervisor] status=completed geração=1 reinícios=0 passo=2
  - pesquisador [subagent] status=completed geração=2 reinícios=1 passo=2
  - redator [subagent] status=completed geração=1 reinícios=0 passo=2

Ractors vivos ao final: 1 (1 = apenas o Ractor principal)
```

## Desenho do experimento

```text
Ractor principal (RactorRuntime)
  ├── thread coordenadora + Ractor::Port de notificações (supervisão de topo)
  └── Ractor SupervisorEngine (agente supervisor; Store SQLite próprio)
        ├── Ractor SubagentEngine "pesquisador" (Store SQLite próprio)
        └── Ractor SubagentEngine "redator"     (Store SQLite próprio)
```

- Cada ator é um `Ractor.new` que roda um **engine** (`SupervisorEngine` ou `SubagentEngine`).
- O engine cria sua própria `Ractor::Port` (mailbox) e a entrega ao pai via um handshake `ready` (`Ractor.select(ready, exit_port)` com `Ractor#monitor`).
- O pai envia mensagens para a mailbox do filho; o filho manda `{type: :child_exit, actor_id:, reason:}` para a mailbox do pai ao terminar.
- Dentro de cada Ractor, uma **thread leitora** drena a `Ractor::Port` para uma `Thread::Queue` local (threads dentro do mesmo Ractor compartilham memória). Isso permite que mensagens de interrupção sejam recebidas enquanto o thread principal do Ractor está bloqueado em uma chamada de LLM.
- O engine reutiliza `Store`, `LLM` (`Mock`/`OpenAI`), `Prompts` e `Tools` do runtime principal. O estado do ator e o contexto continuam no SQLite; nenhum objeto mutável de contexto cruza a fronteira entre Ractors.
- **Capacidades (`Tools::Capability`) ainda não são suportadas no experimento Ractor**: o registro global usa `Mutex`/Procs e os engines só executam as ferramentas de controle. `RactorExperiment::Runtime` rejeita `config["capabilities"]` não vazio com `ArgumentError`.
- Em vez de `Actor::Stop`/`Thread#raise`, os engines retornam um **hash de motivo serializável** (`{kind: :normal | :exception | :signal, ...}`) que o wrapper envia ao pai. O coordenador faz o papel de `RunSupervisor`/supervisão de topo e reinicia o Ractor supervisor com backoff quando ele morre.

Arquivos:

| Arquivo | Conteúdo |
| --- | --- |
| `experiments/ractor/lib/ractor_runtime.rb` | `Launcher`, `BaseEngine`, `SubagentEngine`, `SupervisorEngine`, `Runtime` (coordenador) |
| `experiments/ractor/demo.rb` | demo executável com mock |
| `test/ractor_experiment_test.rb` | 6 testes: demo, `SIGUSR1` real, `SIGUSR2` com contexto pré-carregado, crash inesperado do supervisor, `SIGTERM` + `resume`, fallback por orçamento esgotado |

## O que foi observado (API do Ruby 4.0.10)

### 1. SQLite dentro de Ractor

- Com a gem `sqlite3` **2.12.0** (a resolvida pelo Bundler), abrir conexão e executar SQL dentro de Ractors **funciona**, inclusive em Ractors aninhados (SupervisorEngine → SubagentEngine), cada um com sua conexão.
- Com a gem **2.10.2** do ambiente do sistema, a mesma chamada falha com:

  ```text
  SQLite3::Database#open_v2: ractor unsafe method called from not main ractor (Ractor::UnsafeError)
  ```

  Ou seja, o experimento depende de `sqlite3 >= 2.12` (o `Gemfile.lock` do projeto já fixa 2.12.0).

### 2. Constantes precisam ser deep-shareable

- `Store::SCHEMA`, `Runtime::DEFAULT_CONFIG`, `Signals::Dispatcher::SIGNALS`, `LLM::Mock::FAULT_SCENARIOS` etc. já eram shareable (strings congeladas por `frozen_string_literal`, arrays/hashes congelados).
- `Tools::SUPERVISOR_TOOLS` e `Tools::SUBAGENT_TOOLS` não eram: os hashes/arrays internos estavam mutáveis. A correção foi envolvê-los em `Ractor.make_shareable(...)` no carregamento.
- `Tools.normalize_name` usava `String#unicode_normalize(:nfkd)`, que acessa constantes não-shareable de `UnicodeNormalize` e levanta:

  ```text
  Ractor::IsolationError: can not access non-shareable objects in constant UnicodeNormalize::REGEXP_K by non-main ractor.
  ```

  Substituímos a normalização por uma tabela de transliteração de acentos (`ACCENT_FROM`/`ACCENT_TO`) com `String#tr`, que é Ractor-safe (e continua atendendo aos casos português/ASCII do runtime principal, cobertos por `test/llm_test.rb`).

### 3. Isolamento, cópia e Ports

- Blocos de `Ractor.new` não podem capturar variáveis locais do escopo externo; os argumentos precisam ser passados como parâmetros/portas.
- Objetos não-shareable enviados por `Ractor#send`/`Port#send` são **copiados** (deep clone) por padrão; `move: true` move a posse. O experimento envia apenas hashes pequenos/strings/símbolos/portas; o contexto grande fica no SQLite de cada Ractor.
- `Ractor::Port#receive` só pode ser chamado pelo **Ractor criador** da porta. Por isso a mailbox é criada dentro do Ractor filho e enviada ao pai via handshake; o pai só envia mensagens para ela.
- `Ractor#inspect` mostra `running`/`terminated`; `Ractor#monitor(port)` envia `:exited` ou `:aborted` para a porta de monitoramento. O launcher usa `Ractor.select(ready, exit_port)` para não pendurar se o filho morrer antes do boot.

### 4. Interrupção é cooperativa (não há `Ractor#raise`/`kill`)

Na API experimental do Ruby 4.0.10, `Ractor` expõe `send`, `<<`, `close`, `join`, `value`, `monitor`, `unmonitor`, `default_port`, `name` — **não** há `raise`, `kill`, `alive?` nem `take`. `close` só é permitido pelo Ractor criador da porta (`closing port by other ractors is not allowed`).

Consequências no experimento:

- `SIGUSR1`/`SIGUSR2`/shutdown são traduzidos em mensagens `{type: :interrupt, signal: ...}`. A thread leitora do Ractor marca a interrupção como pendente; o engine a verifica em pontos de checkpoint (`check_interrupt!`): antes/depois de `LLM.complete`, antes de `checkpoint_agent!`, `complete_agent!`, `complete_run!`, etc.
- Se o sinal chega durante uma chamada real de LLM, a chamada **não é abortada no meio** (diferente de `Thread#raise` no runtime principal): ela termina, o resultado em voo é descartado por `check_interrupt!` logo após o retorno, o Ractor sai e o pai faz spawn da nova geração a partir do último commit.
- Um `SIGTERM`/shutdown também é cooperativo: o `await` retorna assim que o runtime marca o run como `interrupted`, mas os Ractors só saem após o retorno da chamada em andamento (ou do timeout dela). O `shutdown(grace:)` do experimento espera até `grace` segundos; o CLI principal não usa esse runtime.
- Os testes usam latência simulada de 180 ms; nesse cenário o `SIGUSR1`/`SIGUSR2` leva alguns milissegundos para ser processado e as gerações são reiniciadas corretamente.

### 5. Encerramento limpo de Ractors e threads internas

Um detalhe importante apareceu nos primeiros protótipos: se o corpo do Ractor retorna mas uma thread interna continua bloqueada em `Ractor.receive`/`Port#receive`, o Ractor conta como vivo em `Ractor.count` (observamos `Ractor.count` ficar em 2/3 depois de `:exited`). Além disso, `Port#close` **não acorda** threads bloqueadas em `receive`.

Solução implementada:

1. a leitora para ao receber a mensagem sentinela `:__wakeup__` na mailbox;
2. no `ensure`, o wrapper envia `:__wakeup__`, faz `join` da leitora e só então fecha a porta;
3. o pai faz `join` do Ractor filho ao receber `child_exit` (via `EngineHandle#join_safely`);
4. ao final de cada teste/aplicação, `Ractor.count` volta a `1` (apenas o Ractor principal). O teste `test_demo_em_ractor...` e o `teardown` verificam isso.

### 6. Supervisão e diferenças de eventos

- `SubagentEngine` crashando (exceção ou sinal) é detectado pelo `SupervisorEngine` via `child_exit`, que registra `subagent_crashed`, agenda backoff e faz spawn de nova geração — igual ao runtime de threads.
- O `SupervisorEngine` é o Ractor de topo do run. Quando ele morre, o **coordenador** (thread + `Ractor::Port` no Ractor principal) faz a supervisão de topo: registra `run_supervisor_crashed` / `run_supervisor_restart_scheduled` e reinicia o Ractor supervisor com `fresh: false`. Por isso, no experimento Ractor, um `SIGUSR2` aparece como `run_supervisor_crashed` (com `reason: "Interrupted por sinal SIGUSR2"`), e não como `supervisor_crashed` + `supervisor_restart_scheduled` como no runtime principal (que tem um `RunSupervisor` separado). O root tem `generation` incrementada e `restart_count` preservado.
- O `SIGUSR2` testado com os dois subagentes já concluídos prova que o novo Ractor supervisor relê do SQLite o contexto root com as mensagens `tool` de `delegate` e conclui sem refazer os subagentes.

## Resultados dos testes do experimento

`bundle exec ruby -Ilib:test test/ractor_experiment_test.rb`:

```text
6 runs, 88 assertions, 0 failures, 0 errors, 0 skips
```

Cobertura:

- demo com crash simulado do `pesquisador`: geração 2 conclui, nota do passo 1 executada uma única vez, `Ractor.count == 1` ao final;
- `SIGUSR1` real (`Process.kill("USR1", Process.pid)` com `Signals.install!`): `pesquisador` interrompido, geração 2 spawned, contexto retomado, nota não refeita;
- `SIGUSR2` após os dois subagentes concluírem: supervisor geração 2 retoma o contexto root com os resultados reais, subagentes não são reiniciados, `run_completed`;
- mensagem inválida derruba o Ractor supervisor (`EngineError`): coordenador registra `run_supervisor_crashed` e reinicia; run conclui na geração 2 do root;
- `SIGTERM`: run vira `interrupted`, Ractors encerram, novo `RactorExperiment::Runtime` faz `resume`, gerações 2, notas não refeitas;
- `always_fail` com `max_restarts=1`: orçamento esgota, subagentes `failed` geração 2, supervisor conclui com fallback.

A suíte completa do repositório (threads + integração com SO + Ractor + OpenAI stub + capacidades) passou com **61 testes, 1021 asserções, 0 falhas**.

## Veredito

**O experimento funciona** e mostra que Ractors são viáveis para isolamento de atores em Ruby 4.0: cada ator tem memória isolada, SQLite próprio e paralelismo real sem GVL compartilhado. O modelo de mailbox/supervisão continua o mesmo e a retomada via SQLite funciona igual.

**Por que não virou o backend padrão (ainda):**

1. a API de Ractor é experimental e mudou entre versões (Port, ausência de `take`/`raise`/`kill`, semântica de `close`);
2. **não há interrupção preemptiva**: sinais só são aplicados em checkpoints cooperativos; uma chamada de LLM pendurada (até o timeout de 120 s) atrasa `SIGUSR1`/`SIGUSR2`/shutdown;
3. o ecossistema ainda tem atritos: `sqlite3` só funciona a partir da 2.12, e bibliotecas/constantes com estado não-shareable (como `UnicodeNormalize`) falham dentro de Ractors;
4. o runtime principal com threads já entrega interrupção imediata via `Thread#raise`, API estável e a mesma durabilidade em SQLite, com custo menor de complexidade.

O experimento fica como referência executável e base para revisitar Ractors quando a API amadurecer (por exemplo, com primitivas de interrupção de Ractor ou maior suporte das gems).
