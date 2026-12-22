#requires -Version 5.1

<#
.SYNOPSIS
    Notifica funcionários sobre registros de intervalos intrajornada irregulares.
.DESCRIPTION
    Consulta os 30 dias anteriores à referência, incluindo o primeiro dia e
    excluindo a própria referência. Envia um email individual por matrícula com
    as datas e os horários retornados, para conferência e ajuste do ponto.
    A rotina não altera o ponto nem grava controle de envios: reexecutá-la
    pode reenviar avisos já entregues, inclusive após uma falha parcial.
.PARAMETER DataReferencia
    Data no formato yyyy-MM-dd. Padrão: data de hoje no servidor de execução.
    É o fim exclusivo da consulta.
.PARAMETER SqlServer
    Instância SQL Server. Padrão: serv01d.
.PARAMETER Lotacao
    Código da lotação, de 1 a 4 dígitos. Padrão: 2271.
.PARAMETER EmailCopia
    Endereço único opcional do gestor para cópia (CC). Ignorado com EmailTeste.
.PARAMETER EmailTeste
    Endereço único opcional que recebe todos os avisos com [TESTE] no assunto,
    sem cópias e mesmo quando o endereço cadastrado do funcionário é inválido.
    Os avisos mantêm os dados de ponto: informe somente um endereço autorizado.
.PARAMETER WhatIf
    Consulta os registros e mostra o resumo sem enviar emails.
.PARAMETER Confirm
    Solicita confirmação antes de cada envio.
.EXAMPLE
    .\Notificar-IntervalosIrregulares-Lotacao.ps1 -SqlServer 'SQL-EXEMPLO' -WhatIf
.EXAMPLE
    .\Notificar-IntervalosIrregulares-Lotacao.ps1 -DataReferencia '2026-12-15' -SqlServer 'SQL-EXEMPLO' -Lotacao '1234' -EmailCopia 'gestor@example.com'
.EXAMPLE
    .\Notificar-IntervalosIrregulares-Lotacao.ps1 -DataReferencia '2026-12-15' -SqlServer 'SQL-EXEMPLO' -EmailTeste 'teste@example.com'
.INPUTS
    Nenhum.
.OUTPUTS
    Resumo agregado no console e emails HTML individuais, quando aplicável.
.NOTES
    Requer acesso de leitura ao BD_Financas para a empresa 100 via autenticação
    integrada do Windows e configuração do módulo PSPanel.Email para envio.
    Somente no SQL, a exceção corporativa TrustServerCertificate=True mantém
    Encrypt=True, mas não verifica a cadeia nem o nome do certificado do servidor.
    A exceção não se aplica ao SMTP.
#>
[CmdletBinding(SupportsShouldProcess = $true)]
param(
    [string]$DataReferencia = (Get-Date).ToString('yyyy-MM-dd', [System.Globalization.CultureInfo]::InvariantCulture),

    [string]$SqlServer = 'serv01d',
    [string]$Lotacao = '2271',
    [string]$EmailCopia,
    [string]$EmailTeste
)

Set-StrictMode -Version 2.0
$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = [System.Text.UTF8Encoding]::new($false)

function Test-SingleEmailAddress {
    param([string]$Value)

    if ($Value.Length -gt 320 -or $Value -cnotmatch '\A[^\s\x00-\x1f\x7f@<>";,\\]+@[^\s\x00-\x1f\x7f@<>";,\\]+\.[^\s\x00-\x1f\x7f@<>";,\\]+\z') {
        return $false
    }
    try {
        $address = [System.Net.Mail.MailAddress]::new($Value)
        return $address.Address -ceq $Value
    }
    catch [System.FormatException] {
        return $false
    }
}

function New-IntervalSqlCommand {
    param([System.Data.SqlClient.SqlConnection]$Connection, [datetime]$ReferenceDate, [string]$Lotacao)

    $command = $Connection.CreateCommand()
    try {
        $command.CommandTimeout = 60
        $command.CommandText = @'
SELECT F.FUMATFUNC AS Matricula, F.FUNOMFUNC AS NomeFuncionario, F.FUEMAIL AS Email,
       F.FUSIGLA AS Lotacao, E.EPDATA, E.EPHRENT, E.EPHRREALSAI
FROM ENTRPONT E
INNER JOIN FUNCIONA F ON F.FUCODEMP = E.EPEMPSIS AND F.FUMATFUNC = E.EPMATRICULA
WHERE E.EPEMPSIS = @Empresa AND F.FUSIGLA = @Lotacao
  AND E.EPDATA >= @DataInicial AND E.EPDATA < @DataFinal AND E.EPIRREENT = 12
ORDER BY F.FUNOMFUNC, E.EPDATA, E.EPSITENT, E.EPHRENT
'@
        [void]$command.Parameters.Add('@Empresa', [System.Data.SqlDbType]::VarChar, 3)
        $command.Parameters['@Empresa'].Value = '100'
        [void]$command.Parameters.Add('@Lotacao', [System.Data.SqlDbType]::VarChar, 4)
        $command.Parameters['@Lotacao'].Value = $Lotacao
        [void]$command.Parameters.Add('@DataInicial', [System.Data.SqlDbType]::Date)
        $command.Parameters['@DataInicial'].Value = $ReferenceDate.AddDays(-30)
        [void]$command.Parameters.Add('@DataFinal', [System.Data.SqlDbType]::Date)
        $command.Parameters['@DataFinal'].Value = $ReferenceDate
        return $command
    }
    catch {
        $command.Dispose()
        throw
    }
}

function Get-IntervalRecords {
    param([string]$Server, [datetime]$ReferenceDate, [string]$Lotacao)

    $builder = New-Object System.Data.SqlClient.SqlConnectionStringBuilder
    $builder['Data Source'] = $Server
    $builder['Initial Catalog'] = 'BD_Financas'
    $builder['Integrated Security'] = $true
    $builder['Connect Timeout'] = 15
    $builder['Encrypt'] = $true
    $builder['TrustServerCertificate'] = $true
    $builder['Application Name'] = 'PS Panel - Intervalos intrajornada'

    $connection = [System.Data.SqlClient.SqlConnection]::new($builder.ConnectionString)
    $command = $null
    $reader = $null
    $records = [System.Collections.Generic.List[object]]::new()
    try {
        $command = New-IntervalSqlCommand -Connection $connection -ReferenceDate $ReferenceDate -Lotacao $Lotacao
        $connection.Open()
        $reader = $command.ExecuteReader()
        while ($reader.Read()) {
            $records.Add([pscustomobject]@{
                Matricula = ([string]$reader['Matricula']).Trim()
                NomeFuncionario = ([string]$reader['NomeFuncionario']).Trim()
                Email = ([string]$reader['Email']).Trim(' ')
                EPDATA = [datetime]$reader['EPDATA']
                EPHRENT = $reader['EPHRENT']
                EPHRREALSAI = $reader['EPHRREALSAI']
            })
        }
    }
    finally {
        if ($null -ne $reader) { $reader.Dispose() }
        if ($null -ne $command) { $command.Dispose() }
        $connection.Dispose()
    }
    return $records.ToArray()
}

function ConvertTo-IntervalHtmlText {
    param($Value)

    return [System.Net.WebUtility]::HtmlEncode([string]$Value)
}

function Format-IntervalTime {
    param($Value)

    if ($Value -is [datetime]) { return $Value.ToString('HH:mm:ss') }
    if ([string]::IsNullOrWhiteSpace([string]$Value)) { return 'Não informado' }
    return ([string]$Value).Trim()
}

function New-IntervalEmailHtml {
    param($Records, [datetime]$ReferenceDate, [bool]$TestMode)

    $start = $ReferenceDate.AddDays(-30).ToString('dd/MM/yyyy')
    $end = $ReferenceDate.AddDays(-1).ToString('dd/MM/yyyy')
    $name = ConvertTo-IntervalHtmlText $Records[0].NomeFuncionario
    $index = 0
    $rows = foreach ($record in $Records) {
        $background = if ($index++ % 2 -eq 0) { '#ffffff' } else { '#f8fafc' }
        $date = ConvertTo-IntervalHtmlText $record.EPDATA.ToString('dd/MM/yyyy')
        $entry = ConvertTo-IntervalHtmlText (Format-IntervalTime $record.EPHRENT)
        $exit = ConvertTo-IntervalHtmlText (Format-IntervalTime $record.EPHRREALSAI)
        '<tr style="background:{0};"><td style="padding:10px 12px;border-bottom:1px solid #e2e8f0;">{1}</td><td style="padding:10px 12px;border-bottom:1px solid #e2e8f0;">{2}</td><td style="padding:10px 12px;border-bottom:1px solid #e2e8f0;">{3}</td></tr>' -f $background, $date, $entry, $exit
    }
    $testBanner = if ($TestMode) {
        '<tr><td style="padding:14px 24px;background:#fef3c7;color:#92400e;font-size:13px;"><strong>Modo de teste.</strong> Este aviso foi redirecionado ao email de teste.</td></tr>'
    }

    return @"
<!DOCTYPE html>
<html lang="pt-BR"><head><meta charset="utf-8"><meta name="viewport" content="width=device-width, initial-scale=1"></head>
<body style="margin:0;padding:0;background:#f1f5f9;color:#334155;font-family:'Segoe UI',Arial,sans-serif;">
<table role="presentation" width="100%" cellpadding="0" cellspacing="0" style="background:#f1f5f9;"><tr><td align="center" style="padding:28px 12px;">
<table role="presentation" width="680" cellpadding="0" cellspacing="0" style="width:100%;max-width:680px;background:#ffffff;border:1px solid #e2e8f0;border-radius:12px;overflow:hidden;">
<tr><td style="padding:24px;background:#0f172a;border-top:5px solid #22d3ee;">
<p style="margin:0 0 12px;color:#67e8f9;font-size:12px;letter-spacing:2px;font-weight:700;">PS PANEL &nbsp; / &nbsp; CONTROLE DE PONTO</p>
<h1 style="margin:0;color:#ffffff;font-size:25px;line-height:1.3;">Ajuste de ponto: intervalos intrajornada</h1>
</td></tr>
$testBanner
<tr><td style="padding:24px 24px 18px;">
<p style="margin:0 0 10px;font-size:17px;line-height:1.6;">Olá, <strong>$name</strong>.</p>
<p style="margin:0;color:#475569;font-size:14px;line-height:1.7;">Identificamos registros de intervalo intrajornada sinalizados no seu controle de ponto.</p>
</td></tr>
<tr><td style="padding:0 24px 20px;">
<table role="presentation" width="100%" cellpadding="0" cellspacing="0" style="background:#f8fafc;border:1px solid #e2e8f0;">
<tr><td style="padding:14px 12px;border-right:1px solid #e2e8f0;vertical-align:top;"><p style="margin:0 0 6px;font-size:11px;color:#475569;">PERÍODO ANALISADO</p><p style="margin:0;font-size:15px;font-weight:700;color:#0f172a;">$start a $end</p></td>
<td style="padding:14px 12px;vertical-align:top;"><p style="margin:0 0 6px;font-size:11px;color:#475569;">REGISTROS SINALIZADOS</p><p style="margin:0;font-size:15px;font-weight:700;color:#0f172a;">$($Records.Count)</p></td></tr>
</table>
</td></tr>
<tr><td style="padding:0 24px 24px;">
<table role="presentation" width="100%" cellpadding="0" cellspacing="0"><tr><td style="padding:16px;background:#fffbeb;border-left:4px solid #f59e0b;">
<h2 style="margin:0 0 8px;color:#92400e;font-size:16px;">O que você precisa fazer</h2>
<p style="margin:0;font-size:14px;line-height:1.7;color:#78350f;">Confira os registros abaixo e ajuste o controle de ponto para que ele reflita os intervalos intrajornada efetivamente realizados.</p>
</td></tr></table>
</td></tr>
<tr><td style="padding:0 24px 24px;">
<h2 style="margin:0 0 12px;font-size:18px;color:#0f172a;">Registros sinalizados</h2>
<table width="100%" cellpadding="0" cellspacing="0" style="border-collapse:collapse;border:1px solid #e2e8f0;font-size:13px;">
<thead><tr style="background:#f1f5f9;color:#475569;"><th scope="col" align="left" style="padding:10px 12px;">Data</th><th scope="col" align="left" style="padding:10px 12px;">Entrada</th><th scope="col" align="left" style="padding:10px 12px;">Saída real</th></tr></thead>
<tbody>$($rows -join "`n")</tbody>
</table>
</td></tr>
<tr><td style="padding:16px 24px;background:#f8fafc;border-top:1px solid #e2e8f0;font-size:11px;color:#475569;line-height:1.8;">
Enviado em: <strong>$(ConvertTo-IntervalHtmlText (Get-Date -Format 'dd/MM/yyyy HH:mm:ss'))</strong><br>
Sistema: <strong>PS Panel</strong><br>
Rotina: <strong>$(ConvertTo-IntervalHtmlText 'Notificar-IntervalosIrregulares-Lotacao.ps1')</strong><br>
Servidor: <strong>$(ConvertTo-IntervalHtmlText ([System.Environment]::MachineName))</strong>
</td></tr>
</table>
</td></tr></table>
</body></html>
"@
}

$stage = 'validação dos parâmetros'
$validationError = $null
$sent = 0
$skipped = 0
$notSent = 0
$failed = 0
try {
    $referenceDate = [datetime]::MinValue
    $testMode = $PSBoundParameters.ContainsKey('EmailTeste')
    $hasCopy = -not $testMode -and $PSBoundParameters.ContainsKey('EmailCopia')
    if ($DataReferencia -cnotmatch '\A[0-9]{4}-[0-9]{2}-[0-9]{2}\z' -or
        -not [datetime]::TryParseExact($DataReferencia, 'yyyy-MM-dd', [System.Globalization.CultureInfo]::InvariantCulture,
            [System.Globalization.DateTimeStyles]::None, [ref]$referenceDate) -or $referenceDate -lt [datetime]::MinValue.AddDays(30)) {
        $validationError = 'Informe uma DataReferencia válida no formato yyyy-MM-dd, com 30 dias anteriores disponíveis.'
    }
    elseif ([string]::IsNullOrWhiteSpace($SqlServer) -or $SqlServer.Length -gt 255 -or $SqlServer -match '[\x00-\x1f\x7f]') {
        $validationError = 'Informe uma instância SQL válida.'
    }
    elseif ($Lotacao -cnotmatch '\A[0-9]{1,4}\z') { $validationError = 'Lotacao deve conter de 1 a 4 dígitos.' }
    elseif ($testMode -and -not (Test-SingleEmailAddress $EmailTeste)) { $validationError = 'EmailTeste deve conter um único endereço válido.' }
    elseif ($hasCopy -and -not (Test-SingleEmailAddress $EmailCopia)) { $validationError = 'EmailCopia deve conter um único endereço válido.' }
    if ($validationError) { throw $validationError }

    $stage = 'consulta de registros de ponto'
    $records = @(Get-IntervalRecords -Server $SqlServer -ReferenceDate $referenceDate -Lotacao $Lotacao)
    $stage = 'agrupamento por matrícula'
    $groups = @($records | Group-Object -Property Matricula)
    $emailModuleLoaded = $false
    $subject = 'Ajuste de ponto: intervalos intrajornada'
    if ($testMode) { $subject = '[TESTE] ' + $subject }

    foreach ($group in $groups) {
        $stage = 'validação do destinatário'
        $recipient = $EmailTeste
        if (-not $testMode) {
            $addresses = @($group.Group.Email | Sort-Object -Unique)
            if ($addresses.Count -ne 1 -or -not (Test-SingleEmailAddress $addresses[0])) {
                $skipped++
                continue
            }
            $recipient = $addresses[0]
        }
        if (-not $PSCmdlet.ShouldProcess('destinatário do aviso individual', 'Enviar aviso de intervalo intrajornada')) {
            $notSent++
            continue
        }

        $stage = 'carregamento do módulo de email'
        if (-not $emailModuleLoaded) {
            Import-Module (Join-Path $PSScriptRoot 'modules\PSPanel.Email\PSPanel.Email.psm1') -ErrorAction Stop -Verbose:$false
            $emailModuleLoaded = $true
        }
        $stage = 'montagem do aviso individual'
        $emailParameters = @{
            To = $recipient
            Subject = $subject
            Body = New-IntervalEmailHtml -Records $group.Group -ReferenceDate $referenceDate -TestMode $testMode
            BodyAsHtml = $true
        }
        if ($hasCopy) { $emailParameters.Cc = @($EmailCopia) }
        try {
            Send-PSPanelEmail @emailParameters -ErrorAction Stop -Verbose:$false
            $sent++
        }
        catch {
            $failed++
            Write-Warning 'Falha no transporte de um aviso individual. Os demais avisos serão processados.'
        }
    }
}
catch {
    Write-Error "Falha na etapa: $stage. $validationError" -ErrorAction Continue
    exit 1
}

Write-Host "Resumo: registros: $($records.Count); funcionários: $($groups.Count); enviados: $sent; ignorados por email inválido ou ausente: $skipped; envios não confirmados: $notSent; falhas de transporte: $failed."
if ($failed -gt 0) { exit 1 }
