# PostgreSQL, Rails e funcionalidades inspiradas no ajdc

A versão 0.2.0 adiciona três frentes ao `supervised-agents`, mantendo o runtime de atores e o protocolo de checkpoints:

1. **PostgreSQL como banco alternativo ao SQLite** (mesmo contrato de `Store`, mesma semântica de durabilidade).
2. **Integração com Rails**: Railtie + `config.supervised_agents`, generator de instalação/migration/initializer, models ActiveRecord e jobs ActiveJob.
3. **Funcionalidades inspiradas no [palkan/ajdc](https://github.com/palkan/ajdc)**: idempotência de runs (`on_conflict: :skip/:reject/:replace`), pausa/retomada (`halt`/`resume`), cancelamento cooperativo, retenção/housekeeping de runs terminais e scopes de consulta nos models.

> Continua sendo um projeto de estudos/PoC. O objetivo é experimentar os mecanismos com clareza; não há lock distribuído nem garantia *exactly-once* de efeitos externos.

---

## 1. Bancos de dados: SQLite e PostgreSQL

### Resolução do banco (`SupervisedAgents::Database`)

`Store`, `Runtime` e a CLI aceitam as mesmas formas de banco:

| Forma | Exemplo | Resultado |
| --- | --- | --- |
| Caminho de arquivo | `state.db`, `./tmp/state.db` | SQLite (caminho expandido relativo ao diretório atual; em Rails, relativo a `Rails.root`) |
| URL SQLite | `sqlite:///tmp/state.db`, `sqlite3:storage/test.sqlite3` | SQLite |
| URL PostgreSQL | `postgres://user:pass@host:5432/db?sslmode=require` | PostgreSQL (via gem `pg`) |
| Hash estilo ActiveRecord | `{ adapter: "postgresql", host: ..., database: ..., username: ..., password: ... }` | SQLite ou PostgreSQL |
| Símbolo/objeto do ActiveRecord | `:primary`, `:agents` (ou `db_config`) | Resolve em `config/database.yml` (em Rails) |
| Objeto `SupervisedAgents::Database` | `Database.resolve(url)` | Reutilizado |

`Database#to_s`/`label` nunca expõem senha (ex.: `postgresql://host:5432/db`). Chaves específicas do ActiveRecord (como `pool`) são ignoradas no `PG.connect`; parâmetros válidos do libpq (`sslmode`, `connect_timeout`, `application_name`, etc.) são repassados.

### Dependência opcional `pg`

O backend PostgreSQL faz `require "pg"` sob demanda. Adicione `gem "pg"` ao Gemfile da aplicação (um app Rails com PostgreSQL já tem). Sem a gem, uma URL `postgres://` levanta `SupervisedAgents::Store::Error` com mensagem explícita; SQLite continua funcionando sem `pg`.

### CLI

`--db PATH_OU_URL` (alias `--database`) em todos os comandos. Default: `$SUPERVISED_AGENTS_DATABASE_URL`, depois `$SUPERVISED_AGENTS_DB`, depois `./supervised_agents.db`.

```bash
# SQLite
bundle exec bin/supervised-agents run "Planeje o lançamento" --db ./state.db

# PostgreSQL
export SUPERVISED_AGENTS_DATABASE_URL="postgres://localhost/supervised_agents_development"
bundle exec bin/supervised-agents run "Planeje o lançamento" --scenario fast

# URL explícita (ou sqlite:///caminho/state.db)
bundle exec bin/supervised-agents status --db "postgres://localhost/supervised_agents_development"
```

### Como a durabilidade funciona em cada banco

- **Schema único:** as mesmas tabelas (`supervised_agents_runs`, `supervised_agents_agents`, `supervised_agents_contexts`, `supervised_agents_events`), com timestamps TEXT ISO-8601 UTC (`YYYY-MM-DDTHH:MM:SS.mmmZ`), JSON em TEXT e chaves de texto (`run_...`, `agt_...`).
- **SQLite (`store/sqlite_adapter.rb`):** WAL, `synchronous=FULL`, `foreign_keys=ON`, `busy_timeout=10_000`, writers com `BEGIN IMMEDIATE` e retry de `SQLITE_BUSY`.
- **PostgreSQL (`store/postgres_adapter.rb`):** uma conexão por ator/Store; placeholders `?` convertidos para `$1..$n`; `write_tx` usa `BEGIN`/`COMMIT` e retenta a transação inteira em `deadlock_detected`/`serialization_failure`; leituras dentro de transação de escrita usam `SELECT ... FOR UPDATE`; violações de unicidade viram `Store::Conflict`.
- **Cada ator abre seu próprio `Store`**, então o `pool` do banco deve comportar `Runtime + RunSupervisor + SupervisorAgent + subagentes` simultâneos (no Rails, o pool padrão de 5 pode ser apertado para vários runs concorrentes).
- `events.id` é `INTEGER PRIMARY KEY AUTOINCREMENT` no SQLite e `BIGSERIAL PRIMARY KEY` no PostgreSQL.
- `reset!` usa `DELETE`s no SQLite e `TRUNCATE ... RESTART IDENTITY CASCADE` no PostgreSQL (usado nos testes).
- `auto_migrate` (default `true` no uso standalone): o `Store` executa `CREATE TABLE/INDEX IF NOT EXISTS` ao abrir. No Rails, o initializer gerado grava `auto_migrate = false` para que as migrations sejam a fonte da verdade.

> **Breaking change em relação à 0.1.0:** as tabelas passaram de `runs`/`agents`/`contexts`/`events` para `supervised_agents_*`, e novas colunas (`idempotency_key`, `halt_reason`) foram adicionadas a `supervised_agents_runs`. Bancos SQLite antigos não são migrados automaticamente; crie um novo arquivo ou migre as tabelas manualmente.

---

## 2. Funcionalidades inspiradas no ajdc

| Funcionalidade do ajdc | No supervised-agents |
| --- | --- |
| Install generator + migration | `bin/rails generate supervised_agents:install [--database=NOME]` |
| `connects_to` para banco separado | `config.supervised_agents.connects_to = { database: { writing: :agents } }` (usado pelo Store e pelos models) |
| Models ActiveRecord e scopes (`workflow_runs`, `live`, `terminal`, `stuck_for`...) | `SupervisedAgents::Run`, `Agent`, `Context`, `Event` com `live`, `terminal`, scopes por status, `for_key`, `stuck_for`, `newest_first` e associações |
| `unique_by` / `on_conflict: :skip/:reject/:replace` | `Runtime#start_run(..., idempotency_key:, on_conflict:)` com índice único parcial para runs não-terminais |
| Halting (`halt_on`/`halt!`/`resume!`) | `Runtime#halt(run_id, reason:)` / `Store#halt_run!` → status `halted`; `resume` reabre; `Run#halt!` e `Run#resume!` (enfileira `ResumeJob`) |
| Cancelling (`cancel!`) | `Runtime#cancel` / `Store#cancel_run!` → status `cancelled` (terminal), cooperativo; `Run#cancel!` |
| Retenção de runs terminais (`clean_up`/HousekeepingJob) | `SupervisedAgents.clean_up`, `Store#cleanup_terminal_runs!`, `HousekeepingJob`, CLI `cleanup` |
| Timers/signals (`await`/`wake_up`) | Não adaptado: o runtime já tem sinais Unix (`SIGUSR1`/`SIGUSR2`/`SIGTERM`/...). `halt`/`cancel` cobrem pausa e parada externas. |

### 2.1 Idempotência de runs (`idempotency_key` + `on_conflict`)

```ruby
runtime.start_run("Planeje o lançamento",
  idempotency_key: "lancamento-2026-12",
  on_conflict: :skip) # default
```

- `:skip`: se existe um run **não-terminal** (`running`, `interrupted` ou `halted`) com a mesma chave, retorna o `run_id` existente sem criar nem dar spawn em outro.
- `:reject`: levanta `SupervisedAgents::Runtime::RunAlreadyExists` (o run existente fica em `error.run`).
- `:replace`: cancela o run existente (evento `run_cancelled` e atores locais interrompidos) e cria um novo com a mesma chave.
- A unicidade é garantida no banco por um índice único parcial (`WHERE idempotency_key IS NOT NULL AND status IN ('running','interrupted','halted')`), então também vale entre processos. Corridas de inserção são reavaliadas pelo runtime (`Store::Conflict`).
- Runs terminais (`completed`, `failed`, `cancelled`) liberam a chave.
- CLI: `run "OBJETIVO" --idempotency-key CHAVE [--on-conflict skip|reject|replace]` (alias `--key`).

### 2.2 Halt, resume e cancel (cooperativos)

```ruby
runtime.halt(run_id, reason: "revisão humana")   # status "halted", halt_reason persistido
runtime.await(run_id)                            # retorna assim que o run deixa de estar "running"
runtime.resume(run_id)                           # reabre o halted e faz spawn/retomada do checkpoint
runtime.cancel(run_id, reason: "não precisa mais") # status "cancelled" (terminal)
```

- `halt` e `cancel` atualizam o banco primeiro; se o run estiver ativo no processo atual, o `RunSupervisor` é interrompido com `Actor::Stopped`. Em outro processo/Store, os atores percebem a mudança no próximo checkpoint: `ensure_run_running!` é chamado antes/depois de cada chamada de LLM, em cada checkpoint e na conclusão.
- Um run `halted`/`cancelled` não gera `subagent_crashed`, `supervisor_crashed` nem restart: o ator encerra com `:normal`. Uma resposta de LLM que chegue depois do halt/cancel é descartada sem sobrescrever o contexto.
- `halt_run!` é idempotente (não duplica `run_halted`); `cancel_run!` em run terminal levanta `Store::NotCancellable`; `halt_run!` em terminal levanta `Store::NotHaltable`.
- `Runtime#await` retorna para qualquer status diferente de `running` (terminal, `halted`, `interrupted`), então jobs/CLI não ficam presos esperando um run pausado.
- CLI: `halt RUN_ID [--reason]`, `cancel RUN_ID [--reason]`.

### 2.3 Retenção / housekeeping

```ruby
SupervisedAgents.configure { |c| c.keep_terminal_runs_for = 14 * 24 * 60 * 60 } # default: 14 dias
SupervisedAgents.clean_up              # remove runs terminais mais antigos que a retenção
runtime.cleanup(older_than: 3600)      # segundos ou Time
```

`Store#cleanup_terminal_runs!(older_than:)` apaga runs `completed`/`failed`/`cancelled` com `COALESCE(completed_at, updated_at) < cutoff`; agents, contextos e eventos vão junto por `ON DELETE CASCADE`. CLI: `cleanup [--older-than-days N]`. No Rails: `SupervisedAgents::HousekeepingJob`.

### 2.4 Eventos novos

`run_halted` (payload `reason` opcional) e `run_cancelled` (payload `reason` opcional) entram na linha do tempo; `run_created` inclui `idempotency_key` quando presente.

---

## 3. Integração com Rails

Requisitos testados: **Rails 8.1.4.1** com Ruby 4.0.10, SQLite e PostgreSQL 17. Os models usam ActiveRecord e os jobs usam ActiveJob; o runtime em si continua podendo ser usado sem Rails.

### 3.1 Instalação

```ruby
# Gemfile
gem "supervised_agents"
gem "pg" # se o banco for PostgreSQL
```

```bash
bin/rails generate supervised_agents:install
# ou, para usar um banco separado declarado em config/database.yml:
# bin/rails generate supervised_agents:install --database=agents
bin/rails db:migrate
```

O generator cria:

- **migration** `create_supervised_agents_tables` com as quatro tabelas `supervised_agents_*`, índices (inclusive o único parcial de idempotência) e foreign keys com `ON DELETE CASCADE`/`SET NULL`. Com `--database=NOME`, a migration vai para o `migrations_paths` desse banco (ou `db/NOME_migrate` se ele ainda não estiver no `database.yml`);
- **initializer** `config/initializers/supervised_agents.rb` com `auto_migrate = false` e, quando `--database`, `connects_to = { database: { writing: :NOME } }`.

Exemplo de `config/database.yml` com banco separado (SQLite ou PostgreSQL):

```yaml
development:
  primary:
    adapter: postgresql
    database: meu_app_development
  agents:
    adapter: postgresql
    database: meu_app_agents_development
    migrations_paths: db/agents_migrate
```

### 3.2 Configuração (`config.supervised_agents`)

Em `config/application.rb` ou em um initializer:

```ruby
Rails.application.config.supervised_agents.connects_to =
  { database: { writing: :agents } }                # nil => banco primário
Rails.application.config.supervised_agents.database = nil # ou URL/caminho/hash explícito
Rails.application.config.supervised_agents.auto_migrate = false
Rails.application.config.supervised_agents.default_config = {
  "provider" => "mock", # ou "openai"; lembre: a chave vem do ENV, nunca do banco
  "model" => "gpt-4o-mini",
  "max_restarts" => 3
}
Rails.application.config.supervised_agents.keep_terminal_runs_for = 14.days
```

O `Railtie` copia essas opções para `SupervisedAgents.config` depois de `config/initializers`; `SupervisedAgents.configure { |c| ... }` também funciona (útil fora do Rails). A resolução do banco do runtime e dos models é a mesma: `connects_to` > `database` > banco primário do Rails. Como o Store continua usando conexões diretas (uma por ator) em vez do pool do ActiveRecord, não há compartilhamento de conexão entre threads.

### 3.3 Runtime e jobs

```ruby
# Em service/controller/job: usa o banco e o default_config do Rails
runtime = SupervisedAgents.runtime
run_id = runtime.start_run("Planeje o lançamento", idempotency_key: "lancamento-2026-12")
run = runtime.await(run_id, timeout: 120)
runtime.shutdown
puts run[:status] # "completed"
```

Jobs ActiveJob prontos (herdam de `ActiveJob::Base` e usam a configuração do Rails):

```ruby
# Cria e executa um run; retorna { "run_id", "status", "result", "error" }
SupervisedAgents::RunJob.perform_later(
  "Planeje o lançamento",
  { "provider" => "mock", "scenario" => "fast" },
  { "idempotency_key" => "lancamento-2026-12", "on_conflict" => "skip", "timeout" => 300 }
)

# Retoma um run existente (ou todos os pendentes, se run_id for nil)
SupervisedAgents::ResumeJob.perform_later(run_id)
SupervisedAgents::ResumeJob.perform_later # ex.: recurring job a cada minuto

# Housekeeping (retenção configurada ou segundos)
SupervisedAgents::HousekeepingJob.perform_later
```

`RunJob`/`ResumeJob` chamam `runtime.shutdown` no `ensure`: se o worker for interrompido, o run permanece não-terminal no banco e pode ser retomado por `ResumeJob`/`runtime.resume`. Para produção (fora do escopo de PoC), prefira processos de worker com concorrência controlada por run e agende `ResumeJob`/`HousekeepingJob` no Solid Queue (`config/recurring.yml`).

### 3.4 Models ActiveRecord

```ruby
run = SupervisedAgents::Run.find(run_id)
run.status            # "running" | "interrupted" | "halted" | "completed" | "failed" | "cancelled"
run.live?             # true para running/interrupted/halted
run.terminal?         # true para completed/failed/cancelled
run.config            # Hash (JSON da coluna TEXT, via serialize)
run.agents            # has_many SupervisedAgents::Agent
run.supervisor_agent  # Agent com role "supervisor"
run.subagents          # Agent com role "subagent"
run.events.of_type("run_completed").first.payload
run.supervisor_agent.context.data["messages"] # Hash parseado da coluna data

SupervisedAgents::Run.live
SupervisedAgents::Run.terminal
SupervisedAgents::Run.completed
SupervisedAgents::Run.newest_first
SupervisedAgents::Run.for_key("lancamento-2026-12")
SupervisedAgents::Run.stuck_for(1.hour) # running sem updated_at recente (heurística)
SupervisedAgents::Agent.subagents.completed
SupervisedAgents::Agent.supervisors

run.cancel!(reason: "não precisa mais") # Store#cancel_run! + reload
run.halt!(reason: "revisão humana")     # Store#halt_run! + reload
run.resume!                             # enfileira SupervisedAgents::ResumeJob
```

Os models são uma camada de leitura/controle sobre as mesmas tabelas do Store; timestamps são strings ISO-8601 UTC (mesmo formato gravado pelo runtime), e `Event` desativa STI (`inheritance_column = nil`) porque `type` é o tipo do evento. Eles respeitam o banco configurado (`connects_to`/`database`/primário).

---

## 4. Testes e provas

```bash
bundle install
bundle exec rake test                                   # SQLite + Rails (primary/separate)
SUPERVISED_AGENTS_TEST_DATABASE_URL=postgresql:///supervised_agents_test \
  bundle exec rake test                                 # suíte inteira contra PostgreSQL + Rails + PostgreSQL
```

- Com `SUPERVISED_AGENTS_TEST_DATABASE_URL` definido, `TestHelpers` reseta as tabelas antes de cada teste e roda a suíte inteira contra PostgreSQL (exceto os testes explicitamente SQLite-only: WAL/PRAGMA e o experimento Ractor).
- `test/database_test.rb` cobre resolução de caminhos/URLs/hashes, parâmetros do libpq, ocultação de senha e configuração global.
- `test/store_test.rb` cobre idempotência (índice único parcial), halt/cancel/cleanup com cascata.
- `test/runtime_test.rb` cobre `on_conflict` (`skip`/`reject`/`replace`), halt/resume, cancel local e cancel cooperativo externo.
- `test/rails_integration_test.rb` executa em processos separados uma app Rails mínima (ActiveRecord + ActiveJob): generator, migration, `Runtime`/`Store`, models/scopes, `RunJob`, `ResumeJob`, `HousekeepingJob` e `Run#halt!`/`cancel!`/`resume!`, nos modos banco primário SQLite, banco separado SQLite (`connects_to`) e banco separado PostgreSQL.
- Na CI (`.github/workflows/ci.yml`), a matriz roda a suíte com SQLite e com um serviço PostgreSQL.

## 5. Limitações e decisões

- **Ainda não há lock distribuído por run.** O índice único de idempotência evita runs duplicados para a mesma chave, e o PostgreSQL adiciona row locks/retries, mas dois processos chamando `resume` no mesmo run ao mesmo tempo ainda podem executar atores em duplicidade. Use um único worker/lease por run (ou `idempotency_key`) em cenários concorrentes.
- **`halt`/`cancel` são cooperativos.** Uma chamada de LLM em voo não é abortada à força; ela termina e a resposta é descartada no próximo checkpoint. Localmente o `RunSupervisor` é interrompido via `Thread#raise` para parar imediatamente.
- **`Run#resume!` apenas enfileira** `ResumeJob` (diferente do ajdc, que reenfileira o job na mesma chamada); use `runtime.resume(run_id)` se quiser retomar sincronamente.
- **Ractor experiment continua SQLite-only** (o runtime Ractor passa `db_path` como String para os Ractors; não foi adaptado para PostgreSQL/Rails).
- **`auto_migrate`** facilita o uso standalone, mas em Rails/produção prefira `auto_migrate = false` + migrations (o generator já faz isso).
- **Sem UI web e sem múltiplas filas.** A integração com ActiveJob delega o agendamento ao backend escolhido (Solid Queue, Sidekiq etc.).
