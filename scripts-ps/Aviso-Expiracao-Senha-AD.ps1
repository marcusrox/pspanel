#requires -Version 5.1

<#
.SYNOPSIS
    Envia avisos de expiracao de senha do Active Directory pelo PS Panel.
.DESCRIPTION
    Consulta o AD em modo somente leitura e seleciona senhas que expiram exatamente
    nas datas locais correspondentes aos dias de antecedencia informados.
    Ignora contas desabilitadas, sem login,
    sem expiracao calculavel e com senha que nunca expira. Usa o atributo mail.
    Usa SMTP centralizado do PS Panel e envia relatorio ao final, sem gravar arquivos.
    Cada execucao pode reenviar avisos; nao ha deduplicacao entre execucoes.
.PARAMETER DiasAntecedencia
    Lista de inteiros entre 0 e 365 separados por virgula. Padrao: '5,3,1'.
    Aceita um unico dia, como '5'. Valores repetidos sao considerados uma unica vez.
    Com execucao diaria, avisa a 5, 3 e 1 dias do vencimento se a senha nao mudar.
.PARAMETER NomeRemetente
    Nome de exibicao de 1 a 256 caracteres. Padrao: Suporte Desenbahia.
    O endereco do remetente e obtido das configuracoes de email do PS Panel.
.PARAMETER Cc
    Copias separadas por virgula ou ponto e virgula. Padrao: vazio, sem copias.
    Nenhuma copia e enviada quando DestinoTeste e informado.
.PARAMETER DestinoTeste
    Um email opcional que recebe todos os avisos, com assunto identificado como teste.
    Usuarios sem mail no AD continuam ignorados. Padrao: nao informado.
.PARAMETER SearchBase
    DN opcional da base de busca. Padrao: base do dominio atual.
.PARAMETER DestinatarioRelatorio
    Um endereco para receber o resumo e os detalhes de cada aviso no corpo do email.
    Padrao: msouza@desenbahia.ba.gov.br. Recebe o relatorio mesmo sem usuarios
    selecionados ou com falhas individuais. DestinoTeste nao substitui este endereco.
.PARAMETER WhatIf
    Consulta AD e simula os avisos aos usuarios, mas envia o relatorio por email
    para DestinatarioRelatorio, identificado como SIMULACAO.
    Padrao: desativado.
.EXAMPLE
    .\Aviso-Expiracao-Senha-AD.ps1 -WhatIf
.EXAMPLE
    .\Aviso-Expiracao-Senha-AD.ps1 -DiasAntecedencia '5,3,1' -WhatIf
.EXAMPLE
    .\Aviso-Expiracao-Senha-AD.ps1 -DestinoTeste 'teste@example.com'
.EXAMPLE
    .\Aviso-Expiracao-Senha-AD.ps1 -DestinatarioRelatorio 'relatorios@example.com'
.EXAMPLE
    .\Aviso-Expiracao-Senha-AD.ps1 -NomeRemetente 'Equipe de Suporte'
.INPUTS
    Nenhum.
.OUTPUTS
    Diagnostico e resumo no console; relatorio por email, sem arquivos em disco.
    Retorna codigo 1 em falha de envio de aviso, do relatorio ou erro fatal.
    Erros fatais antes do processamento, como falha na consulta AD, impedem o relatorio.
.NOTES
    Requer Windows PowerShell 5.1, modulo ActiveDirectory/RSAT e leitura no AD.
    Envio usa modules/PSPanel.Email/PSPanel.Email.psm1 e SMTP salvo no PS Panel.
    O transporte mantem autenticacao e TLS do modulo. Nao recebe credenciais.
    Falhas registram etapa, tipo e causa em stderr para aparecerem como erro no painel.
    Nao grava logs, configuracoes SMTP, credenciais ou linhas de comando.
#>

[CmdletBinding()]
param(
    [Parameter()]
    [ValidateNotNullOrEmpty()]
    [string]$DiasAntecedencia = '5,3,1',

    [Parameter()]
    [ValidateNotNullOrEmpty()]
    [ValidateLength(1, 256)]
    [ValidatePattern('^[^\r\n]+$')]
    [string]$NomeRemetente = 'Suporte Desenbahia',

    [Parameter()]
    [switch]$WhatIf,

    [Parameter()]
    [string]$Cc = '',

    [Parameter()]
    [string]$DestinoTeste,

    [Parameter()]
    [string]$SearchBase,

    [Parameter()]
    [ValidateNotNullOrEmpty()]
    [ValidatePattern('^[^\s@<>"]+@[^\s@<>"]+\.[^\s@<>"]+$')]
    [string]$DestinatarioRelatorio = 'msouza@desenbahia.ba.gov.br'
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

function Write-ExecutionFailure {
    param(
        [System.Management.Automation.ErrorRecord]$Failure,
        [string]$Stage
    )

    # Nao serializar ErrorRecord/InvocationInfo: podem conter argumentos sensiveis.
    $cause = [string]$Failure.Exception.Message
    $cause = $cause -replace '(?i)(password|senha|token|secret|authorization|credential|credencial|username)\s*[:=]\s*("[^"]*"|''[^'']*''|[^\s;,]+)', '$1=[OCULTO]'
    $cause = $cause -replace '(?i)(AUTH\s+(?:PLAIN|LOGIN|XOAUTH2|OAUTHBEARER))\s+\S+', '$1 [OCULTO]'
    $cause = $cause -replace '[\r\n\t]+', ' '
    if ($cause.Length -gt 1500) { $cause = $cause.Substring(0, 1500) + '...' }
    $detail = 'Etapa: {0} | Tipo: {1} | Linha: {2} | Causa: {3}' -f $Stage, $Failure.Exception.GetType().Name, $Failure.InvocationInfo.ScriptLineNumber, $cause
    [Console]::Error.WriteLine($detail)
    if ($cause -match '(?i)auth|535|5\.7\.|relay|remetente|sender') {
        [Console]::Error.WriteLine('Verifique a autenticacao SMTP e a permissao de envio com o remetente informado nas configuracoes do PS Panel.')
    }
    elseif ($cause -match '(?i)TLS|SSL|certificate|certificado') {
        [Console]::Error.WriteLine('Verifique a cadeia do certificado, o nome do servidor e a compatibilidade TLS. A validacao de certificados permanece ativa.')
    }
    elseif ($cause -match '(?i)timeout|timed out|tempo limite|connect|conexao|host') {
        [Console]::Error.WriteLine('Verifique DNS, conectividade e porta do servico indicado na etapa da falha.')
    }
    return $detail
}

$etapaAtual = 'Validacao dos dias de antecedencia'
trap {
    [void](Write-ExecutionFailure -Failure $_ -Stage $etapaAtual)
    [Console]::Error.WriteLine('Execucao interrompida. O relatorio final pode nao ter sido enviado; consulte a etapa e a causa acima.')
    exit 1
}

# O painel passa a lista como um argumento textual para -File.
$diasAviso = @(
    foreach ($valor in ($DiasAntecedencia -split ',')) {
        $dia = 0
        if ($valor.Trim() -notmatch '^\d+$' -or
            -not [int]::TryParse($valor.Trim(), [ref]$dia) -or
            $dia -lt 0 -or $dia -gt 365) {
            throw 'DiasAntecedencia deve conter inteiros de 0 a 365 separados por virgula, como 5,3,1.'
        }
        $dia
    }
) | Sort-Object -Unique -Descending

$Assunto = 'Sua senha de rede vai expirar'

$CorpoBase = @'
Prezado(a) colaborador(a),

Identificamos que a sua senha da rede irá expirar em breve no que recomendamos a troca o mais breve possível.
Para simplificar o processo de troca de senha, acesse o link abaixo

http://trocasenha.desenbahia.ba.gov.br

Esse acesso somente é possível utilizando a rede da Desenbahia, inclusive remotamente pela VPN.

Caso a sua senha expire, você não conseguirá mais acessar os serviços internos da Desenbahia e também não conseguirá trocar a senha por conta própria. Recomendado uso dos navegadores Firefox, Chrome ou Edge.

Atenciosamente,
Equipe de Suporte de TI


'@

function ConvertFrom-ADFileTime {
    param(
        [Parameter()]
        [AllowNull()]
        [object]$Value
    )

    if ($null -eq $Value) { return $null }

    # Em algumas combinacoes de PowerShell/RSAT o atributo construido
    # msDS-UserPasswordExpiryTimeComputed pode chegar como uma colecao
    # contendo um unico valor. O cast direto [Int64]$Value falha nesse caso.
    $rawValue = $Value

    if ($Value -is [System.Collections.IEnumerable] -and $Value -isnot [string]) {
        $values = @($Value)
        if ($values.Count -eq 0) { return $null }
        $rawValue = $values[0]
    }

    try {
        $fileTime = [Convert]::ToInt64($rawValue, [System.Globalization.CultureInfo]::InvariantCulture)
    }
    catch {
        return $null
    }

    # 0 e Int64.MaxValue significam que nao ha expiracao calculavel.
    if ($fileTime -le 0 -or $fileTime -eq [Int64]::MaxValue) {
        return $null
    }

    try {
        # FILETIME e UTC. Convertemos explicitamente para o horario local
        # antes de comparar somente a parte da data.
        return [DateTime]::FromFileTimeUtc($fileTime).ToLocalTime()
    }
    catch {
        return $null
    }
}


$etapaAtual = 'Carregamento do modulo ActiveDirectory'
Write-Host $etapaAtual
Import-Module ActiveDirectory -ErrorAction Stop
$etapaAtual = 'Carregamento do modulo PSPanel.Email e suas bibliotecas'
Write-Host $etapaAtual
Import-Module (Join-Path $PSScriptRoot 'modules/PSPanel.Email/PSPanel.Email.psm1') -ErrorAction Stop

$agora = Get-Date
$datasAlvo = @($diasAviso | ForEach-Object { $agora.Date.AddDays($_) })
$datasAlvoTexto = ($datasAlvo | ForEach-Object { $_.ToString('dd/MM/yyyy') }) -join ', '

Write-Host "Data de referencia : $($agora.ToString('dd/MM/yyyy HH:mm:ss'))"
Write-Host "Expiracoes procuradas: $datasAlvoTexto"
if ($DestinoTeste) {
    Write-Host "MODO TESTE          : todos os avisos serao enviados somente para $DestinoTeste" -ForegroundColor Yellow
}
if ($WhatIf) {
    Write-Host "WHATIF: avisos simulados; relatorio sera enviado para $DestinatarioRelatorio." -ForegroundColor Yellow
}

$properties = @(
    'DisplayName',
    'SamAccountName',
    'mail',
    'Enabled',
    'PasswordNeverExpires',
    'PasswordLastSet',
    'msDS-UserPasswordExpiryTimeComputed'
)

$getAdParams = @{
    Filter     = '*'
    Properties = $properties
}

if (-not [string]::IsNullOrWhiteSpace($SearchBase)) {
    $getAdParams.SearchBase = $SearchBase
}

Write-Host 'Consultando Active Directory...'
$etapaAtual = 'Consulta de usuarios no Active Directory'
$usuarios = @(Get-ADUser @getAdParams)
$etapaAtual = 'Selecao e diagnostico das expiracoes de senha'

# Mantemos uma lista de avaliados para que, se o resultado for zero,
# o script consiga mostrar onde a selecao esta parando.
$avaliados = [System.Collections.Generic.List[object]]::new()

foreach ($usuario in $usuarios) {
    $motivoIgnorado = $null
    $expiraEm = $null

    if (-not $usuario.Enabled) {
        $motivoIgnorado = 'DESABILITADO'
    }
    elseif ($usuario.PasswordNeverExpires) {
        $motivoIgnorado = 'PASSWORD_NEVER_EXPIRES'
    }
    elseif ([string]::IsNullOrWhiteSpace($usuario.SamAccountName)) {
        $motivoIgnorado = 'SEM_LOGIN'
    }
    else {
        $expiraEm = ConvertFrom-ADFileTime -Value $usuario.'msDS-UserPasswordExpiryTimeComputed'
        if ($null -eq $expiraEm) {
            $motivoIgnorado = 'SEM_EXPIRACAO_CALCULAVEL'
        }
    }

    $avaliados.Add([PSCustomObject]@{
        Usuario       = $usuario
        ExpiraEm      = $expiraEm
        MotivoIgnorado = $motivoIgnorado
    })
}

$selecionados = @(
    $avaliados |
        Where-Object {
            $null -eq $_.MotivoIgnorado -and
            $null -ne $_.ExpiraEm -and
            $_.ExpiraEm.Date -in $datasAlvo
        } |
        ForEach-Object {
            [PSCustomObject]@{
                Nome         = $_.Usuario.DisplayName
                Login        = $_.Usuario.SamAccountName
                ExpiraEm     = $_.ExpiraEm
                Destinatario = $_.Usuario.mail
            }
        }
)

# Diagnostico resumido da consulta ao AD.
$totalHabilitados = @($usuarios | Where-Object Enabled).Count
$totalPasswordNeverExpires = @($avaliados | Where-Object MotivoIgnorado -eq 'PASSWORD_NEVER_EXPIRES').Count
$totalComExpiracao = @($avaliados | Where-Object { $null -eq $_.MotivoIgnorado -and $null -ne $_.ExpiraEm }).Count
$totalSemExpiracao = @($avaliados | Where-Object MotivoIgnorado -eq 'SEM_EXPIRACAO_CALCULAVEL').Count

Write-Host ("Usuarios retornados pelo AD      : {0}" -f $usuarios.Count)
Write-Host ("Usuarios habilitados             : {0}" -f $totalHabilitados)
Write-Host ("PasswordNeverExpires             : {0}" -f $totalPasswordNeverExpires)
Write-Host ("Com expiracao calculada          : {0}" -f $totalComExpiracao)
Write-Host ("Sem expiracao calculavel         : {0}" -f $totalSemExpiracao)

# Se houver expiracoes calculadas, mostra as proximas datas. Isso torna evidente
# se o problema e de conversao ou simplesmente nao ha expiracao na data alvo.
$proximasExpiracoes = @(
    $avaliados |
        Where-Object { $null -ne $_.ExpiraEm -and $_.ExpiraEm.Date -ge $agora.Date } |
        Group-Object { $_.ExpiraEm.ToString('yyyy-MM-dd') } |
        Sort-Object Name |
        Select-Object -First 10
)

if ($proximasExpiracoes.Count -gt 0) {
    Write-Host ''
    Write-Host 'Proximas datas de expiracao calculadas:'
    foreach ($grupo in $proximasExpiracoes) {
        $dataGrupo = $grupo.Group[0].ExpiraEm.Date
        Write-Host ("  {0} : {1} usuario(s)" -f $dataGrupo.ToString('dd/MM/yyyy'), $grupo.Count)
    }
    Write-Host ''
}
elseif ($totalComExpiracao -eq 0) {
    Write-Warning 'Nenhum usuario elegivel retornou msDS-UserPasswordExpiryTimeComputed valido.'

    try {
        $politicaDominio = Get-ADDefaultDomainPasswordPolicy
        Write-Host ("Politica padrao - MaxPasswordAge : {0}" -f $politicaDominio.MaxPasswordAge)
        Write-Host ("Politica padrao - MinPasswordAge : {0}" -f $politicaDominio.MinPasswordAge)
        if ($politicaDominio.MaxPasswordAge -eq [TimeSpan]::Zero) {
            Write-Warning 'A politica padrao do dominio esta configurada sem expiracao de senha (MaxPasswordAge = 0).'
        }
    }
    catch {
        Write-Warning ("Nao foi possivel consultar Get-ADDefaultDomainPasswordPolicy: {0}" -f $_.Exception.Message)
    }
}

$selecionados = @($selecionados | Sort-Object Login)
Write-Host ("Usuarios encontrados : {0}" -f $selecionados.Count)

$log = [System.Collections.Generic.List[object]]::new()

foreach ($item in $selecionados) {
    $etapaAtual = 'Processamento de aviso de expiracao'
    $destinatarioReal = $item.Destinatario
    $destinatarioEnvio = if ($DestinoTeste) { $DestinoTeste } else { $destinatarioReal }

    # Para evitar envio involuntario ao CC real durante simulacao para um destinatario de teste.
    $ccEnvio = if ($DestinoTeste) { $null } else { $Cc }
    $assuntoEnvio = if ($DestinoTeste) {
        "[TESTE - destinatario original: $destinatarioReal] $Assunto"
    }
    else {
        $Assunto
    }

    $status = 'NAO_ENVIADO'
    $erro = $null

    if ([string]::IsNullOrWhiteSpace($destinatarioReal)) {
        $status = 'SEM_EMAIL_AD'
        $erro = 'O atributo mail do usuario no Active Directory nao esta preenchido.'
        Write-Warning ("Usuario {0} sem atributo mail preenchido no AD. E-mail nao enviado." -f $item.Login)

        $log.Add([PSCustomObject]@{
            DataHora          = (Get-Date).ToString('o')
            Nome              = $item.Nome
            Login             = $item.Login
            ExpiracaoSenha    = $item.ExpiraEm.ToString('o')
            DestinatarioReal  = $destinatarioReal
            DestinatarioEnvio = $null
            Cc                = $null
            Status            = $status
            Erro              = $erro
        })
        continue
    }

    try {
        $descricao = "Aviso para $($item.Login) <$destinatarioEnvio>"

        if (-not $WhatIf) {
            $Corpo = @"
$CorpoBase

Enviado em: $((Get-Date).ToString('dd/MM/yyyy HH:mm:ss'))
Sistema: PS Panel
Rotina: $([System.IO.Path]::GetFileName($PSCommandPath))
Servidor: $([System.Environment]::MachineName)
"@
            $etapaAtual = 'Envio de aviso individual por email'
            Write-Host "Enviando aviso para $destinatarioEnvio..."
            Send-PSPanelEmail -FromName $NomeRemetente -To $destinatarioEnvio -Cc $ccEnvio -Subject $assuntoEnvio -Body $Corpo -ErrorAction Stop

            $status = if ($DestinoTeste) { 'ENVIADO_TESTE' } else { 'ENVIADO' }
            Write-Host ("OK   {0,-25} {1} -> {2}" -f $item.Login, $item.ExpiraEm.ToString('dd/MM/yyyy'), $destinatarioEnvio)
        }
        else {
            $status = 'SIMULADO'
        }
    }
    catch {
        $status = 'ERRO'
        $erro = Write-ExecutionFailure -Failure $_ -Stage $etapaAtual
    }

    $log.Add([PSCustomObject]@{
        DataHora          = (Get-Date).ToString('o')
        Nome              = $item.Nome
        Login             = $item.Login
        ExpiracaoSenha    = $item.ExpiraEm.ToString('o')
        DestinatarioReal  = $destinatarioReal
        DestinatarioEnvio = $destinatarioEnvio
        Cc                = $ccEnvio
        Status            = $status
        Erro              = $erro
    })
}

if ($log.Count -eq 0) {
    $log.Add([PSCustomObject]@{
        DataHora          = (Get-Date).ToString('o')
        Nome              = $null
        Login             = $null
        ExpiracaoSenha    = $null
        DestinatarioReal  = $null
        DestinatarioEnvio = $null
        Cc                = $null
        Status            = 'NENHUM_USUARIO_ENCONTRADO'
        Erro              = $null
    })
}

$enviados = @($log | Where-Object Status -in @('ENVIADO', 'ENVIADO_TESTE')).Count
$erros = @($log | Where-Object Status -eq 'ERRO').Count
$simulados = @($log | Where-Object Status -eq 'SIMULADO').Count
$semEmail = @($log | Where-Object Status -eq 'SEM_EMAIL_AD').Count

Write-Host ''
Write-Host 'Resumo:'
Write-Host "  Encontrados : $($selecionados.Count)"
Write-Host "  Enviados    : $enviados"
Write-Host "  Simulados   : $simulados"
Write-Host "  Sem e-mail  : $semEmail"
Write-Host "  Erros       : $erros"

$falhaRelatorio = $false
$etapaAtual = 'Montagem do relatorio final'
try {
    function ConvertTo-ReportText {
        param([AllowNull()][object]$Value)
        if ([string]::IsNullOrWhiteSpace([string]$Value)) { return '&mdash;' }
        return [System.Net.WebUtility]::HtmlEncode([string]$Value)
    }
    function Format-ReportDate {
        param([AllowNull()][object]$Value)
        if ([string]::IsNullOrWhiteSpace([string]$Value)) { return '&mdash;' }
        return ConvertTo-ReportText ([datetimeoffset]::Parse([string]$Value).ToString('dd/MM/yyyy HH:mm'))
    }
    # Layout em tabelas e estilos inline para clientes de email. Todo dado externo e escapado.
    $linhas = [System.Collections.Generic.List[string]]::new()
    $indice = 0
    foreach ($registro in $log) {
        if ($registro.Status -eq 'NENHUM_USUARIO_ENCONTRADO') { continue }
        $fundo = if ($indice % 2 -eq 0) { '#ffffff' } else { '#f8fafc' }
        $indice++
        $corStatus = '#475569'
        $rotuloStatus = switch ($registro.Status) {
            'ENVIADO' { $corStatus = '#166534'; 'Enviado' }
            'ENVIADO_TESTE' { $corStatus = '#1d4ed8'; 'Enviado em teste' }
            'SIMULADO' { $corStatus = '#92400e'; 'Simulado' }
            'SEM_EMAIL_AD' { $corStatus = '#92400e'; 'Sem email no AD' }
            'ERRO' { $corStatus = '#b91c1c'; 'Falha no envio' }
            default { 'Não enviado' }
        }
        $detalhesDestino = ''
        if ($registro.DestinatarioEnvio -and $registro.DestinatarioEnvio -ne $registro.DestinatarioReal) {
            $detalhesDestino += "<br><span style='color:#64748b'>Destino de teste:</span><br>$(ConvertTo-ReportText $registro.DestinatarioEnvio)"
        }
        if ($registro.Cc) { $detalhesDestino += "<br><span style='color:#64748b'>CC:</span> $(ConvertTo-ReportText $registro.Cc)" }
        $linhas.Add(@"
<tr bgcolor="$fundo">
<td style="padding:16px 12px;border-bottom:1px solid #e2e8f0;vertical-align:top;word-wrap:break-word"><strong>$(ConvertTo-ReportText $registro.Nome)</strong><br><span style="color:#64748b;font-size:12px">$(ConvertTo-ReportText $registro.Login)</span></td>
<td style="padding:16px 12px;border-bottom:1px solid #e2e8f0;vertical-align:top">$(Format-ReportDate $registro.ExpiracaoSenha)</td>
<td style="padding:16px 12px;border-bottom:1px solid #e2e8f0;vertical-align:top;word-break:break-all">$(ConvertTo-ReportText $registro.DestinatarioReal)$detalhesDestino</td>
<td style="padding:16px 12px;border-bottom:1px solid #e2e8f0;vertical-align:top"><strong style="color:$corStatus">$rotuloStatus</strong><br><span style="font-size:11px;color:#64748b">$(Format-ReportDate $registro.DataHora)</span></td>
</tr>
"@)
        if ($registro.Erro) {
            $linhas.Add("<tr><td colspan='4' style='padding:12px 16px;background:#fff7ed;color:#9a3412;border-bottom:1px solid #fed7aa;word-break:break-word'><strong>Detalhe:</strong> $(ConvertTo-ReportText $registro.Erro)</td></tr>")
        }
    }
    if ($linhas.Count -eq 0) {
        $linhas.Add('<tr><td colspan="4" style="padding:28px 16px;text-align:center;color:#64748b">Nenhum usuário com vencimento nas datas selecionadas.</td></tr>')
    }
    $tabela = $linhas -join "`n"
    $modo = if ($WhatIf) { 'SIMULACAO' } elseif ($DestinoTeste) { 'TESTE' } else { 'PRODUCAO' }
    $avisoModo = if ($WhatIf) { 'SIMULAÇÃO · Nenhum aviso foi enviado aos usuários. Este relatório foi enviado normalmente.' } elseif ($DestinoTeste) { 'TESTE · Os avisos foram direcionados ao destinatário de teste.' } else { 'PRODUÇÃO · Confira abaixo o resultado dos avisos aos usuários.' }
    $corpoRelatorio = @"
<!DOCTYPE html>
<html lang="pt-BR"><head><meta charset="utf-8"><title>Relatorio de expiracao de senha</title></head>
<body style="margin:0;padding:0;background:#f1f5f9;color:#334155;font-family:Arial,Helvetica,sans-serif">
<table role="presentation" width="100%" cellspacing="0" cellpadding="0" style="background:#f1f5f9"><tr><td align="center" style="padding:24px 12px">
<table role="presentation" width="900" cellspacing="0" cellpadding="0" style="width:100%;max-width:900px;background:#ffffff;border:1px solid #e2e8f0">
<tr><td bgcolor="#16324f" style="padding:28px;color:#ffffff">
<div style="font-size:12px;letter-spacing:2px;color:#b6d8ed">PS PANEL · ACTIVE DIRECTORY</div>
<h1 style="margin:10px 0 6px;font-size:26px;line-height:34px;font-weight:700">Avisos de expiração de senha</h1>
<div style="font-size:14px;color:#d6e5ef">Relatório de execução · $($agora.ToString('dd/MM/yyyy HH:mm'))</div>
</td></tr>
<tr><td style="padding:16px 28px;background:#eff6ff;color:#1e40af;font-size:13px;line-height:20px">$avisoModo</td></tr>
<tr><td style="padding:24px 28px 12px">
<table role="presentation" width="100%" cellspacing="0" cellpadding="0" style="table-layout:fixed;text-align:center">
<tr>
<td style="padding:14px 4px;background:#f1f5f9"><strong style="font-size:28px;color:#16324f">$($selecionados.Count)</strong><br><span style="font-size:12px">Encontrados</span></td>
<td style="padding:14px 4px;background:#f0fdf4"><strong style="font-size:28px;color:#166534">$enviados</strong><br><span style="font-size:12px">Enviados</span></td>
<td style="padding:14px 4px;background:#fffbeb"><strong style="font-size:28px;color:#92400e">$simulados</strong><br><span style="font-size:12px">Simulados</span></td>
<td style="padding:14px 4px;background:#fef2f2"><strong style="font-size:28px;color:#b91c1c">$erros</strong><br><span style="font-size:12px">Erros de envio</span></td>
</tr></table>
<p style="font-size:13px;line-height:22px;color:#64748b;margin:16px 0 0">Usuários consultados: <strong style="color:#334155">$($usuarios.Count)</strong> &nbsp;·&nbsp; Sem email no AD: <strong style="color:#334155">$semEmail</strong><br>
Datas de vencimento: <strong style="color:#334155">$datasAlvoTexto</strong></p>
</td></tr>
<tr><td style="padding:12px 28px 28px">
<h2 style="font-size:17px;color:#16324f;margin:8px 0 14px">Detalhamento dos avisos</h2>
<table width="100%" cellspacing="0" cellpadding="0" style="border-collapse:collapse;table-layout:fixed;font-size:13px;line-height:20px;border:1px solid #e2e8f0">
<tr bgcolor="#eaf0f6" style="color:#16324f;text-align:left">
<th scope="col" width="25%" style="padding:12px">Colaborador / login</th>
<th scope="col" width="18%" style="padding:12px">Vencimento</th>
<th scope="col" width="35%" style="padding:12px">Destinatário</th>
<th scope="col" width="22%" style="padding:12px">Resultado / horário</th></tr>
$tabela
</table></td></tr>
<tr><td style="padding:20px 28px;background:#f8fafc;border-top:1px solid #e2e8f0;font-size:11px;line-height:19px;color:#64748b">
Enviado em: <strong>$([System.Net.WebUtility]::HtmlEncode((Get-Date).ToString('dd/MM/yyyy HH:mm:ss')))</strong><br>
Sistema: <strong>PS Panel</strong><br>
Rotina: <strong>$([System.Net.WebUtility]::HtmlEncode([System.IO.Path]::GetFileName($PSCommandPath)))</strong><br>
Servidor: <strong>$([System.Net.WebUtility]::HtmlEncode([System.Environment]::MachineName))</strong>
</td></tr></table>
</td></tr></table></body></html>
"@
    $etapaAtual = 'Envio do relatorio final por email'
    Write-Host "Enviando relatorio para $DestinatarioRelatorio..."
    Send-PSPanelEmail -FromName $NomeRemetente -To $DestinatarioRelatorio -Subject "[$modo] Relatorio de avisos de expiracao de senha" -Body $corpoRelatorio -BodyAsHtml -ErrorAction Stop
    Write-Host "Relatorio enviado para $DestinatarioRelatorio."
}
catch {
    $falhaRelatorio = $true
    [void](Write-ExecutionFailure -Failure $_ -Stage $etapaAtual)
}

if ($erros -gt 0 -or $falhaRelatorio) {
    [Console]::Error.WriteLine("Execucao concluida com falhas: $erros aviso(s) com erro; falha no relatorio: $falhaRelatorio. Consulte as causas acima.")
    exit 1
}
Write-Host 'Execucao concluida com sucesso; relatorio final enviado.'
