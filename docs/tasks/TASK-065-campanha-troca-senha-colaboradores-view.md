# TASK-065 - Criar campanha de troca de senha para colaboradores da View

## Contexto

O PS Panel precisa executar uma campanha de comunicacao para colaboradores cujas
contas do Active Directory usam login terminado em `.view`. A campanha deve
orientar a troca de senha em razao da nova politica de senhas da Desenbahia.

O repositorio ja possui:

- suporte para executar e agendar scripts PowerShell em `scripts-ps/`;
- o modulo Microsoft `ActiveDirectory` como dependencia de outras rotinas de AD;
- o modulo compartilhado
  `scripts-ps/modules/PSPanel.Email/PSPanel.Email.psm1`, que exporta
  `Send-PSPanelEmail` e aceita copia oculta pelo parametro `Bcc`.

A rotina deve ser estritamente de leitura no AD. Ela nao deve alterar senha,
conta, atributo, grupo ou politica.

## Objetivo

Criar um script PowerShell executavel pelo PS Panel que:

1. consulte contas habilitadas de usuario no Active Directory cujo
   `SamAccountName` termine exatamente com `.view`;
2. selecione somente as contas cuja senha nao tenha sido alterada dentro do
   limite configurado por `LastChangeAgeDays`, usando `PasswordLastSet`;
3. obtenha o destinatario exclusivamente do atributo `mail` da propria conta;
4. envie uma mensagem individual de orientacao para cada conta elegivel;
5. permita simular a execucao com o parametro explicito `-WhatIf`;
6. permita redirecionar os envios a um destinatario de teste, sem enviar ao
   usuario original;
7. permita informar um ou mais destinatarios em copia oculta para cada
   mensagem enviada;
8. encerre com codigo diferente de zero quando a selecao completa ou o envio
   nao puder ser concluido com seguranca.

## Importante

Esta task deve ser apenas preparada neste momento. Nao implementar
automaticamente sem nova solicitacao ou confirmacao do usuario.

## Arquivo proposto

```text
scripts-ps/Enviar-Campanha-TrocaSenha-View.ps1
```

Ao concluir a implementacao, atualizar tambem:

```text
src/config/release.js
```

usando a data local da implementacao e o proximo sequencial global no formato
`vAAAA.MM.DD-NNN`, conforme `AGENTS.md`.

## Dependencias e ambiente

O script deve:

- exigir PowerShell 5.1 ou superior;
- executar em Windows sob uma identidade de dominio com permissao de leitura
  sobre as contas consultadas;
- importar explicitamente o modulo Microsoft `ActiveDirectory`, com erro
  terminante;
- nao instalar RSAT, modulos ou dependencias durante a execucao;
- usar a identidade Windows do processo, sem receber credenciais do AD;
- descobrir o dominio atual com `Get-ADDomain`;
- consultar explicitamente o PDC Emulator do dominio para manter uma fonte
  consistente durante a execucao;
- importar `PSPanel.Email.psm1` por caminho baseado em `$PSScriptRoot`;
- usar exclusivamente a configuracao SMTP compartilhada, lida internamente
  pelo modulo de email;
- nao depender do diretorio corrente.

## Parametros

Usar `[CmdletBinding()]` e declarar `[switch]$WhatIf` diretamente no bloco
`param(...)`. O PS Panel extrai a interface dos parametros declarados e nao
apresenta parametros comuns criados implicitamente por `SupportsShouldProcess`.

### Destinatario de teste

Definir o parametro opcional:

```text
-TestRecipient
```

Regras:

- aceitar exatamente um endereco de email valido;
- rejeitar valor vazio, varios enderecos e quebras de linha;
- quando informado, substituir o campo `To` de todas as mensagens pelo
  destinatario de teste;
- nunca adicionar o endereco real do usuario a `To`, `Cc`, `Bcc`, `ReplyTo`,
  assunto, corpo ou cabecalho da mensagem de teste;
- identificar claramente no assunto e no corpo que se trata de teste;
- preservar a personalizacao pelo nome do colaborador para permitir a
  validacao do conteudo;
- nao registrar o endereco real do usuario no console durante o teste.

Exemplo:

```powershell
.\scripts-ps\Enviar-Campanha-TrocaSenha-View.ps1 -TestRecipient 'teste@exemplo.local'
```

O modo de teste continua gerando uma mensagem por conta elegivel. Assim, ele
valida o mesmo fluxo da campanha sem entregar mensagens aos usuarios.

### Copia oculta

Definir o parametro opcional:

```text
-Bcc
```

Regras:

- aceitar um ou mais enderecos em uma unica string, separados por virgula ou
  ponto e virgula, conforme suportado pelo modulo compartilhado;
- validar todos os enderecos antes de consultar o AD ou iniciar qualquer
  envio;
- aplicar os destinatarios em copia oculta a cada mensagem enviada;
- manter o comportamento quando `-TestRecipient` estiver presente, pois a
  copia oculta foi solicitada explicitamente pelo operador;
- nao tornar o parametro obrigatorio e nao codificar um endereco padrao;
- nunca inserir a lista de copia oculta no corpo, assunto ou console.

Exemplo:

```powershell
.\scripts-ps\Enviar-Campanha-TrocaSenha-View.ps1 -Bcc 'auditoria@exemplo.local'
```

### Simulacao com WhatIf

Com `-WhatIf`, o script deve executar a validacao dos parametros, consultar o
AD e calcular integralmente o publico elegivel, mas nao pode:

- importar ou acionar o transporte SMTP quando isso nao for necessario para a
  simulacao;
- chamar `Send-PSPanelEmail`;
- enviar ao usuario, destinatario de teste ou copia oculta;
- alterar qualquer estado local ou remoto.

O fluxo deve consultar o valor de `$WhatIf.IsPresent` antes de importar o
modulo de email. A saida da simulacao deve informar apenas contagens, sem
expor nomes, logins ou enderecos individuais no historico do PS Panel.

Exemplo:

```powershell
.\scripts-ps\Enviar-Campanha-TrocaSenha-View.ps1 -WhatIf
```

### Idade da senha

Definir o parametro opcional:

```text
-LastChangeAgeDays 90
```

O valor deve aceitar somente inteiros entre 1 e 3650. O padrao e 90 dias e o
limite exato e inclusivo.

### Data limite informativa

Definir o parametro opcional:

```text
-ChangeDeadline dd/MM/aaaa
```

A data deve ser validada estritamente no formato `dd/MM/aaaa` e deve afetar
somente o texto do email. Quando omitida, suprimir integralmente o trecho
`ate a data dd/MM/aaaa`. A data nao altera a selecao, nao representa o calculo
da expiracao da conta e nao modifica objetos ou politicas do AD.

### Parametros proibidos

Nao adicionar parametros para:

- credenciais de AD ou SMTP;
- host, porta, remetente ou opcoes TLS;
- filtro LDAP, `SearchBase`, script block ou comando arbitrario;
- assunto ou corpo HTML arbitrario;
- alterar o sufixo `.view`;
- modificar senha, conta, atributo, grupo ou politica.

## Selecao das contas

Capturar um unico horario de referencia no inicio da execucao e calcular o
limite com o equivalente a:

```text
horarioDeReferencia - LastChangeAgeDays
```

Uma conta sera elegivel somente quando todas as condicoes abaixo forem
verdadeiras:

- o objeto e da classe `user`;
- `Enabled = True`;
- `SamAccountName` termina com `.view`, sem diferenciar maiusculas e
  minusculas;
- `PasswordLastSet` e anterior ou igual ao limite configurado, ou esta ausente
  por representar uma senha nunca definida;
- o atributo `mail` contem exatamente um endereco de email valido.

O limite exato de `LastChangeAgeDays` deve ser inclusivo. Com o valor padrao,
uma senha alterada ha menos de 90 dias nao torna a conta elegivel.

Solicitar do AD somente os atributos necessarios, incluindo:

```text
SamAccountName
DisplayName
GivenName
mail
Enabled
PasswordLastSet
DistinguishedName
```

O filtro executado no AD pode reduzir o conjunto para usuarios habilitados,
mas a verificacao final do sufixo e das datas deve ocorrer no script. Nao
aceitar filtro originado de parametro.

### Pre-validacao do publico

Antes do primeiro envio, validar todo o conjunto selecionado.

- Contas que atendam ao sufixo e ao criterio de senha, mas nao tenham um valor
  unico e valido em `mail`, devem impedir o inicio da campanha.
- Enderecos `mail` duplicados entre contas elegiveis devem impedir o inicio da
  campanha, evitando mensagens duplicadas para a mesma caixa.
- Data `PasswordLastSet` presente mas impossivel de converter deve ser tratada
  como falha de coleta, e nao como senha antiga.
- Resultado sem contas elegiveis deve encerrar com codigo `0`, sem enviar
  email.

As falhas devem indicar apenas quantidades e o motivo geral. Nao listar dados
pessoais no console.

## Regra de envio

- Enviar uma mensagem separada para cada conta elegivel.
- No modo normal, usar somente o atributo `mail` daquela conta no campo `To`.
- Com `-TestRecipient`, usar somente o endereco de teste no campo `To`.
- Nao usar `Cc` nesta rotina.
- Aplicar `-Bcc`, quando informado, a cada chamada de `Send-PSPanelEmail`.
- Processar os destinatarios em ordem deterministica por `SamAccountName`.
- Fazer toda a coleta e pre-validacao antes do primeiro envio.
- Em falha SMTP, interromper os envios seguintes, retornar codigo diferente de
  zero e informar apenas quantos envios foram concluidos antes da falha.
- Nao repetir automaticamente uma mensagem cuja confirmacao de entrega seja
  incerta, para evitar duplicidade.

O script deve chamar exclusivamente `Send-PSPanelEmail`. Nao usar
`Send-MailMessage`, `System.Net.Mail.SmtpClient`, Nodemailer diretamente nem
duplicar configuracao SMTP.

## Conteudo do email

### Assunto

Usar um assunto curto, em portugues, por exemplo:

```text
Desenbahia - Nova politica de senhas: realize a troca da sua senha
```

Quando `-TestRecipient` estiver presente, prefixar o assunto com um marcador
inequivoco, por exemplo `[TESTE]`.

### Corpo HTML

A mensagem deve ser institucional, clara e individualizada pelo primeiro nome
ou nome de exibicao, com saudacao generica como fallback. Ela deve informar:

- que a troca e solicitada em razao da nova politica de senhas da Desenbahia;
- quando `ChangeDeadline` for informado, solicitar a troca ate a data
  recebida; quando omitido, nao mencionar data limite nessa frase;
- que a troca deve ser feita em
  `https://trocasenha.desenbahia.ba.gov.br`;
- que e necessario estar conectado a VPN para acessar o endereco;
- que uma senha longa e recomendada, com mais de 14 caracteres;
- que nao devem ser usadas informacoes pessoais obvias, sequencias previsiveis
  ou a mesma senha de outros servicos;
- que, faltando 7 dias para a expiracao, a pessoa recebera um email solicitando
  a troca;
- que, se a senha nao for trocada ate a data de expiracao definida pela
  politica, ela expirara e a pessoa precisara abrir um chamado na Central de
  Servicos de TI em
  `https://centraldeservicos.desenbahia.ba.gov.br`.

O texto nao deve:

- solicitar que a senha seja respondida por email;
- incluir a senha atual, senha temporaria ou qualquer credencial;
- afirmar que a equipe de TI conhece ou pode consultar a senha do usuario;
- incluir `PasswordLastSet`, login ou endereco de email do usuario;
- usar tom ameacador ou afirmar uma data de expiracao individual que nao foi
  calculada pela rotina.

Os dois enderecos devem ser apresentados como links HTTPS visiveis e
clicaveis. O HTML deve usar estilos inline simples e nao depender de
JavaScript, CSS externo, imagens remotas ou acesso ao proprio PS Panel.

Todo valor originado do AD deve receber HTML encoding antes de ser inserido no
corpo. O email deve terminar com o rodape obrigatorio definido em
`docs/patterns.md`, contendo:

```text
Enviado em: dd/MM/aaaa HH:mm:ss
Sistema: PS Panel
Rotina: Enviar-Campanha-TrocaSenha-View.ps1
Servidor: NOME-DO-HOST
```

O hostname deve ser obtido em tempo de execucao com
`[System.Environment]::MachineName`, e todos os valores dinamicos do rodape
devem receber encoding HTML.

## Seguranca e privacidade

- A rotina deve ser somente leitura no AD.
- Nao registrar nomes, logins, emails, DNs ou `PasswordLastSet` individuais em
  `stdout`, `stderr` ou no historico do PS Panel.
- Nao imprimir o corpo HTML, objetos completos do AD, configuracao SMTP ou o
  conteudo de `database/email-settings.json`.
- Nao armazenar lista de destinatarios em arquivo, SQLite ou cache.
- Nao criar CSV ou outro artefato temporario com dados pessoais.
- Rejeitar quebras de linha nos enderecos e no assunto para evitar injecao de
  cabecalhos.
- Aplicar HTML encoding a todos os dados dinamicos.
- Manter a validacao normal do certificado TLS do SMTP.
- Nao adicionar opcao para ignorar certificado.
- Nao modificar `PSPanel.Email.psm1` sem que um defeito reproduzivel seja
  identificado e o aumento de escopo seja aprovado.

## Saida operacional e erros

Em sucesso, a saida deve apresentar somente:

- dominio e PDC Emulator consultados;
- quantidade de contas `.view` habilitadas avaliadas;
- quantidade elegivel pelo criterio configurado em `LastChangeAgeDays`;
- quantidade de mensagens enviadas;
- indicacao de modo normal, teste ou simulacao;
- indicacao booleana de uso de copia oculta, sem mostrar seus enderecos.

Devem encerrar com codigo diferente de zero:

- parametro de teste ou copia oculta invalido;
- modulo `ActiveDirectory` indisponivel;
- falha ao descobrir o dominio ou PDC Emulator;
- falha de autenticacao, autorizacao ou consulta ao AD;
- data presente mas invalida em `PasswordLastSet`;
- conta selecionada sem um unico `mail` valido;
- duplicidade de `mail` no publico elegivel;
- modulo `PSPanel.Email` indisponivel quando houver envio real;
- configuracao SMTP ausente ou invalida;
- falha de DNS, conexao, autenticacao, TLS ou envio SMTP.

As mensagens devem ser claras, em portugues, identificar a etapa geral e nao
expor stack trace, dados pessoais, HTML ou segredos por padrao.

## Fluxo esperado

```text
validar parametros
  -> importar ActiveDirectory
  -> descobrir dominio e PDC Emulator
  -> validar a data limite informativa opcional
  -> capturar horario de referencia e limite de LastChangeAgeDays
  -> consultar usuarios habilitados e atributos necessarios
  -> selecionar logins terminados em .view
  -> selecionar PasswordLastSet ausente ou anterior/igual ao limite
  -> validar integralmente mail e duplicidades
  -> ordenar o publico por SamAccountName
  -> se nao houver elegiveis, imprimir resumo e encerrar com sucesso
  -> se WhatIf, simular os envios sem SMTP e encerrar com sucesso
  -> importar PSPanel.Email pelo caminho relativo ao script
  -> montar cada HTML com encoding e rodape padrao
  -> usar destinatario real ou substitui-lo pelo destinatario de teste
  -> enviar individualmente com Bcc opcional
  -> imprimir resumo operacional seguro
  -> encerrar com codigo 0
```

## Integracao com o PS Panel

O script deve permanecer em `scripts-ps/` para ser descoberto e executado
pelos fluxos manual e de agendamento existentes.

Nao criar rota, controller, view, model, tabela SQLite ou worker. Nao alterar o
parser global de parametros. Quando houver varios enderecos em `-Bcc`,
informa-los sem espacos para compatibilidade com o parser atual, por exemplo:

```text
-Bcc auditoria@exemplo.local;seguranca@exemplo.local
```

## Fora de escopo

- Alterar senhas ou atributos de contas.
- Configurar a politica de senha no Active Directory.
- Calcular ou informar a data individual de expiracao da senha.
- Implementar a notificacao automatica de 7 dias antes da expiracao; esta
  primeira rotina apenas comunica que essa notificacao ocorrera.
- Processar contas cujo login nao termine em `.view`.
- Processar contas desabilitadas ou objetos de computador.
- Usar `UserPrincipalName`, `mail` ou nome de exibicao para decidir o sufixo do
  login; a fonte da regra e `SamAccountName`.
- Enviar anexos, criar dashboard ou persistir resultados.
- Criar lista manual de destinatarios ou fallback quando `mail` estiver vazio.
- Alterar a configuracao SMTP compartilhada.
- Atualizar dependencias, DLLs ou `package-lock.json`.

## Arquivos previstos

```text
scripts-ps/Enviar-Campanha-TrocaSenha-View.ps1
src/config/release.js
```

O modulo abaixo deve ser apenas consumido:

```text
scripts-ps/modules/PSPanel.Email/PSPanel.Email.psm1
```

## Criterios de aceite

- O script existe em `scripts-ps/` e e descoberto pelo PS Panel.
- O comment-based help segue integralmente `docs/patterns.md` e documenta os
  parametros, modos e pre-requisitos.
- A consulta considera somente usuarios habilitados cujo `SamAccountName`
  termine com `.view`, sem diferenciar caixa.
- O horario de referencia e capturado uma vez por execucao.
- `LastChangeAgeDays` possui valor padrao 90 e validacao entre 1 e 3650.
- Uma conta so entra no publico quando `PasswordLastSet` esta ausente ou e
  anterior/igual ao limite configurado.
- Com o padrao, senha alterada ha menos de 90 dias nao gera mensagem.
- O destinatario normal vem exclusivamente do atributo `mail` da conta.
- Toda a selecao e validada antes do primeiro envio.
- `mail` ausente, invalido, multiplo ou duplicado impede o inicio da campanha.
- Cada conta elegivel gera no maximo uma mensagem por execucao.
- `-WhatIf` consulta e calcula o publico, mas nao importa o transporte nem
  envia para qualquer destinatario.
- `-TestRecipient` substitui integralmente o destinatario real de todas as
  mensagens e identifica o conteudo como teste.
- O endereco real do usuario nao aparece em nenhuma parte da mensagem de
  teste.
- `-Bcc` aceita um ou mais enderecos validos e e aplicado a cada mensagem.
- A copia oculta nao aparece no corpo, assunto ou console.
- `ChangeDeadline` aceita somente uma data valida em `dd/MM/aaaa`.
- Quando a data limite e informada, ela aparece na solicitacao de troca.
- Quando a data limite e omitida, o trecho correspondente e suprimido.
- O texto informa que o portal de troca exige conexao com a VPN.
- O texto recomenda senha com mais de 14 caracteres e inclui orientacoes de
  criacao segura.
- O texto explica o aviso sete dias antes da expiracao e a necessidade de
  chamado apos a expiracao quando a troca nao ocorrer.
- Os dois enderecos institucionais usam HTTPS e sao clicaveis.
- Todo dado dinamico inserido no HTML recebe encoding.
- O email inclui o rodape obrigatorio com data, sistema, rotina e hostname.
- O envio usa exclusivamente `Send-PSPanelEmail`.
- Nao existe alteracao no AD nem persistencia do publico selecionado.
- Console e historico contem apenas contagens e resumo seguro.
- Falha de coleta, pre-validacao ou envio retorna codigo diferente de zero.
- O release e incrementado somente quando a task for implementada.

## Testes sugeridos

1. Validar o parse do PowerShell sem consultar AD ou SMTP.
2. Executar com `-WhatIf` e confirmar que o publico e calculado, nenhuma
   conexao SMTP ocorre e nenhuma mensagem e enviada.
3. Validar conta habilitada com login terminado em `.view` e senha alterada ha
   89 dias, confirmando que nao recebe mensagem com o valor padrao.
4. Validar os limites exatos de 90 dias e uma senha mais antiga, confirmando
   elegibilidade, e repetir com outro valor valido em `LastChangeAgeDays`.
5. Validar conta com `PasswordLastSet` ausente.
6. Validar variacoes de caixa no sufixo `.view`.
7. Confirmar que conta desabilitada, computador e login com `.view` fora do
   final nao entram no publico.
8. Validar `mail` ausente, vazio, invalido, multiplo e duplicado, confirmando
   que nenhum envio comeca.
9. Executar com `-TestRecipient` e confirmar que todas as mensagens chegam
   somente ao endereco de teste, com marcacao visivel e sem o endereco real.
10. Executar com `-TestRecipient` e `-Bcc` e confirmar a entrega a ambos os
    destinos explicitamente informados, sem entrega aos usuarios.
11. Validar um e varios enderecos em `-Bcc`, incluindo rejeicao de valor
    invalido e quebra de linha.
12. Conferir o texto, os links HTTPS, a orientacao de VPN, a recomendacao de
    mais de 14 caracteres, a periodicidade anual, o aviso de 7 dias e a Central
    de Servicos de TI.
13. Inserir caracteres especiais no nome de uma conta de homologacao e
    confirmar encoding e renderizacao segura.
14. Confirmar o rodape com data, sistema, rotina e hostname.
15. Simular falha SMTP no primeiro envio e no meio do lote, confirmando
    interrupcao, codigo diferente de zero e contagens sem dados pessoais.
16. Executar sem contas elegiveis e confirmar codigo `0` e ausencia de email.
17. Inspecionar `stdout`, `stderr` e historico para confirmar ausencia de
    nomes, logins, emails, DNs, datas individuais, HTML e segredos.
18. Confirmar que nenhum objeto ou politica do AD foi alterado.
19. Executar pelos fluxos manual e agendado do PS Panel em ambiente de
    homologacao autorizado.

Todos os testes de AD e SMTP devem ocorrer apenas em ambiente autorizado e com
contas de homologacao. Nunca imprimir ou documentar valores reais de `.env` ou
de `database/email-settings.json`.

## Validacao esperada na implementacao

Validar a sintaxe sem executar o script:

```powershell
powershell.exe -NoProfile -Command "$errors = $null; [System.Management.Automation.Language.Parser]::ParseFile((Resolve-Path '.\scripts-ps\Enviar-Campanha-TrocaSenha-View.ps1'), [ref]$null, [ref]$errors) | Out-Null; if ($errors.Count) { $errors | ForEach-Object { Write-Error $_ }; exit 1 }"
```

Validar o arquivo de release:

```powershell
node --check src\config\release.js
```

Quando houver acesso autorizado ao AD e SMTP de homologacao, executar os
testes funcionais sugeridos. A validacao nao deve iniciar nem reutilizar um
servidor web na porta `3000`.

---

## Assinatura da LLM

- Data: 2026-09-04 16:50:15 -03:00
- Modelo: GPT-5
- Versao: nao informado
- Acao: criacao

---

## Resultado da implementacao

- Status: implementada em 2026-09-04.
- Criado `scripts-ps/Enviar-Campanha-TrocaSenha-View.ps1` com consulta somente
  leitura ao AD, selecao de contas `.view` pelo limite de 30 dias,
  pre-validacao integral de `mail` e envio individual pelo modulo
  `PSPanel.Email`.
- Implementados os modos `-WhatIf` e `-TestRecipient`, alem de copia oculta
  opcional por `-Bcc`, sem exposicao de destinatarios individuais na saida.
- Adicionados testes determinísticos para estrutura, selecao, seguranca,
  conteudo institucional, modos de execucao e uso do modulo compartilhado.
- O parser do Windows PowerShell aceitou o script, a simulacao com AD em
  memoria confirmou 2 contas elegiveis sem envio, e a suite completa passou
  com 68 testes.
- O release foi atualizado para `v2026.09.04-072`.

---

## Assinatura da LLM

- Data: 2026-09-04 17:14:14 -03:00
- Modelo: GPT-5
- Versao: nao informado
- Acao: atualizacao

---

## Atualizacao - Relatorio completo opcional

A rotina passa a aceitar o parametro opcional `-ReportRecipient`, com um ou
mais enderecos separados por virgula ou ponto e virgula. Quando o parametro
nao for informado, nenhum relatorio deve ser gerado ou enviado.

Quando solicitado, o relatorio HTML deve ser enviado ao final do processamento
e conter:

- dominio, PDC Emulator, horario de referencia e corte configurado;
- data limite informativa, quando fornecida;
- modo normal ou teste;
- totais de contas avaliadas, elegiveis, enviadas e nao enviadas;
- quantidade de destinatarios em copia oculta, sem revelar seus enderecos;
- uma linha por conta elegivel com login, nome, `PasswordLastSet`, email
  cadastrado, destinatario efetivo e resultado do envio;
- identificacao das contas nao processadas quando uma falha SMTP interromper o
  restante do lote;
- rodape padrao com data, sistema, rotina e servidor.

Todos os dados dinamicos do relatorio devem receber HTML encoding. O relatorio
contem informacao administrativa sensivel, deve ser enviado somente aos
destinatarios explicitamente informados e nao deve ser persistido em CSV,
SQLite ou arquivo temporario.

O parametro `-WhatIf` continua impedindo qualquer envio, inclusive o
relatorio. Uma falha no envio do relatorio deve fazer a rotina terminar com
codigo diferente de zero. Quando a campanha falhar no meio do lote, o script
deve tentar enviar o relatorio solicitado antes de retornar a falha.

## Resultado da atualizacao

- Adicionado `-ReportRecipient` com validacao previa e envio exclusivamente
  pelo modulo `PSPanel.Email`.
- Implementado relatorio HTML detalhado, sem anexos ou persistencia local.
- O resumo operacional informa se o relatorio foi solicitado e enviado.
- A simulacao `-WhatIf` informa a solicitacao, mas nao carrega SMTP nem envia o
  relatorio.
- Validacoes funcionais com AD e email simulados cobriram envio em modo de
  teste, resultado sem contas elegiveis e falha SMTP parcial com tentativa de
  relatorio antes do codigo de saida `1`.
- O parser do Windows PowerShell aceitou o script e a suite completa passou
  com 69 testes.
- O release foi atualizado para `v2026.09.10-073`.

---

## Assinatura da LLM

- Data: 2026-09-10 16:38:39 -03:00
- Modelo: GPT-5
- Versao: nao informado
- Acao: atualizacao

---

## Revisao completa - Parametro WhatIf explicito

A revisao identificou que `SupportsShouldProcess` disponibilizava `-WhatIf`
somente como parametro comum do PowerShell. Embora `$WhatIfPreference` fosse
definida automaticamente nesse contexto, o parametro nao aparecia no PS Panel
porque o parser da aplicacao considera apenas declaracoes presentes em
`param(...)`.

A integracao foi corrigida da seguinte forma:

- removidos `SupportsShouldProcess`, `ConfirmImpact`, `$WhatIfPreference` e
  todas as chamadas a `ShouldProcess`;
- adicionado `[switch]$WhatIf` explicitamente ao bloco `param(...)`;
- o modo de simulacao agora usa somente `$WhatIf.IsPresent`;
- a simulacao calcula e valida todo o publico, contabiliza as mensagens como
  nao enviadas e encerra antes de carregar `PSPanel.Email`;
- o parser real do PS Panel reconhece `WhatIf` como `switch` e gera o argumento
  `-WhatIf` quando o campo e selecionado;
- o filtro do AD passou a restringir no servidor contas habilitadas com
  `SamAccountName` terminado em `.view`, mantendo a verificacao final local.

Foram preservadas as garantias de pre-validacao integral, modo de teste,
copia oculta, relatorio opcional, HTML encoding, interrupcao apos falha SMTP e
ausencia de persistencia local.

## Resultado da revisao

- Parser do Windows PowerShell 5.1: aprovado.
- Descoberta de parametros do PS Panel: `WhatIf` identificado como `switch`.
- Simulacao com AD em memoria: nenhum carregamento ou chamada SMTP.
- Fluxo normal de teste com relatorio: campanha e relatorio enviados pelo
  transporte simulado.
- Release atualizado para `v2026.09.10-074`.

---

## Assinatura da LLM

- Data: 2026-09-10 16:50:33 -03:00
- Modelo: GPT-5
- Versao: nao informado
- Acao: atualizacao

---

## Atualizacao - Limite configuravel e data informativa

A selecao passa a usar o parametro opcional `-LastChangeAgeDays`, com valor
padrao `90` e faixa valida de 1 a 3650 dias. A conta e elegivel quando
`PasswordLastSet` estiver ausente ou for anterior ou igual ao corte calculado.

O parametro opcional `-ChangeDeadline` aceita uma data valida no
formato exato `dd/MM/aaaa`. A data e exclusivamente informativa:

- quando fornecida, o email solicita a troca da senha ate essa data;
- quando omitida, o trecho referente a data e suprimido;
- a data nao interfere na selecao, na expiracao real nem no AD;
- o relatorio completo apresenta a data somente quando ela foi informada.

O texto sobre expiracao esclarece que a data de expiracao e definida pela
politica. A afirmacao anterior sobre troca pelo menos anual foi removida.

## Resultado da atualizacao

- `LastChangeAgeDays` e `ChangeDeadline` sao descobertos pelo parser do
  PS Panel com tipos e valor padrao corretos.
- Datas invalidas sao rejeitadas antes da consulta ao AD.
- O HTML com data, sem data e o relatorio foram validados com transportes
  simulados.
- Release atualizado para `v2026.09.10-075`.

---

## Assinatura da LLM

- Data: 2026-09-10 17:14:42 -03:00
- Modelo: GPT-5
- Versao: nao informado
- Acao: atualizacao

---

## Atualizacao - Nomes de parametros sem ofuscacao

Os parametros publicos que continham a palavra `Password` foram renomeados
para evitar que o mecanismo de protecao do PS Panel os tratasse como dados
secretos:

- `PasswordAgeDays` passou a se chamar `LastChangeAgeDays`;
- `PasswordChangeDeadline` passou a se chamar `ChangeDeadline`.

Os tipos, as validacoes e o comportamento foram preservados. O parametro
`LastChangeAgeDays` continua inteiro, opcional, com valor padrao `90` e faixa
de 1 a 3650. O parametro `ChangeDeadline` continua opcional e aceita uma data
valida no formato exato `dd/MM/aaaa`.

O mecanismo global de ofuscacao nao foi alterado, pois ele deve continuar
protegendo parametros que realmente carreguem senhas ou segredos. Os novos
nomes foram validados pelo parser e pelo formatador de parametros do PS Panel
sem aplicacao da mascara.

## Resultado da atualizacao

- os dois campos permanecem visiveis na interface com seus valores legiveis;
- nao ha parametros publicos com `password` ou `senha` no nome do script;
- o criterio baseado no atributo `PasswordLastSet` do AD permanece inalterado;
- release atualizado para `v2026.09.11-076`.

---

## Assinatura da LLM

- Data: 2026-09-11 09:57:41 -03:00
- Modelo: GPT-5
- Versao: nao informado
- Acao: atualizacao
