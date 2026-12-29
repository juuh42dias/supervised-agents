# Prova real: LLM conectado + falhas por sinais Unix + retomada de contexto

Esta página registra a execução de ponta a ponta com **LLM real via HTTP**, usando a chave `OPENCODE_API_KEY_SELF_AGENT` fornecida no ambiente da autora. Trata-se de uma prova de conceito (PoC) do projeto de estudos `supervised-agents`: o objetivo é demonstrar o mecanismo de falha/retomada com um LLM real, não validar prontidão de produção. A chave **não** aparece neste documento, nos logs, no JSON de relatório nem no SQLite; o script lê `OPENAI_API_KEY` do ambiente, envia no header `Authorization` e nunca persiste o valor.

Script reproduzível: [`scripts/real_llm_failure_proof.rb`](../scripts/real_llm_failure_proof.rb)

## Ambiente e endpoint

- Modelo: `glm-5.3-flash` (suporta function calling; rápido e incluído no OpenCode Go)
- Endpoint: `https://opencode.ai/inference/go/openai/v1` (OpenAI Chat Completions compatível)
- Data: 2026-12-27
- Chave: `OPENCODE_API_KEY_SELF_AGENT` (lida de `~/.zshrc` e passada como `OPENAI_API_KEY` apenas para o processo do teste)

### Descoberta sobre o gateway OpenCode

1. `GET https://opencode.ai/inference/openai/v1/models` e `/zen/v1/models` autenticam com a chave e listam os modelos, mas chamadas de chat para os modelos `*-free`/`big-pickle` retornam:

   ```text
   HTTP 429 {"type":"error","error":{"type":"FreeUsageLimitError","message":"Free usage limit reached. Free models work in OpenCode ..."}}
   ```

   Modelos pagos avulsos retornam `HTTP 402` (saldo vazio). O motivo: o tier gratuito do OpenCode é restrito aos clientes oficiais da OpenCode; clientes externos precisam de modelos pagos ou do plano **OpenCode Go**.

2. O catálogo do plano Go responde em `https://opencode.ai/inference/go/v1/models` (status 200, com limite de uso mensal ativo na conta). O endpoint OpenAI-compatible do Go é `https://opencode.ai/inference/go/openai/v1`.

3. O Go exige `x-opencode-session` para roteamento; sem o header a resposta é `HTTP 400 MissingSessionID`. O provedor `OpenAI` do projeto foi ajustado para enviar:
   - `x-opencode-session: <session_id>` — `session_id` no formato `ses_<24 hex>` é gerado uma vez por run em `Runtime#start_run` e persistido em `runs.config` (estável entre retomadas; não é segredo);
   - `User-Agent: supervised-agents/<versão>`.

   Isso é testado em `test/llm_test.rb` (stub HTTP local) e validado contra o gateway real abaixo.

## Comando executado

```bash
KEY=$(sed -n 's/^export OPENCODE_API_KEY_SELF_AGENT=//p' ~/.zshrc | tail -1 | tr -d '"')
OPENAI_API_KEY="$KEY" \
PROOF_DB=tmp/real/failure-proof.db PROOF_FRESH=1 PROOF_TIMEOUT=240 \
bundle exec ruby scripts/real_llm_failure_proof.rb
```

O script:

1. inicia um `Runtime` real com `provider=openai`, endpoint Go e `glm-5.3-flash`;
2. instala `Signals.install!` e usa `Process.kill` no próprio processo — ou seja, **sinais Unix reais** passam por `Signal.trap` → self-pipe → dispatcher → `Runtime#handle_os_signal`;
3. espera o primeiro `llm_requested` de um subagente (geração 1), com a chamada HTTP real em andamento, e envia **`SIGUSR1`**;
4. espera o(s) subagente(s) concluírem e o supervisor iniciar a próxima chamada real (geração 1) com os resultados já persistidos no contexto SQLite, e envia **`SIGUSR2`**;
5. aguarda o run terminar e valida 13 asserções sobre o SQLite (gerações, eventos, órfãos, contexto do root, `run_completed`).

## Saída observada (terceira execução, script final, exit code 0)

```text
== supervised-agents · prova real de falha com LLM ==
run_id: run_55634d650b4d
modelo: glm-5.3-flash @ https://opencode.ai/inference/go/openai/v1
sqlite: .../tmp/real/failure-proof.db

[1/4] aguardando o primeiro LLM real de um subagente (geração 1)...
[1/4] chamada real em andamento para 'pesquisa-mercado' (evento #8); enviando SIGUSR1 ao processo 82257...
[2/4] SIGUSR1 tratado: subagente interrompido e nova geração spawned do checkpoint.
[2/4] aguardando subagentes concluírem e o supervisor iniciar a próxima chamada real (geração 1)...
[2/4] supervisor fará a chamada real de passo 2 (evento #21) com resultados já persistidos; enviando SIGUSR2 ao processo 82257...
[3/4] SIGUSR2 tratado: supervisor interrompido e nova geração spawned com o contexto do SQLite.
[3/4] aguardando a nova geração concluir as chamadas reais restantes (timeout restante: 221.7s)...

== Resultado ==
  [OK] run terminou completed — status=completed erro=
  [OK] resultado final real não vazio — tamanho=2616
  [OK] SIGUSR1 interrompeu subagente real — subagent_crashed(SIGUSR1)=1
  [OK] subagente teve nova geração spawned — subagent_spawned(respawn)=[["pesquisa-mercado", 2]]
  [OK] subagente retomado concluiu com o mesmo agente lógico — pesquisa-mercado=completed geração=2 reinícios=1
  [OK] todos os subagentes concluíram — pesquisa-mercado=completed/geração 2, redator-plano=completed/geração 1
  [OK] SIGUSR2 interrompeu o supervisor real — evento #23
  [OK] supervisor teve nova geração spawned — geração 2 (evento #25)
  [OK] supervisor final é a geração 2 — status=completed geração=2 reinícios=1
  [OK] nova geração do supervisor chamou o LLM real novamente — passo 2/geração 2, passo 3/geração 2
  [OK] run_completed emitido depois do respawn do supervisor
  [OK] contexto do root contém resultados reais de delegate — resultados ok=2/2: pesquisa-mercado(2736 chars), redator-plano(3191 chars)
  [OK] subagentes não foram reiniciados pelo SIGUSR2

run: run_55634d650b4d status=completed (erro=nil)
resultado final (primeiros 700 chars):
# Plano de Lançamento – Café Gelado para Cafeteria de Bairro Com base na pesquisa de mercado (subagente "pesquisa-mercado") e na redação do plano (subagente "redator-plano"), o resultado consolidado é: ## Contexto de mercado - O café gelado/RTD cresce dois dígitos ao ano no Brasil, com consumo o ano todo; destaques: cold brew, nitro, leites vegetais, grãos especiais e rótulos locais. - Público: jovens adultos 25–40 anos (classes A/B e B/C), residentes/trabalhadores locais, estudantes e remotos, famílias nos fins de semana e delivery noturno. - Preço competitivo sugerido: R$ 9–12 na entrada. ## Plano de lançamento **1. Produto e posicionamento:** "Gelo & Grão – Cold Brew do Bairro" — café

agentes:
  - supervisor [supervisor] status=completed geração=2 reinícios=1 passo=3
  - pesquisa-mercado [subagent] status=completed geração=2 reinícios=1 passo=2
  - redator-plano [subagent] status=completed geração=1 reinícios=0 passo=2

linha do tempo (eventos-chave):
  #003 16:31:51.839  supervisor_spawned             {"name":"supervisor","generation":1,"mode":"initial"}
  #004 16:31:51.840  llm_requested                  {"role":"supervisor","name":"supervisor","step":1,"generation":1}
  #007 16:31:55.319  subagent_spawned               {"name":"pesquisa-mercado","generation":1,"mode":"initial","restart_count":0}
  #008 16:31:55.322  llm_requested                  {"role":"subagent","name":"pesquisa-mercado","step":1,"generation":1}
  #009 16:31:55.331  signal_received                {"signal":"SIGUSR1","target":"subagents","generation":1}
  #010 16:31:55.331  signal_interrupt               {"signal":"SIGUSR1","target":"subagents","count":1,"agents":["pesquisa-mercado"]}
  #011 16:31:55.332  subagent_crashed               {"name":"pesquisa-mercado","generation":1,"restart_count":0,"reason":"Interrupted por sinal SIGUSR1"}
  #012 16:31:55.332  subagent_restart_scheduled     {"name":"pesquisa-mercado","generation":1,"attempt":1,"max_restarts":2,"backoff_ms":500,"reason":"Interrupted por sinal SIGUSR1"}
  #013 16:31:55.838  subagent_spawned               {"name":"pesquisa-mercado","generation":2,"mode":"respawn","restart_count":1}
  #014 16:31:55.839  llm_requested                  {"role":"subagent","name":"pesquisa-mercado","step":1,"generation":2}
  #016 16:31:58.270  tool_executed                  {"tool":"note","generation":2,"step":1}
  #017 16:31:58.270  llm_requested                  {"role":"subagent","name":"pesquisa-mercado","step":2,"generation":2}
  #019 16:32:09.553  subagent_completed             {"name":"pesquisa-mercado","generation":2,"step":2,"result":"**Pesquisa de Mercado – Lançamento de Café Gelado ..."}
  #020 16:32:09.555  delegate_resolved              {"tool":"delegate","generation":1,"step":1,"subagent":"pesquisa-mercado","from_store":true}
  #021 16:32:09.556  llm_requested                  {"role":"supervisor","name":"supervisor","step":2,"generation":1}
  #022 16:32:09.569  signal_received                {"signal":"SIGUSR2","target":"supervisor"}
  #023 16:32:09.572  supervisor_crashed             {"generation":1,"restart_count":0,"reason":"Interrupted por sinal SIGUSR2"}
  #024 16:32:09.573  supervisor_restart_scheduled   {"name":"supervisor","generation":1,"attempt":1,"max_restarts":2,"backoff_ms":500,"reason":"Interrupted por sinal SIGUSR2"}
  #025 16:32:10.080  supervisor_spawned             {"name":"supervisor","generation":2,"mode":"respawn"}
  #026 16:32:10.080  llm_requested                  {"role":"supervisor","name":"supervisor","step":2,"generation":2}
  #029 16:32:15.595  subagent_spawned               {"name":"redator-plano","generation":1,"mode":"initial","restart_count":0}
  #030 16:32:15.597  llm_requested                  {"role":"subagent","name":"redator-plano","step":1,"generation":1}
  #032 16:32:17.541  tool_executed                  {"tool":"note","generation":1,"step":1}
  #033 16:32:17.542  llm_requested                  {"role":"subagent","name":"redator-plano","step":2,"generation":1}
  #035 16:32:30.127  subagent_completed             {"name":"redator-plano","generation":1,"step":2,"result":"**PLANO DE LANÇAMENTO – CAFÉ GELADO ..."}
  #036 16:32:30.129  delegate_resolved              {"tool":"delegate","generation":2,"step":2,"subagent":"redator-plano","from_store":true}
  #037 16:32:30.129  llm_requested                  {"role":"supervisor","name":"supervisor","step":3,"generation":2}
  #039 16:32:38.182  run_completed                  {"generation":2,"step":3,"result":"# Plano de Lançamento – Café Gelado para Cafeteria de Bairro..."}

tempo total: 46.36s
```

(Algumas linhas de payload foram encurtadas com `...` apenas para legibilidade; o JSON completo fica em `tmp/real/failure-proof.json` e o banco em `tmp/real/failure-proof.db`.)

## O que essa execução prova

1. **LLM real conectado**: todas as chamadas de supervisor e subagentes foram requisições HTTP reais ao endpoint OpenAI-compatible do OpenCode Go, com `Authorization`, `x-opencode-session` e `tools` de function calling; o modelo decidiu delegar, usar `note`, usar `finish` e consolidar o resultado.
2. **Falha real de subagente por sinal Unix**: `SIGUSR1` chegou enquanto o subagente `pesquisa-mercado` estava na chamada HTTP real do passo 1 (geração 1) no runtime principal (atores em threads). O subagente foi interrompido, o `SupervisorAgent` registrou `subagent_crashed`, agendou backoff de 500 ms e fez spawn da geração 2 do mesmo agente lógico; a geração 2 repetiu o passo em voo (nada tinha sido commitado) e concluiu os passos 1 e 2 (nota + finish).
3. **Falha real do supervisor por sinal Unix com contexto pré-carregado**: `SIGUSR2` chegou durante a chamada HTTP real do passo 2 da geração 1, imediatamente após `pesquisa-mercado` concluir e ter seu resultado resolvido como mensagem `tool` no contexto do root. O `RunSupervisor` registrou `supervisor_crashed`, agendou 500 ms e fez spawn do `SupervisorAgent` geração 2. A geração 2 leu o contexto root do SQLite (com o resultado real de `pesquisa-mercado`), chamou o LLM novamente e — com decisão própria do modelo — delegou também `redator-plano` antes de consolidar e concluir (`run_completed`, geração 2, passo 3).
4. **Sem reinício desnecessário**: os subagentes não foram reiniciados pelo `SIGUSR2`; `pesquisa-mercado` permaneceu na geração 2 e `redator-plano` na geração 1.
5. **Estado final consistente**: root e `pesquisa-mercado` com `generation=2`, `restart_count=1`; `redator-plano` com `generation=1`, `restart_count=0`; contexto root com 2/2 resultados de `delegate` (`ok=true`, 2736 e 3191 caracteres); nenhum segredo no SQLite/JSON.

## Reprodutibilidade e variação entre execuções

Foram feitas três execuções reais completas com o mesmo modelo (antes e depois de pequenos ajustes no script de relatório):

| Execução | Tempo total | Checks | Resultado |
| --- | --- | --- | --- |
| 1 | 58,14 s | 13/13 OK | supervisor geração 2 concluiu passo 2; `pesquisa-mercado` geração 2; `redator-plano` geração 1 |
| 2 | 51,98 s | 13/13 OK | supervisor geração 2 concluiu passo 2; `pesquisa-mercado` geração 2; `redator-plano` geração 1 |
| 3 (script final) | 46,36 s | 13/13 OK, exit 0 | supervisor geração 2 delegou `redator-plano` e concluiu passo 3 |

O modelo real varia na forma de delegar (quantidade de subagentes, passo em que delega e texto), mas em todas as execuções o mecanismo de sinais, spawn, retomada de contexto e conclusão se manteve. O uso do OpenCode Go após as três execuções permanecia dentro do limite (rolling 2%).

## Limitações desta prova

- É uma prova com **um** modelo (`glm-5.3-flash`) e **um** provedor (OpenCode Go); modelos com function calling menos confiável podem exigir mais passos/retentativas.
- O script usa `Process.kill` no próprio processo Ruby; o caminho é o mesmo do CLI (`Signal.trap` → self-pipe → `Signals::Dispatcher` → `Runtime#handle_os_signal`), mas não houve um `kill -9` externo nesta prova com LLM real (o `SIGKILL` + `resume` já é provado com o mock em `test/integration/os_signals_test.rb`).
- O tempo depende da latência do provedor; por isso o script usa timeout de 240 s e `PROOF_TIMEOUT` configurável.
- A prova não faz parte da suíte automatizada padrão (depende de rede e de chave); a suíte usa o stub HTTP local `test/openai_end_to_end_test.rb` para o caminho OpenAI-compatible.
