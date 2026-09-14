# TASK-066 — Adicionar agendamento mensal por dia do mês

## Status

**Implementada** em 2026-09-14, mediante solicitação do usuário.

A entrega inicial continha somente documentação. A implementação foi autorizada
posteriormente e concluída no release `v2026.09.14-078`.

## Resultado da implementação

- Adicionada a frequência Mensal com seleção de dia 1 a 31 e horário fixo.
- Mantidos o armazenamento cron e o fuso `America/Sao_Paulo`, sem migração.
- O cálculo mensal em `public/js/monthlyRecurrence.js` é compartilhado entre
  servidor e navegador, avança por meses e pula dias inexistentes.
- Criação, edição, descrição, prévia e validação de entradas foram atualizadas.
- Worker e retentativas utilizam o serviço existente com suporte mensal.
- Suíte completa: `npm test`, 79 testes aprovados. Os testes cobrem calendário,
  entradas inválidas, controller, prévia, alternância de campos, worker e retry.
- Validação visual/HTTP em desktop e mobile (390 × 844) na porta 3100, com
  sessão fictícia e armazenamento em memória, usando rotas, controller e views
  reais. Criação e edição confirmadas. Servidor temporário encerrado.
- Não foi feita execução PowerShell real nem validação integrada com o banco
  local; os testes usaram substitutos controlados para preservar os dados.

## Contexto e objetivo

O agendador permite execução única e recorrências por dias da semana, em horário
fixo ou intervalos de minutos/horas. A persistência já utiliza expressões cron,
mas o serviço e o formulário ainda não suportam a seleção de um dia do mês.

Adicionar agendamento mensal com um único dia e horário fixo, aproveitando a
estrutura existente. O ponto de entrada ativo da aplicação é `app.js` na raiz.

## Comportamento especificado

- Adicionar a opção **Mensal** à frequência dos agendamentos recorrentes, tanto
  na criação quanto na edição.
- Permitir selecionar um único **Dia do mês**, entre 1 e 31, e um **Horário**.
- Ao selecionar Mensal, ocultar e desabilitar dias da semana e intervalos de
  minutos/horas.
- Usar dia 1 como valor inicial e preservar o horário selecionado; manter
  `08:00` como horário padrão.
- Executar no fuso existente, `America/Sao_Paulo`.
- Pular meses em que o dia não existe. Exibir essa regra junto ao campo.
- Mostrar descrição como “Mensal, dia 15, às 08:00”, expressão cron e as três
  próximas execuções.
- Preservar as modalidades atuais, execução manual, auditoria, locks e política
  de retentativas.

## Implementação futura

### Serviço de recorrência

Em `src/services/scheduleRecurrence.js`, adicionar cadência `monthly` e argumento
`dayOfMonth`. Gerar e interpretar exclusivamente o formato mensal
`minuto hora dia * *`, sem combinar dia do mês e dia da semana. Exemplo:
`0 8 15 * *`.

Implementar um caminho mensal que avance por meses, valide a existência do dia
e retorne ocorrências estritamente futuras. Não ampliar a varredura atual minuto
a minuto para meses inteiros. Manter suporte à quantidade solicitada, inclusive
dez ocorrências. Preservar os formatos de recorrência já suportados.

### Controller e formulário

Em `src/controllers/scheduleController.js`, receber `recurrence_day_of_month`,
validar um único inteiro entre 1 e 31 e horário válido no servidor. Restaurar
esses valores ao editar, sem exigir dias da semana na modalidade mensal.

Em `views/schedule-form.ejs`, adaptar campos, validação de envio, descrição, cron
e cálculo da prévia. A prévia deve seguir as mesmas regras do servidor, inclusive
meses curtos e virada de ano. A listagem deve apresentar a descrição mensal
produzida pelo serviço de recorrência.

### Persistência, worker e retentativas

Manter `schedule_type = 'cron'`, usando `cron_expression`, `schedule_timezone` e
`next_run_at` existentes. Não criar colunas, migrações, rotas ou dependências.

Verificar que os consumidores do serviço retomam corretamente a próxima
ocorrência mensal após sucesso ou esgotamento das retentativas, preservando a
política atual de falhas e o mecanismo de locks.

Atualizar `src/config/release.js` somente quando a implementação futura for
concluída, usando a data atual do ambiente e incrementando em 1 o número
sequencial global no formato `vAAAA.MM.DD-NNN`, conforme `AGENTS.md`.

## Segurança e compatibilidade

- Seguir `docs/patterns.md`, preservar CommonJS e mensagens em português.
- Validar entradas no servidor, independentemente dos atributos HTML.
- Preservar autenticação, sessão, validação de scripts e escape de conteúdo EJS.
- Não alterar `.env`, bancos SQLite reais, arquivos gerados, `node_modules`,
  dependências ou `package-lock.json`.
- Preferir alterações pequenas e localizadas, preservando trabalho existente.

## Critérios de aceite e validação futura

- Criar, listar e editar um agendamento mensal preserva dia, horário e expressão
  cron.
- Validar dias 1, 28, 29, 30 e 31; fevereiro comum e bissexto; meses de 30 dias;
  dezembro/janeiro.
- Confirmar que uma ocorrência exatamente igual ao instante de referência não
  seja retornada novamente.
- Rejeitar dia vazio, zero, negativo, decimal, texto, múltiplos valores e números
  acima de 31.
- Confirmar equivalência entre prévia e servidor e ausência de bloqueio
  perceptível no formulário.
- Cobrir recorrência, controller, views, worker e retentativas com testes
  determinísticos, sem executar scripts reais ou acessar bancos locais.
- Confirmar que as modalidades existentes continuam funcionando ao criar,
  editar e alternar a frequência no formulário.
- Executar `npm test`, atualmente configurado com `node --test`, e `node --check`
  nos JavaScript alterados. Compilar as views EJS alteradas e executar
  `git diff --check`.
- Validar criação e edição em desktop e mobile, usando servidor temporário com
  `PORT=3100` explicitamente definido ou próxima porta livre a partir de 3101.
  Nunca utilizar a porta 3000. Capturar o PID e encerrar somente o processo
  iniciado pelo agente, conforme `AGENTS.md`.
- Informar claramente qualquer validação não executada e seu motivo.

## Fora de escopo

- Vários dias por tarefa.
- Último dia automático quando o dia escolhido não existir.
- Seleção de meses específicos.
- Combinação com dias da semana.
- Implementar a funcionalidade durante a criação desta documentação.

---

## Assinatura da LLM

- Data: 2026-09-14 15:04:33 -03:00
- Modelo: GPT-6
- Versao: nao informado
- Acao: criacao

---

## Assinatura da LLM

- Data: 2026-09-14 15:48:49 -03:00
- Modelo: GPT-6
- Versao: nao informado
- Acao: atualizacao
