#requires -Version 5.1

<#
.SYNOPSIS
    Envia a campanha de troca de senha para colaboradores com login terminado em .view.

.DESCRIPTION
    Consulta usuarios habilitados do Active Directory no PDC Emulator do dominio atual,
    seleciona contas cujo SamAccountName termina em .view e cuja senha nao foi alterada
    dentro do limite configurado, valida todo o publico e envia uma mensagem HTML individual.
    A rotina e somente leitura no AD e usa o modulo compartilhado PSPanel.Email.

.PARAMETER TestRecipient
    Endereco opcional que substitui o destinatario real em todas as mensagens. O assunto
    e o corpo identificam claramente o modo de teste. Aceita exatamente um endereco.

.PARAMETER Bcc
    Um ou mais destinatarios opcionais em copia oculta. Enderecos em uma unica string
    podem ser separados por virgula ou ponto e virgula e sao aplicados a cada mensagem.

.PARAMETER ReportRecipient
    Um ou mais destinatarios opcionais do relatorio completo da execucao. Quando omitido,
    nenhum relatorio e enviado. O relatorio nao e enviado durante uma execucao com -WhatIf.

.PARAMETER LastChangeAgeDays
    Quantidade minima de dias desde a ultima troca para tornar a conta elegivel. O valor
    padrao e 90 dias e somente inteiros entre 1 e 3650 sao aceitos.

.PARAMETER ChangeDeadline
    Data limite meramente informativa exibida na mensagem, no formato exato dd/MM/aaaa.
    Quando omitida, o trecho referente a data limite e suprimido da mensagem.

.PARAMETER WhatIf
    Consulta o AD, valida e calcula o publico elegivel, mas nao carrega o transporte SMTP
    nem envia mensagens ao usuario, ao destinatario de teste ou a copia oculta.

.EXAMPLE
    .\Enviar-Campanha-TrocaSenha-View.ps1 -WhatIf

    Consulta o AD, calcula o publico elegivel e simula os envios sem carregar o transporte SMTP.

.EXAMPLE
    .\Enviar-Campanha-TrocaSenha-View.ps1 -TestRecipient 'teste@exemplo.local' -ChangeDeadline '30/09/2026' -Bcc 'auditoria@exemplo.local' -ReportRecipient 'gestao@exemplo.local'

    Redireciona as mensagens, inclui a copia oculta e envia o relatorio completo ao final.

.INPUTS
    Nenhum. O script nao aceita objetos pelo pipeline.

.OUTPUTS
    Resumo operacional com dominio, PDC Emulator, contagens e modo de execucao.

.NOTES
    Requer Windows PowerShell 5.1 ou superior, modulo ActiveDirectory, permissao de leitura
    no dominio e configuracao SMTP valida no PS Panel. Envios reais usam exclusivamente
    scripts-ps/modules/PSPanel.Email/PSPanel.Email.psm1. O script nao altera objetos do AD.
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory = $false)]
    [string]$TestRecipient,

    [Parameter(Mandatory = $false)]
    [string[]]$Bcc,

    [Parameter(Mandatory = $false)]
    [string[]]$ReportRecipient,

    [Parameter(Mandatory = $false)]
    [ValidateRange(1, 3650)]
    [int]$LastChangeAgeDays = 90,

    [Parameter(Mandatory = $false)]
    [string]$ChangeDeadline,

    [Parameter(Mandatory = $false)]
    [switch]$WhatIf
)

Set-StrictMode -Version 2.0
$ErrorActionPreference = 'Stop'

$script:AccountSuffix = '.view'
$script:RoutineName = 'Enviar-Campanha-TrocaSenha-View.ps1'
$referenceTime = Get-Date
$lastChangeCutoff = $referenceTime.AddDays(-$LastChangeAgeDays)

function ConvertTo-HtmlEncodedText {
    param(
        [Parameter(Mandatory = $false)]
        [AllowNull()]
        [object]$Value,

        [Parameter(Mandatory = $false)]
        [string]$Fallback = ''
    )

    $text = if ($null -eq $Value) { '' } else { [string]$Value }
    if ([string]::IsNullOrWhiteSpace($text)) {
        $text = $Fallback
    }

    return [System.Net.WebUtility]::HtmlEncode($text)
}

function ConvertTo-ValidatedMailAddresses {
    param(
        [Parameter(Mandatory = $false)]
        [AllowNull()]
        [string[]]$Addresses,

        [Parameter(Mandatory = $true)]
        [string]$FieldName,

        [Parameter(Mandatory = $false)]
        [switch]$RequireExactlyOne
    )

    $result = [System.Collections.Generic.List[string]]::new()
    $uniqueAddresses = [System.Collections.Generic.HashSet[string]]::new(
        [System.StringComparer]::OrdinalIgnoreCase
    )

    foreach ($addressGroup in @($Addresses)) {
        if ($null -eq $addressGroup) {
            continue
        }

        foreach ($candidate in ([string]$addressGroup -split '[;,]')) {
            $address = $candidate.Trim()
            if ([string]::IsNullOrWhiteSpace($address)) {
                continue
            }
            if ($address -match '[\r\n]') {
                throw "O parametro $FieldName contem quebra de linha."
            }
            if ($address -notmatch '^[^\s@<>"(),;:]+@[^\s@<>"(),;:]+\.[^\s@<>"(),;:]+$') {
                throw "O parametro $FieldName contem endereco de email invalido."
            }

            try {
                $mailAddress = [System.Net.Mail.MailAddress]::new($address)
            }
            catch {
                throw "O parametro $FieldName contem endereco de email invalido."
            }

            if ($mailAddress.Address -ne $address) {
                throw "O parametro $FieldName deve conter somente enderecos de email."
            }
            if (-not $uniqueAddresses.Add($address)) {
                throw "O parametro $FieldName contem endereco duplicado."
            }

            $result.Add($address)
        }
    }

    if ($RequireExactlyOne -and $result.Count -ne 1) {
        throw "O parametro $FieldName deve conter exatamente um endereco de email."
    }
    if (-not $RequireExactlyOne -and $result.Count -gt 99) {
        throw "O parametro $FieldName excede o limite de 99 destinatarios."
    }

    return $result.ToArray()
}

function ConvertTo-PasswordLastSetDate {
    param(
        [Parameter(Mandatory = $false)]
        [AllowNull()]
        [object]$Value
    )

    if ($null -eq $Value -or [string]::IsNullOrWhiteSpace([string]$Value)) {
        return $null
    }

    try {
        return [datetime]$Value
    }
    catch {
        throw 'Foi encontrada uma data PasswordLastSet invalida durante a coleta.'
    }
}

function Get-CampaignGreetingName {
    param(
        [Parameter(Mandatory = $true)]
        [object]$Account
    )

    if (-not [string]::IsNullOrWhiteSpace([string]$Account.GivenName)) {
        return ([string]$Account.GivenName).Trim()
    }
    if (-not [string]::IsNullOrWhiteSpace([string]$Account.DisplayName)) {
        return ([string]$Account.DisplayName).Trim()
    }

    return 'colaborador(a)'
}

function New-PasswordCampaignHtml {
    param(
        [Parameter(Mandatory = $true)]
        [object]$Account,

        [Parameter(Mandatory = $true)]
        [datetime]$SentAt,

        [Parameter(Mandatory = $false)]
        [AllowEmptyString()]
        [string]$ChangeDeadlineText = '',

        [Parameter(Mandatory = $false)]
        [switch]$TestMode
    )

    $greetingName = ConvertTo-HtmlEncodedText (Get-CampaignGreetingName -Account $Account) 'colaborador(a)'
    $sentAtText = ConvertTo-HtmlEncodedText $SentAt.ToString('dd/MM/yyyy HH:mm:ss')
    $routineName = ConvertTo-HtmlEncodedText $script:RoutineName
    $testBanner = if ($TestMode) {
        '<div style="margin:0 0 20px;padding:12px;border:2px solid #b45309;background:#fff7ed;color:#7c2d12;font-weight:bold;">MENSAGEM DE TESTE - nenhuma entrega foi feita ao destinat&aacute;rio original.</div>'
    }
    else {
        ''
    }
    $deadlineSuffix = if ([string]::IsNullOrWhiteSpace($ChangeDeadlineText)) {
        ''
    }
    else {
        " at&eacute; a data <strong>$(ConvertTo-HtmlEncodedText $ChangeDeadlineText)</strong>"
    }

    return @"
<!DOCTYPE html>
<html lang="pt-BR">
<body style="margin:0;padding:24px;background:#f3f4f6;font-family:Arial,sans-serif;color:#1f2937;">
  <div style="max-width:680px;margin:0 auto;background:#ffffff;border:1px solid #d1d5db;border-radius:8px;padding:28px;">
    $testBanner
    <h1 style="margin:0 0 20px;font-size:24px;color:#123b63;">Nova pol&iacute;tica de senhas da Desenbahia</h1>
    <p>Ol&aacute;, <strong>$greetingName</strong>.</p>
    <p>Em raz&atilde;o da nova pol&iacute;tica de senhas da Desenbahia, solicitamos que voc&ecirc; realize a troca da sua senha$deadlineSuffix.</p>
    <p>Para fazer a troca, esteja conectado(a) &agrave; VPN e acesse:</p>
    <p style="margin:20px 0;"><a href="https://trocasenha.desenbahia.ba.gov.br" style="color:#075985;font-weight:bold;">https://trocasenha.desenbahia.ba.gov.br</a></p>
    <h2 style="margin:24px 0 12px;font-size:18px;color:#123b63;">Como criar uma senha mais segura</h2>
    <ul style="padding-left:22px;line-height:1.6;">
      <li>Prefira uma senha longa, com mais de 14 caracteres.</li>
      <li>N&atilde;o use informa&ccedil;&otilde;es pessoais &oacute;bvias ou sequ&ecirc;ncias previs&iacute;veis.</li>
      <li>N&atilde;o reutilize a mesma senha de outros servi&ccedil;os.</li>
    </ul>
    <p>Quando faltarem 7 dias para a expira&ccedil;&atilde;o da senha, voc&ecirc; receber&aacute; um email solicitando a troca.</p>
    <p>Se a senha n&atilde;o for trocada at&eacute; a data de expira&ccedil;&atilde;o (definida pela pol&iacute;tica), ela expirar&aacute; e ser&aacute; necess&aacute;rio abrir um chamado na Central de Servi&ccedil;os de TI:</p>
    <p style="margin:20px 0;"><a href="https://centraldeservicos.desenbahia.ba.gov.br" style="color:#075985;font-weight:bold;">https://centraldeservicos.desenbahia.ba.gov.br</a></p>
    <p style="margin-top:24px;">Nunca envie sua senha por email. A equipe de TI n&atilde;o solicitar&aacute; sua senha por mensagem.</p>
    <div style="margin-top:28px;padding-top:16px;border-top:1px solid #d1d5db;color:#4b5563;font-size:12px;line-height:1.6;">
      Enviado em: <strong>$sentAtText</strong><br>
      Sistema: <strong>PS Panel</strong><br>
      Rotina: <strong>$routineName</strong><br>
      Servidor: <strong>$(ConvertTo-HtmlEncodedText ([System.Environment]::MachineName))</strong>
    </div>
  </div>
</body>
</html>
"@
}

function New-CampaignReportHtml {
    param(
        [Parameter(Mandatory = $true)]
        [AllowEmptyCollection()]
        [object[]]$Results,

        [Parameter(Mandatory = $true)]
        [string]$DomainName,

        [Parameter(Mandatory = $true)]
        [string]$PdcEmulator,

        [Parameter(Mandatory = $true)]
        [datetime]$ReferenceTime,

        [Parameter(Mandatory = $true)]
        [datetime]$LastChangeCutoff,

        [Parameter(Mandatory = $true)]
        [int]$LastChangeAgeDays,

        [Parameter(Mandatory = $false)]
        [AllowEmptyString()]
        [string]$ChangeDeadlineText = '',

        [Parameter(Mandatory = $true)]
        [int]$EvaluatedCount,

        [Parameter(Mandatory = $true)]
        [int]$EligibleCount,

        [Parameter(Mandatory = $true)]
        [int]$SentCount,

        [Parameter(Mandatory = $true)]
        [int]$SkippedCount,

        [Parameter(Mandatory = $true)]
        [ValidateSet('normal', 'teste')]
        [string]$Mode,

        [Parameter(Mandatory = $true)]
        [int]$BccCount,

        [Parameter(Mandatory = $true)]
        [datetime]$SentAt
    )

    $rows = [System.Text.StringBuilder]::new()
    if ($Results.Count -eq 0) {
        [void]$rows.Append('<tr><td colspan="7" style="padding:10px;border:1px solid #d1d5db;text-align:center;">Nenhuma conta eleg&iacute;vel.</td></tr>')
    }
    else {
        $ordinal = 0
        foreach ($result in $Results) {
            $ordinal++
            $passwordLastSetText = if ($null -eq $result.PasswordLastSet) {
                'Nunca definida'
            }
            else {
                ([datetime]$result.PasswordLastSet).ToString('dd/MM/yyyy HH:mm:ss')
            }

            [void]$rows.Append('<tr>')
            [void]$rows.Append(('<td style="padding:8px;border:1px solid #d1d5db;">{0}</td>' -f $ordinal))
            [void]$rows.Append(('<td style="padding:8px;border:1px solid #d1d5db;">{0}</td>' -f (ConvertTo-HtmlEncodedText $result.SamAccountName)))
            [void]$rows.Append(('<td style="padding:8px;border:1px solid #d1d5db;">{0}</td>' -f (ConvertTo-HtmlEncodedText $result.DisplayName 'Nao informado')))
            [void]$rows.Append(('<td style="padding:8px;border:1px solid #d1d5db;">{0}</td>' -f (ConvertTo-HtmlEncodedText $passwordLastSetText)))
            [void]$rows.Append(('<td style="padding:8px;border:1px solid #d1d5db;">{0}</td>' -f (ConvertTo-HtmlEncodedText $result.RealMail)))
            [void]$rows.Append(('<td style="padding:8px;border:1px solid #d1d5db;">{0}</td>' -f (ConvertTo-HtmlEncodedText $result.EffectiveRecipient)))
            [void]$rows.Append(('<td style="padding:8px;border:1px solid #d1d5db;">{0}</td>' -f (ConvertTo-HtmlEncodedText $result.Status)))
            [void]$rows.Append('</tr>')
        }
    }

    $domainText = ConvertTo-HtmlEncodedText $DomainName
    $pdcText = ConvertTo-HtmlEncodedText $PdcEmulator
    $modeText = ConvertTo-HtmlEncodedText $Mode
    $referenceText = ConvertTo-HtmlEncodedText $ReferenceTime.ToString('dd/MM/yyyy HH:mm:ss')
    $cutoffText = ConvertTo-HtmlEncodedText $LastChangeCutoff.ToString('dd/MM/yyyy HH:mm:ss')
    $sentAtText = ConvertTo-HtmlEncodedText $SentAt.ToString('dd/MM/yyyy HH:mm:ss')
    $routineName = ConvertTo-HtmlEncodedText $script:RoutineName
    $deadlineRow = if ([string]::IsNullOrWhiteSpace($ChangeDeadlineText)) {
        ''
    }
    else {
        '<tr><td style="padding:5px 14px 5px 0;"><strong>Data limite informativa:</strong></td><td>{0}</td></tr>' -f (ConvertTo-HtmlEncodedText $ChangeDeadlineText)
    }

    return @"
<!DOCTYPE html>
<html lang="pt-BR">
<body style="margin:0;padding:24px;background:#f3f4f6;font-family:Arial,sans-serif;color:#1f2937;">
  <div style="max-width:1100px;margin:0 auto;background:#ffffff;border:1px solid #d1d5db;border-radius:8px;padding:28px;">
    <h1 style="margin:0 0 20px;font-size:24px;color:#123b63;">Relat&oacute;rio da campanha de troca de senha - View</h1>
    <table style="border-collapse:collapse;margin-bottom:24px;">
      <tr><td style="padding:5px 14px 5px 0;"><strong>Dom&iacute;nio:</strong></td><td>$domainText</td></tr>
      <tr><td style="padding:5px 14px 5px 0;"><strong>PDC Emulator:</strong></td><td>$pdcText</td></tr>
      <tr><td style="padding:5px 14px 5px 0;"><strong>Refer&ecirc;ncia:</strong></td><td>$referenceText</td></tr>
      <tr><td style="padding:5px 14px 5px 0;"><strong>Corte de $LastChangeAgeDays dias:</strong></td><td>$cutoffText</td></tr>
      $deadlineRow
      <tr><td style="padding:5px 14px 5px 0;"><strong>Modo:</strong></td><td>$modeText</td></tr>
      <tr><td style="padding:5px 14px 5px 0;"><strong>Contas .view avaliadas:</strong></td><td>$EvaluatedCount</td></tr>
      <tr><td style="padding:5px 14px 5px 0;"><strong>Contas eleg&iacute;veis:</strong></td><td>$EligibleCount</td></tr>
      <tr><td style="padding:5px 14px 5px 0;"><strong>Mensagens enviadas:</strong></td><td>$SentCount</td></tr>
      <tr><td style="padding:5px 14px 5px 0;"><strong>Mensagens n&atilde;o enviadas:</strong></td><td>$SkippedCount</td></tr>
      <tr><td style="padding:5px 14px 5px 0;"><strong>Destinat&aacute;rios em Bcc por mensagem:</strong></td><td>$BccCount</td></tr>
    </table>
    <h2 style="font-size:18px;color:#123b63;">Detalhamento das contas eleg&iacute;veis</h2>
    <div style="overflow-x:auto;">
      <table style="width:100%;border-collapse:collapse;font-size:12px;">
        <thead>
          <tr style="background:#e5e7eb;">
            <th style="padding:8px;border:1px solid #d1d5db;">#</th>
            <th style="padding:8px;border:1px solid #d1d5db;">Login</th>
            <th style="padding:8px;border:1px solid #d1d5db;">Nome</th>
            <th style="padding:8px;border:1px solid #d1d5db;">PasswordLastSet</th>
            <th style="padding:8px;border:1px solid #d1d5db;">Email cadastrado</th>
            <th style="padding:8px;border:1px solid #d1d5db;">Destinat&aacute;rio efetivo</th>
            <th style="padding:8px;border:1px solid #d1d5db;">Resultado</th>
          </tr>
        </thead>
        <tbody>$($rows.ToString())</tbody>
      </table>
    </div>
    <p style="margin-top:20px;font-size:12px;color:#4b5563;">Este relat&oacute;rio cont&eacute;m dados administrativos sens&iacute;veis e deve ser tratado conforme as regras internas de acesso &agrave; informa&ccedil;&atilde;o.</p>
    <div style="margin-top:28px;padding-top:16px;border-top:1px solid #d1d5db;color:#4b5563;font-size:12px;line-height:1.6;">
      Enviado em: <strong>$sentAtText</strong><br>
      Sistema: <strong>PS Panel</strong><br>
      Rotina: <strong>$routineName</strong><br>
      Servidor: <strong>$(ConvertTo-HtmlEncodedText ([System.Environment]::MachineName))</strong>
    </div>
  </div>
</body>
</html>
"@
}

function Write-CampaignSummary {
    param(
        [Parameter(Mandatory = $true)]
        [string]$DomainName,

        [Parameter(Mandatory = $true)]
        [string]$PdcEmulator,

        [Parameter(Mandatory = $true)]
        [int]$EvaluatedCount,

        [Parameter(Mandatory = $true)]
        [int]$EligibleCount,

        [Parameter(Mandatory = $true)]
        [int]$LastChangeAgeDays,

        [Parameter(Mandatory = $true)]
        [int]$SentCount,

        [Parameter(Mandatory = $true)]
        [int]$SkippedCount,

        [Parameter(Mandatory = $true)]
        [ValidateSet('normal', 'teste', 'simulacao')]
        [string]$Mode,

        [Parameter(Mandatory = $true)]
        [bool]$HasBcc,

        [Parameter(Mandatory = $true)]
        [bool]$ReportRequested,

        [Parameter(Mandatory = $true)]
        [bool]$ReportSent
    )

    Write-Output "Dominio consultado: $DomainName"
    Write-Output "PDC Emulator: $PdcEmulator"
    Write-Output "Contas .view habilitadas avaliadas: $EvaluatedCount"
    Write-Output "Contas elegiveis pelo criterio de $LastChangeAgeDays dias: $EligibleCount"
    Write-Output "Mensagens enviadas: $SentCount"
    Write-Output "Mensagens nao enviadas: $SkippedCount"
    Write-Output "Modo de execucao: $Mode"
    Write-Output "Copia oculta informada: $(if ($HasBcc) { 'sim' } else { 'nao' })"
    Write-Output "Relatorio solicitado: $(if ($ReportRequested) { 'sim' } else { 'nao' })"
    Write-Output "Relatorio enviado: $(if ($ReportSent) { 'sim' } else { 'nao' })"
}

$stage = 'validacao dos parametros'
$sentCount = 0
$skippedCount = 0
$domainName = ''
$pdcEmulator = ''
$evaluatedCount = 0
$eligibleAccounts = @()
$reportSent = $false

try {
    $changeDeadlineText = ''
    if ($PSBoundParameters.ContainsKey('ChangeDeadline')) {
        if ([string]::IsNullOrWhiteSpace($ChangeDeadline)) {
            throw 'O parametro ChangeDeadline foi informado sem uma data.'
        }

        $parsedDeadline = [datetime]::MinValue
        $deadlineIsValid = [datetime]::TryParseExact(
            $ChangeDeadline.Trim(),
            'dd/MM/yyyy',
            [System.Globalization.CultureInfo]::InvariantCulture,
            [System.Globalization.DateTimeStyles]::None,
            [ref]$parsedDeadline
        )
        if (-not $deadlineIsValid) {
            throw 'O parametro ChangeDeadline deve usar uma data valida no formato dd/MM/aaaa.'
        }
        $changeDeadlineText = $parsedDeadline.ToString('dd/MM/yyyy')
    }

    $validatedTestRecipients = @()
    if ($PSBoundParameters.ContainsKey('TestRecipient')) {
        $validatedTestRecipients = @(
            ConvertTo-ValidatedMailAddresses -Addresses @($TestRecipient) -FieldName 'TestRecipient' -RequireExactlyOne
        )
    }

    $validatedBcc = @()
    if ($PSBoundParameters.ContainsKey('Bcc')) {
        $validatedBcc = @(ConvertTo-ValidatedMailAddresses -Addresses $Bcc -FieldName 'Bcc')
        if ($validatedBcc.Count -eq 0) {
            throw 'O parametro Bcc foi informado sem nenhum endereco de email.'
        }
    }

    $validatedReportRecipients = @()
    if ($PSBoundParameters.ContainsKey('ReportRecipient')) {
        $validatedReportRecipients = @(
            ConvertTo-ValidatedMailAddresses -Addresses $ReportRecipient -FieldName 'ReportRecipient'
        )
        if ($validatedReportRecipients.Count -eq 0) {
            throw 'O parametro ReportRecipient foi informado sem nenhum endereco de email.'
        }
    }

    $stage = 'carregamento do modulo ActiveDirectory'
    try {
        Import-Module ActiveDirectory -ErrorAction Stop
    }
    catch {
        throw 'O modulo ActiveDirectory nao esta disponivel para a rotina.'
    }

    $stage = 'descoberta do dominio e PDC Emulator'
    try {
        $domain = Get-ADDomain -ErrorAction Stop
    }
    catch {
        throw 'Nao foi possivel descobrir o dominio atual.'
    }
    $domainName = [string]$domain.DNSRoot
    $pdcEmulator = [string]$domain.PDCEmulator
    if ([string]::IsNullOrWhiteSpace($domainName) -or [string]::IsNullOrWhiteSpace($pdcEmulator)) {
        throw 'O dominio atual nao informou DNSRoot ou PDC Emulator.'
    }

    $stage = 'consulta de usuarios no Active Directory'
    try {
        $users = @(
            Get-ADUser `
                -Server $pdcEmulator `
                -Filter { Enabled -eq $true -and SamAccountName -like '*.view' } `
                -Properties @(
                    'SamAccountName',
                    'DisplayName',
                    'GivenName',
                    'mail',
                    'Enabled',
                    'PasswordLastSet',
                    'DistinguishedName'
                ) `
                -ErrorAction Stop
        )
    }
    catch {
        throw 'Nao foi possivel concluir a consulta de usuarios no Active Directory.'
    }

    $stage = 'selecao do publico da campanha'
    $viewAccounts = @(
        $users | Where-Object {
            [string]$_.ObjectClass -eq 'user' -and
            [bool]$_.Enabled -and
            -not [string]::IsNullOrWhiteSpace([string]$_.SamAccountName) -and
            ([string]$_.SamAccountName).EndsWith($script:AccountSuffix, [System.StringComparison]::OrdinalIgnoreCase)
        }
    )
    $evaluatedCount = $viewAccounts.Count

    $campaignCandidates = [System.Collections.Generic.List[object]]::new()
    foreach ($account in $viewAccounts) {
        $passwordLastSet = ConvertTo-PasswordLastSetDate -Value $account.PasswordLastSet
        if ($null -ne $passwordLastSet -and $passwordLastSet -gt $lastChangeCutoff) {
            continue
        }

        $campaignCandidates.Add($account)
    }

    $stage = 'pre-validacao do publico da campanha'
    $invalidMailCount = 0
    $validatedAccounts = [System.Collections.Generic.List[object]]::new()
    foreach ($account in $campaignCandidates) {
        try {
            $accountMail = @(
                ConvertTo-ValidatedMailAddresses -Addresses @([string]$account.mail) -FieldName 'mail' -RequireExactlyOne
            )
        }
        catch {
            $invalidMailCount++
            continue
        }

        $validatedAccounts.Add([PSCustomObject]@{
            SamAccountName = [string]$account.SamAccountName
            DisplayName = [string]$account.DisplayName
            GivenName = [string]$account.GivenName
            Mail = $accountMail[0]
            PasswordLastSet = ConvertTo-PasswordLastSetDate -Value $account.PasswordLastSet
        })
    }
    if ($invalidMailCount -gt 0) {
        throw "A campanha possui $invalidMailCount conta(s) elegivel(is) sem um unico endereco mail valido. Nenhum email foi enviado."
    }

    $mailIndex = [System.Collections.Generic.Dictionary[string, int]]::new(
        [System.StringComparer]::OrdinalIgnoreCase
    )
    foreach ($account in $validatedAccounts) {
        if ($mailIndex.ContainsKey($account.Mail)) {
            $mailIndex[$account.Mail]++
        }
        else {
            $mailIndex.Add($account.Mail, 1)
        }
    }
    $duplicateMailCount = @($mailIndex.Values | Where-Object { $_ -gt 1 }).Count
    if ($duplicateMailCount -gt 0) {
        throw "A campanha possui $duplicateMailCount endereco(s) mail duplicado(s). Nenhum email foi enviado."
    }

    $eligibleAccounts = @(
        $validatedAccounts |
            Sort-Object @{ Expression = { $_.SamAccountName.ToLowerInvariant() } }
    )

    $hasBcc = $validatedBcc.Count -gt 0
    $isTestMode = $validatedTestRecipients.Count -eq 1
    $reportRequested = $validatedReportRecipients.Count -gt 0
    $executionMode = if ($isTestMode) { 'teste' } else { 'normal' }

    if ($WhatIf.IsPresent) {
        $stage = 'simulacao dos envios'
        $skippedCount = $eligibleAccounts.Count

        Write-CampaignSummary `
            -DomainName $domainName `
            -PdcEmulator $pdcEmulator `
            -EvaluatedCount $evaluatedCount `
            -EligibleCount $eligibleAccounts.Count `
            -LastChangeAgeDays $LastChangeAgeDays `
            -SentCount 0 `
            -SkippedCount $skippedCount `
            -Mode 'simulacao' `
            -HasBcc $hasBcc `
            -ReportRequested $reportRequested `
            -ReportSent $false
        exit 0
    }

    if ($eligibleAccounts.Count -eq 0 -and -not $reportRequested) {
        Write-CampaignSummary `
            -DomainName $domainName `
            -PdcEmulator $pdcEmulator `
            -EvaluatedCount $evaluatedCount `
            -EligibleCount 0 `
            -LastChangeAgeDays $LastChangeAgeDays `
            -SentCount 0 `
            -SkippedCount 0 `
            -Mode $executionMode `
            -HasBcc $hasBcc `
            -ReportRequested $false `
            -ReportSent $false
        exit 0
    }

    $stage = 'carregamento do modulo de email'
    $emailModulePath = Join-Path $PSScriptRoot 'modules\PSPanel.Email\PSPanel.Email.psm1'
    try {
        Import-Module $emailModulePath -Force -ErrorAction Stop
    }
    catch {
        throw 'Nao foi possivel carregar o modulo compartilhado de email.'
    }

    $policyWord = "pol$([char]0x00ED)tica"
    $emailSubject = "Desenbahia - Nova $policyWord de senhas: realize a troca da sua senha"
    if ($isTestMode) {
        $emailSubject = "[TESTE] $emailSubject"
    }

    $campaignResults = [System.Collections.Generic.List[object]]::new()
    $campaignFailed = $false
    $reportFailed = $false
    $stage = 'envio das mensagens'
    for ($index = 0; $index -lt $eligibleAccounts.Count; $index++) {
        $account = $eligibleAccounts[$index]
        $mailTo = if ($isTestMode) { $validatedTestRecipients[0] } else { $account.Mail }

        $sentAt = Get-Date
        $emailBody = New-PasswordCampaignHtml `
            -Account $account `
            -SentAt $sentAt `
            -ChangeDeadlineText $changeDeadlineText `
            -TestMode:$isTestMode
        $sendParameters = @{
            To = @($mailTo)
            Subject = $emailSubject
            Body = $emailBody
            BodyAsHtml = $true
            ErrorAction = 'Stop'
        }
        if ($hasBcc) {
            $sendParameters.Bcc = $validatedBcc
        }

        try {
            Send-PSPanelEmail @sendParameters
            $sentCount++
            $campaignResults.Add([PSCustomObject]@{
                SamAccountName = $account.SamAccountName
                DisplayName = $account.DisplayName
                PasswordLastSet = $account.PasswordLastSet
                RealMail = $account.Mail
                EffectiveRecipient = $mailTo
                Status = if ($isTestMode) { 'Enviado em modo de teste' } else { 'Enviado' }
            })
        }
        catch {
            $campaignFailed = $true
            $skippedCount++
            $campaignResults.Add([PSCustomObject]@{
                SamAccountName = $account.SamAccountName
                DisplayName = $account.DisplayName
                PasswordLastSet = $account.PasswordLastSet
                RealMail = $account.Mail
                EffectiveRecipient = $mailTo
                Status = 'Falha no envio SMTP'
            })

            for ($remainingIndex = $index + 1; $remainingIndex -lt $eligibleAccounts.Count; $remainingIndex++) {
                $remainingAccount = $eligibleAccounts[$remainingIndex]
                $remainingRecipient = if ($isTestMode) { $validatedTestRecipients[0] } else { $remainingAccount.Mail }
                $skippedCount++
                $campaignResults.Add([PSCustomObject]@{
                    SamAccountName = $remainingAccount.SamAccountName
                    DisplayName = $remainingAccount.DisplayName
                    PasswordLastSet = $remainingAccount.PasswordLastSet
                    RealMail = $remainingAccount.Mail
                    EffectiveRecipient = $remainingRecipient
                    Status = 'Nao processado apos falha SMTP'
                })
            }
            break
        }
    }

    if ($reportRequested) {
        $stage = 'envio do relatorio da campanha'
        $reportSentAt = Get-Date
        $reportBody = New-CampaignReportHtml `
            -Results $campaignResults.ToArray() `
            -DomainName $domainName `
            -PdcEmulator $pdcEmulator `
            -ReferenceTime $referenceTime `
            -LastChangeCutoff $lastChangeCutoff `
            -LastChangeAgeDays $LastChangeAgeDays `
            -ChangeDeadlineText $changeDeadlineText `
            -EvaluatedCount $evaluatedCount `
            -EligibleCount $eligibleAccounts.Count `
            -SentCount $sentCount `
            -SkippedCount $skippedCount `
            -Mode $executionMode `
            -BccCount $validatedBcc.Count `
            -SentAt $reportSentAt
        $reportSubject = "PS Panel - Relatorio da campanha de troca de senha - View ($executionMode)"

        try {
            Send-PSPanelEmail `
                -To $validatedReportRecipients `
                -Subject $reportSubject `
                -Body $reportBody `
                -BodyAsHtml `
                -ErrorAction Stop
            $reportSent = $true
        }
        catch {
            $reportFailed = $true
        }
    }

    Write-CampaignSummary `
        -DomainName $domainName `
        -PdcEmulator $pdcEmulator `
        -EvaluatedCount $evaluatedCount `
        -EligibleCount $eligibleAccounts.Count `
        -LastChangeAgeDays $LastChangeAgeDays `
        -SentCount $sentCount `
        -SkippedCount $skippedCount `
        -Mode $executionMode `
        -HasBcc $hasBcc `
        -ReportRequested $reportRequested `
        -ReportSent $reportSent

    $stage = 'conclusao da rotina'
    if ($campaignFailed -and $reportFailed) {
        throw 'A campanha foi interrompida por falha SMTP e o relatorio final tambem nao foi enviado.'
    }
    if ($campaignFailed) {
        throw 'A campanha foi interrompida por falha SMTP. Os envios seguintes nao foram executados.'
    }
    if ($reportFailed) {
        throw 'A campanha terminou, mas nao foi possivel enviar o relatorio final.'
    }
    exit 0
}
catch {
    $errorText = [string]$_.Exception.Message
    $errorText = ($errorText -replace '[\r\n]+', ' ').Trim()
    if ($errorText.Length -gt 500) {
        $errorText = $errorText.Substring(0, 500)
    }

    [Console]::Error.WriteLine("Erro durante $stage`: $errorText")
    [Console]::Error.WriteLine("Mensagens enviadas antes da falha: $sentCount")
    exit 1
}
