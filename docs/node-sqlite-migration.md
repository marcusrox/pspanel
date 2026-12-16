# Experimento de migracao para node:sqlite

Data: 16/12/2026. Branch: `codex/node-sqlite-migration`.
Base: `71aea36`, release `v2026.12.16-086`. Runtime: Node.js `v24.18.0`.
Durante o experimento, main, producao e identificador de release nao foram alterados.
Nao houve deploy. A integracao autorizada posteriormente esta registrada abaixo.

## Implementacao

- `src/database/sqliteConnection.js` cria conexoes com `DatabaseSync` do Node.
- `connection.js` preserva o caminho padrao `database/pspanel.sqlite` e os
  metodos run/get/all/exec/configure. Eles continuam retornando Promises.
- run preserva lastID/changes; linhas retornadas sao objetos comuns; BLOBs
  continuam como Buffer e entradas undefined/booleanas sao normalizadas.
- Mantidos placeholders, foreign_keys, WAL e busy_timeout de 5000 ms.
- A ativacao inicial do WAL tem retentativa limitada ao timeout, pois dois
  processos podem disputar essa mudanca antes de haver um journal configurado.
- Cada migration e conferida novamente dentro de BEGIN IMMEDIATE: outro processo
  pode te-la aplicado enquanto o atual aguardava o lock. Nao foram criadas novas
  migrations nem alterados os IDs ou schemas existentes.
- A tela Ambiente de dados identifica node:sqlite e a versao do Node em uso.
- Removidos sqlite3 e allowScripts do manifesto; engines limita esta candidata
  ao Node 24 homologado, a partir de 24.18.0. Tar e node-gyp saem da cadeia.

## Validacoes isoladas

Os testes usam bancos sinteticos temporarios. O preload isolatedDatabase troca
somente no processo de teste a conexao padrao, sem abrir os bancos da aplicacao.
O servidor HTTP de teste nao carrega .env, usa credenciais ficticias e escuta
somente em 127.0.0.1, na porta 3100 ou proxima livre. Cada resposta deve trazer
o identificador unico do processo de teste, antes do envio de formularios.
Os processos sao encerrados antes da limpeza dos bancos temporarios.

Cobertura nova:

- contrato do adaptador, UTF-8, BLOBs, parametros, IDs e contagem de alteracoes;
- transacoes, rollback, chaves estrangeiras e verificacao de integridade;
- inicializacao concorrente de dois processos no mesmo banco vazio;
- espera por lock e timeout finito quando outro processo nao libera a escrita;
- app.js real: login recusado e aceito, sessao, configuracoes, cadastro/exclusao
  de agendamentos, historico, usuarios, documentacao e diagnostico do banco;
- dois processos executando o model de agendamentos, disputando 12 jobs, com
  30 gravacoes e 30 leituras HTTP em paralelo; 12 execucoes e 12 historicos de
  sucesso, sem duplicacao ou locks restantes. O executor PowerShell e sintetico;
- leitura HTTP durante lock de escrita de outro processo e gravacao HTTP que
  aguarda a liberacao do lock e persiste o valor esperado;
- entrypoint real scripts-js/schedule-worker.js sem jobs vencidos e com resumo
  diario desabilitado, sem executar PowerShell ou enviar emails.

Resultado da suite: 103 testes, 94 aprovados, 9 ignorados pelas restricoes
PowerShell ja documentadas e nenhuma falha na versao final validada.
Nos cenarios sinteticos, o maior par de respostas HTTP (gravacao + leitura)
ficou abaixo de 100 ms durante a disputa dos jobs. Isso nao e um benchmark
representativo de producao.

Uma verificacao adicional criou um banco sintetico com o driver antigo sqlite3,
aplicou as cinco migrations existentes e gravou configuracao/historico. O novo
adaptador abriu esse arquivo, preservou os registros e as migrations, alterou um
valor e validou a integridade; o driver antigo reabriu o arquivo e leu a alteracao.
Nenhum banco real foi usado nessa verificacao de compatibilidade.

Audit de producao da candidata: zero apontamentos. O audit completo ainda tem
os dois apontamentos moderados de desenvolvimento em nodemon/minimatch.

## Homologacao com copia consistente de producao

Em 16/12/2026, com autorizacao explicita, foi obtido um snapshot do serv09d
pela API Online Backup do SQLite, abrindo a origem com readOnly. O servico
permaneceu ativo, sem checkpoint, migrations ou comandos de escrita na origem.
O snapshot inclui os dados confirmados em WAL. A transferencia usou sessao
Kerberos e SHA-256 identico nas duas pontas; o arquivo temporario remoto foi removido.

O snapshot local de 3.125.248 bytes foi preservado como somente leitura, fora
do Git e com ACL restrita ao usuario local e SYSTEM. Os testes alteraram outra
copia descartavel: 10 agendamentos reais foram desativados e o resumo diario
foi desabilitado. Um preload bloqueou SMTP, shells, processos externos ao Node
e conexoes de saida fora do loopback. Nenhum script PowerShell real foi executado.

Volume original: 960 historicos, 1.886 auditorias de agendamentos, 56 auditorias
de acesso, 10 agendamentos, 4 usuarios, 9 configuracoes e 5 migrations.

Resultados no Node 24.18.0:

- inicializacao preservou a contagem e o hash de todos os registros de cada
  tabela, incluindo as sequencias; nenhuma migration adicional foi necessaria;
- login local sintetico recusado/aceito, sessao, configuracoes, cadastro e
  exclusao de agendamento, historico, auditoria, usuarios, documentacao e
  diagnostico passaram; as 10 paginas responderam em 7 a 36 ms nessa execucao;
- 2 workers disputaram 12 jobs sinteticos: 12 execucoes e historicos, sem
  duplicacao, falhas ou locks restantes; 30 gravacoes e 30 leituras HTTP em
  paralelo, maior par de respostas em 67 ms;
- leitura HTTP funcionou com transacao de escrita aberta em outro processo;
  a gravacao HTTP aguardou a liberacao e persistiu o valor em 286 ms;
- entrypoint real do worker confirmou ausencia de jobs vencidos e resumo
  desabilitado, com as barreiras de integracoes externas mantidas;
- backup da copia de trabalho foi restaurado em outro arquivo: contagens e
  hashes de todos os registros identicos; integrity_check ok e zero violacoes
  de chaves estrangeiras;
- sqlite3 6.0.1 abriu o snapshot e a restauracao em modo somente leitura e
  retornou registros identicos aos de node:sqlite; ambos os arquivos mantiveram
  seus hashes, demonstrando compatibilidade do formato para retorno do driver;
- o hash do snapshot original permaneceu inalterado.

Harness manual: `test-support/homologateDatabaseCopy.js <snapshot-local> <diretorio-local-restrito>`.
Ele cria working.sqlite novo e falha se ja existir, sem sobrescrever snapshot.
O resultado agregado fica em result.json junto das copias locais; nao grava
registros, parametros, destinatarios ou credenciais no repositorio.

Main permaneceu limpa em 71aea36. A homologacao nao realizou deploy, reinicio de
servico ou alteracao de release. Os resultados autorizam avaliar a integracao;
a publicacao continua dependendo de solicitacao do usuario.

## Limites restantes

node:sqlite e release candidate no Node 24.18.0. As operacoes nativas sao
sincronas, mesmo com a fachada Promise: consultas grandes e espera por locks
podem bloquear o event loop por ate o timeout configurado em cada operacao.
Foi medido o volume do snapshot acima, em maquina local. Os tempos nao representam
um benchmark do servidor nem uma homologacao de longa duracao sob pico de carga.

As execucoes PowerShell, AD e entrega SMTP reais ficaram fora deste ensaio. O
retorno ao driver anterior foi validado no formato dos dados, sem trocar binarios
ou servicos de producao. Manter main e producao intactas ate nova autorizacao.

Referencia: [node:sqlite no Node 24.18.0](https://nodejs.org/download/release/v24.18.0/docs/api/sqlite.html).

## Integracao autorizada

Em 16/12/2026, apos a homologacao acima, o usuario autorizou integrar a migracao
na main e fazer o commit. Release atualizada para `v2026.12.16-087`.
Nenhum snapshot, dado real ou arquivo SQLite foi incluido na integracao.
O deploy em producao permanece expressamente fora desta autorizacao.
Na validacao da main, o preload foi ajustado para ignorar tambem o arquivo SMTP
local em web e worker. Isso evita leitura ou gravacao dessa configuracao real
e torna os testes independentes da presenca desse arquivo no checkout.
