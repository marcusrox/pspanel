# Validacao isolada de Nodemailer, semver e tar

Data: 16/12/2026. Base: release `v2026.12.15-085`, Node.js `v24.18.0`.
Correcoes validadas em worktree isolada e integradas na `main` como release
`v2026.12.16-086`. Nao houve deploy nem alteracao em producao nesta etapa.

## Nodemailer

A candidata atualiza `nodemailer` de `9.1.1` para `10.6.7`. A versao 10 oferece
build CommonJS e requer Node.js 20 ou superior. O uso atual de `createTransport`
e `sendMail` em `src/services/emailService.js` nao precisou de mudanca.

Os testes `test/emailServiceSmtp.test.js` usam um receptor SMTP exclusivo em
loopback, portas efemeras e credenciais ficticias. Verificam:

- autenticacao e mensagem multipart texto/HTML com TLS direto e STARTTLS;
- ausencia de AUTH/DATA sem criptografia;
- propagacao de falha de autenticacao, sem mensagem aceita;
- rejeicao de certificado nao confiavel antes da autenticacao.

Nao usam `.env`, configuracoes SMTP reais nem enviam emails externos. O envio
contra o SMTP corporativo ainda precisa de homologacao autorizada antes de deploy.

Validacao da candidata: instalacao limpa com `npm ci`, validador oficial
`Test-PSPanelRelease.ps1` aprovado e suite com 89 testes aprovados, 9 ignorados
pelas restricoes PowerShell ja existentes e nenhuma falha. Os cinco testes novos
passaram. A validacao completa foi repetida apos a correcao de semver, mantendo
89 testes aprovados, 9 ignorados e nenhuma falha. O audit de producao agora lista
somente tar (alto). O audit completo lista tar e dois apontamentos moderados da
cadeia de desenvolvimento nodemon/minimatch.

## semver

Atualizado de `7.8.5` para `7.8.6`, por atualizacao direcionada do lockfile, sem
adicionar dependencia direta ou override. A versao corrigida atende as faixas
ja exigidas por node-gyp, node-abi, nodemon e simple-update-notifier; `npm ls`
confirmou que todos usam `7.8.6`. Nenhum outro pacote foi atualizado nesta etapa.

A atualizacao remove o aviso moderado de ReDoS no parsing de intervalos de
versao, GHSA-rfgr-cjwv-66j6. O comportamento de extracao do SQLite e a versao
do tar permanecem inalterados.

## tar: bloqueio confirmado

A versao atual do `sqlite3`, `6.0.1`, exige `tar ^7.5.10` e `node-gyp 12.x`.
A ultima versao publicada de tar 7 consultada foi `7.5.24`, ainda afetada.
`tar 8` tem uma API incompativel: a extracao sincrona passa a usar `extractSync`
e a extracao em streaming usa Web Streams.

Dois pontos instalados dependem da API anterior:

- `sqlite3/deps/extract.js` chama `tar.extract({ sync: true, ... })` e em seguida
  remove `VERSION`, que conflita com o header C++20 `<version>` no Windows;
- `node-gyp/lib/install.js` usa `tar.extract()` como destino de um pipeline de
  streams Node.js para instalar os headers.

Em diretorio descartavel separado, instalar `sqlite3 6.0.1` com override de
`tar 8.1.9` e `--ignore-scripts` deixou o audit sem apontamentos, mas o teste
de extracao falhou: o arquivo VERSION permaneceu. Isso comprova que zerar o audit
e usar somente um binario pre-compilado nao valida o fallback de compilacao.
O override nao foi incluido na candidata.

`test/sqliteInstallation.test.js` executa o extrator publicado pelo SQLite sobre
o arquivo de fontes incluido no pacote, sempre em diretorio temporario. Confirma
que `sqlite3.c` existe e `VERSION` foi removido antes de o extrator terminar.
Nao abre bancos locais da aplicacao.

Para corrigir tar com seguranca, a cadeia SQLite precisa adotar a nova API em
seu extrator e um node-gyp compativel, ou oferecer um backport oficial das
correcoes para a linha 7. `node-gyp 13.2.0` ja usa tar 8, mas forca-lo sozinho
nao corrige o extrator do SQLite. Uma migracao para outra biblioteca SQLite
exigiria uma tarefa propria de compatibilidade e persistencia.

## Pendencias

- tar permanece vulneravel; nenhuma substituicao incompativel foi aplicada.
- Os avisos de desenvolvimento em nodemon/minimatch nao sao tratados aqui.
- A integracao na main inclui o commit e a release `v2026.12.16-086`.
  Deploy e publicacao de tag permanecem fora desta etapa.

## Referencias

- [Changelog Nodemailer](https://github.com/nodemailer/nodemailer/blob/master/CHANGELOG.md)
- [Migracao tar 7 para 8](https://github.com/isaacs/node-tar/blob/main/README.md#migration-from-version-7)
- [Dependencias e instalacao do SQLite](https://github.com/TryGhost/node-sqlite3/blob/master/package.json)
- [Aviso de seguranca semver](https://github.com/advisories/GHSA-rfgr-cjwv-66j6)
