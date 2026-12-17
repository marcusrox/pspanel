#requires -Version 5.1

<#
.SYNOPSIS
    Envia a cada colaborador da lotacao informada um relatorio preventivo do banco de horas.
.DESCRIPTION
    Consulta a empresa 100 e a lotacao informada no BD_Financas. Soma ao saldo inicial
    da competencia anterior os creditos HE e subtrai os debitos AS/AE entre o
    dia 16 e o ultimo dia daquele mes, inclusive. Envia um email por matricula
    com saldo disponivel apenas nas faixas Atencao e Alerta. Nao envia para Normal.
    Abaixo de 25h: Normal; de 25h a 30h inclusive: Atencao; acima de 30h: Alerta.
    Ao final, envia ao gestor um consolidado dos colaboradores com saldo nao nulo,
    com saldo, situacao e resultado do envio individual, inclusive Normal e saldo zero.
    Enderecos individuais invalidos sao informados no consolidado sem impedir os demais.
    Saldos iniciais ausentes sao contabilizados e nao geram email. Movimentos
    invalidos e saldos iniciais duplicados interrompem a rotina antes dos envios.
    A consulta e somente leitura e nao cria arquivos com dados pessoais.
.PARAMETER SqlServer
    Instancia SQL opcional, padrao serv01d. Autenticacao integrada Windows.
    Nao aceita vazio ou caracteres de controle. Banco fixo BD_Financas.
.PARAMETER DataExecucao
    Data base opcional no formato yyyy-MM-dd; padrao: data local atual.
    Intervalo permitido: 1901-01-01 a 9999-12-31. Sempre considera o mes anterior,
    mesmo em execucao manual fora do dia 01. Nao altera a data do rodape.
.PARAMETER EmailTeste
    Endereco unico opcional que substitui os destinatarios reais, sem copias.
    Redireciona tambem o consolidado do gestor. Identifica TESTE no assunto e no corpo.
.PARAMETER EmailGestor
    Endereco unico do gestor; padrao msouza@desenbahia.ba.gov.br.
    Recebe o consolidado apos as tentativas de envio individuais, mesmo sem alertas.
.PARAMETER Lotacao
    Numero opcional da lotacao em FUNCIONA.FUSIGLA, com 1 a 4 digitos.
    Padrao: 2271. Mantem zeros a esquerda quando informados.
.PARAMETER EmailCopia
    Enderecos opcionais para receber copia (CC) dos avisos individuais.
    Separe varios emails por ponto e virgula (;) ou virgula (,).
    Padrao: sem copia. Vazio equivale a nao informar. Nao se aplica ao
    consolidado do gestor. Copias desativadas quando EmailTeste e informado.
.PARAMETER WhatIf
    Consulta e valida os dados sem importar o modulo de email nem enviar emails.
.PARAMETER Confirm
    Solicita confirmacao dos envios pelo mecanismo ShouldProcess.
.EXAMPLE
    .\Notificar-BancoHoras-Lotacao.ps1 -SqlServer 'SQL-EXEMPLO' -DataExecucao '2027-01-01' -WhatIf
    Considera competencia 202612, movimentos de 16/12 a 31/12 e fechamento 15/01/2027.
.EXAMPLE
    .\Notificar-BancoHoras-Lotacao.ps1 -SqlServer 'SQL-EXEMPLO' -EmailTeste 'teste@example.com'
.EXAMPLE
    .\Notificar-BancoHoras-Lotacao.ps1 -Lotacao '1234' -EmailCopia 'chefia@example.com;acompanhamento@example.com'
.INPUTS
    Nenhum.
.OUTPUTS
    Resumo no console, emails individuais elegiveis e um email consolidado ao gestor.
.NOTES
    Agendar mensalmente no dia 01 no PS Panel. Reexecucoes podem reenviar emails:
    nao ha controle persistente de envios. Requer SELECT em FUNCIONA, BANCOHOR e
    CREDDEBI e configuracao do modulo compartilhado PSPanel.Email.
    BCSALDOINI e interpretado como horas decimais, conforme o SQL de origem.
    A lotacao e o email sao os atuais em FUNCIONA. Nao aplica filtro de vinculo
    ativo, pois esse criterio nao foi definido na consulta de origem.
    SQL usa Encrypt=True e TrustServerCertificate=True conforme padrao corporativo:
    criptografa o canal sem validar cadeia/nome do certificado. Nao se aplica ao SMTP.
#>
[CmdletBinding(SupportsShouldProcess = $true)]
param(
    [ValidateNotNullOrEmpty()]
    [string]$SqlServer = 'serv01d',
    [string]$DataExecucao = (Get-Date).ToString('yyyy-MM-dd'),
    [string]$EmailTeste,
    [string]$EmailGestor = 'msouza@desenbahia.ba.gov.br',
    [string]$Lotacao = '2271',
    [string]$EmailCopia
)

Set-StrictMode -Version 2.0
$ErrorActionPreference = 'Stop'

function ConvertTo-HtmlEncodedText {
    param([AllowNull()][object]$Value)
    return [System.Net.WebUtility]::HtmlEncode([string]$Value)
}

function Get-BankHoursPeriod {
    param([string]$Value)
    $date = [datetime]::MinValue
    if (-not [datetime]::TryParseExact($Value, 'yyyy-MM-dd', [Globalization.CultureInfo]::InvariantCulture,
        [Globalization.DateTimeStyles]::None, [ref]$date) -or $date -lt [datetime]'1901-01-01') {
        throw 'DataExecucao deve ser uma data valida no formato yyyy-MM-dd a partir de 1901-01-01.'
    }
    $first = $date.AddDays(1 - $date.Day)
    $previous = $first.AddMonths(-1)
    return [pscustomobject]@{
        Competencia = $previous.ToString('yyyyMM')
        Inicio = $previous.AddDays(15)
        Fim = $first.AddDays(-1)
        FimExclusivo = $first
        Fechamento = $first.AddDays(14)
    }
}

function Test-SingleEmailAddress {
    param([string]$Value)
    if ([string]::IsNullOrWhiteSpace($Value) -or $Value.Length -gt 320 -or
        $Value -match '[\x00-\x1f\x7f]' -or $Value -notmatch '^[^\s@<>";,\\]+@[^\s@<>";,\\]+\.[^\s@<>";,\\]+$') {
        throw 'Informe um unico endereco de email valido, sem nome de exibicao.'
    }
    try { [void][System.Net.Mail.MailAddress]::new($Value) }
    catch { throw 'Endereco de email invalido.' }
}

function Format-BankHoursMinutes {
    param([long]$Minutes)
    $sign = if ($Minutes -lt 0) { '-' } else { '' }
    $absolute = [Math]::Abs($Minutes)
    return ('{0}{1:00}:{2:00}' -f $sign, [long][Math]::Floor($absolute / 60), ($absolute % 60))
}

function Get-BankHoursStatus {
    param([long]$Minutes)
    if ($Minutes -gt 1800) {
        return [pscustomobject]@{ Nome = 'Alerta'; Cor = '#b91c1c'; Orientacao = 'Priorizar avaliação de folga compensatória com seu gestor antes do fechamento do ponto.' }
    }
    if ($Minutes -ge 1500) {
        return [pscustomobject]@{ Nome = 'Atenção'; Cor = '#92400e'; Orientacao = 'Avaliar com seu gestor a possibilidade de compensação antes do fechamento do ponto.' }
    }
    return [pscustomobject]@{ Nome = 'Normal'; Cor = '#166534'; Orientacao = 'Manter o acompanhamento habitual do saldo no NewPonto.' }
}

function Get-BankHoursRecords {
    param([string]$Server, [object]$Period, [string]$Lotacao = '2271')
    $builder = New-Object System.Data.SqlClient.SqlConnectionStringBuilder
    $builder['Data Source'] = $Server
    $builder['Initial Catalog'] = 'BD_Financas'
    $builder['Integrated Security'] = $true
    $builder['Connect Timeout'] = 15
    $builder['Encrypt'] = $true
    $builder['TrustServerCertificate'] = $true
    $builder['Application Name'] = 'PS Panel - Banco de horas por lotacao'
    $connection = New-Object System.Data.SqlClient.SqlConnection
    $command = $null
    $reader = $null
    $records = [System.Collections.Generic.List[object]]::new()
    try {
        $connection.ConnectionString = $builder.ConnectionString
        $command = $connection.CreateCommand()
        $command.CommandTimeout = 60
        $command.CommandText = @'
WITH Movimentos AS (
    SELECT C.CDEMPSIS, C.CDMATRICULA, C.CDTIPO,
           CASE WHEN H.Hora NOT LIKE '%[^0-9:]%'
                     AND LEN(H.Hora) - LEN(REPLACE(H.Hora, ':', '')) = 1
                     AND CHARINDEX(':', H.Hora) > 1
                     AND LEN(H.Hora) - CHARINDEX(':', H.Hora) = 2
                     AND TRY_CONVERT(bigint, LEFT(H.Hora, CHARINDEX(':', H.Hora + ':') - 1)) >= 0
                     AND TRY_CONVERT(int, RIGHT(H.Hora, 2)) BETWEEN 0 AND 59
                THEN TRY_CONVERT(bigint, LEFT(H.Hora, CHARINDEX(':', H.Hora + ':') - 1)) * 60
                     + TRY_CONVERT(int, RIGHT(H.Hora, 2))
                ELSE NULL END AS Minutos
    FROM CREDDEBI C
    CROSS APPLY (SELECT LTRIM(RTRIM(C.CDHORAREAL)) AS Hora) H
    WHERE C.CDEMPSIS = @Empresa
      AND C.CDDATA >= @Inicio AND C.CDDATA < @FimExclusivo
      AND C.CDTIPO IN ('HE', 'AS', 'AE')
), Totais AS (
    SELECT CDEMPSIS, CDMATRICULA,
           SUM(CASE WHEN CDTIPO = 'HE' THEN Minutos ELSE 0 END) AS CreditosMinutos,
           SUM(CASE WHEN CDTIPO IN ('AS', 'AE') THEN Minutos ELSE 0 END) AS DebitosMinutos,
           SUM(CASE WHEN Minutos IS NULL THEN 1 ELSE 0 END) AS Invalidos
    FROM Movimentos GROUP BY CDEMPSIS, CDMATRICULA
), SaldosIniciais AS (
    SELECT BCEMPSIS, BCMATRICULA, COUNT(*) AS Quantidade,
           MAX(CAST(ROUND(BCSALDOINI * 60, 0) AS bigint)) AS SaldoInicialMinutos
    FROM BANCOHOR
    WHERE BCEMPSIS = @Empresa AND BCANOMES = @Competencia
    GROUP BY BCEMPSIS, BCMATRICULA
)
SELECT F.FUMATFUNC AS Matricula, F.FUNOMFUNC AS NomeFuncionario, F.FUEMAIL AS Email,
       B.SaldoInicialMinutos, ISNULL(B.Quantidade, 0) AS QuantidadeSaldos,
       ISNULL(T.CreditosMinutos, 0) AS CreditosMinutos,
       ISNULL(T.DebitosMinutos, 0) AS DebitosMinutos, ISNULL(T.Invalidos, 0) AS Invalidos
FROM FUNCIONA F
LEFT JOIN SaldosIniciais B ON B.BCEMPSIS = F.FUCODEMP AND B.BCMATRICULA = F.FUMATFUNC
LEFT JOIN Totais T ON T.CDEMPSIS = F.FUCODEMP AND T.CDMATRICULA = F.FUMATFUNC
WHERE F.FUCODEMP = @Empresa AND F.FUSIGLA = @Lotacao
ORDER BY F.FUMATFUNC;
'@
        foreach ($entry in @(@('@Empresa', 3, '100'), @('@Lotacao', 4, $Lotacao), @('@Competencia', 6, $Period.Competencia))) {
            [void]$command.Parameters.Add($entry[0], [System.Data.SqlDbType]::VarChar, $entry[1])
            $command.Parameters[$entry[0]].Value = $entry[2]
        }
        [void]$command.Parameters.Add('@Inicio', [System.Data.SqlDbType]::Date)
        $command.Parameters['@Inicio'].Value = $Period.Inicio
        [void]$command.Parameters.Add('@FimExclusivo', [System.Data.SqlDbType]::Date)
        $command.Parameters['@FimExclusivo'].Value = $Period.FimExclusivo
        $connection.Open()
        $reader = $command.ExecuteReader()
        while ($reader.Read()) {
            $records.Add([pscustomobject]@{
                Matricula = ([string]$reader['Matricula']).Trim()
                Nome = ([string]$reader['NomeFuncionario']).Trim()
                Email = ([string]$reader['Email']).Trim()
                Inicial = $reader['SaldoInicialMinutos']
                Creditos = [long]$reader['CreditosMinutos']
                Debitos = [long]$reader['DebitosMinutos']
                QuantidadeSaldos = [int]$reader['QuantidadeSaldos']
                Invalidos = [int]$reader['Invalidos']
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

function New-BankHoursEmailHtml {
    param([object]$Employee, [object]$Period, [bool]$TestMode, [string]$Lotacao = '2271')
    $status = Get-BankHoursStatus $Employee.Saldo
    $testNotice = if ($TestMode) { '<p><strong>TESTE: mensagem redirecionada ao endereço alternativo.</strong></p>' } else { '' }
    $routine = [System.IO.Path]::GetFileName($PSCommandPath)
    return @"
<!DOCTYPE html>
<html lang="pt-BR"><head><meta charset="utf-8"></head>
<body style="margin:0;background:#f1f5f9;color:#334155;font-family:Segoe UI,Arial,sans-serif;">
<table role="presentation" width="100%" cellpadding="0" cellspacing="0"><tr><td align="center" style="padding:24px 12px;">
<table role="presentation" width="640" cellpadding="0" cellspacing="0" style="width:100%;max-width:640px;background:white;border:1px solid #e2e8f0;">
<tr><td style="padding:24px;background:#0f172a;color:white;"><p>PS PANEL / LOTAÇÃO $(ConvertTo-HtmlEncodedText $Lotacao)</p><h1 style="font-size:24px;">Acompanhamento preventivo do banco de horas</h1></td></tr>
<tr><td style="padding:24px;line-height:1.7;">
$testNotice
<p>Olá, <strong>$(ConvertTo-HtmlEncodedText $Employee.Nome)</strong>.<br>Matrícula: $(ConvertTo-HtmlEncodedText $Employee.Matricula)</p>
<p>Este relatório apresenta seu saldo acumulado até <strong>$(ConvertTo-HtmlEncodedText $Period.Fim.ToString('dd/MM/yyyy'))</strong>, para que você possa acompanhar o banco de horas e programar eventuais compensações com seu gestor.</p>
<p>Competência de referência: <strong>$(ConvertTo-HtmlEncodedText $Period.Competencia)</strong><br>
Próximo fechamento: <strong>$(ConvertTo-HtmlEncodedText $Period.Fechamento.ToString('dd/MM/yyyy'))</strong></p>
<div style="padding:20px;background:#f8fafc;border-left:4px solid $($status.Cor);">
<p style="margin:0;font-size:14px;">Saldo acumulado (hh:mm)</p>
<p style="margin:8px 0 0;font-size:32px;color:$($status.Cor);"><strong>$(ConvertTo-HtmlEncodedText (Format-BankHoursMinutes $Employee.Saldo))</strong></p>
</div>
<p style="color:$($status.Cor);"><strong>Situação: $(ConvertTo-HtmlEncodedText $status.Nome)</strong><br>$(ConvertTo-HtmlEncodedText $status.Orientacao)</p>
<p>O sistema de ponto utiliza períodos de apuração de 16 a 15. O envio no dia 01 permite aproximadamente 15 dias para acompanhamento até o fechamento. O saldo é parcial e pode mudar com novos lançamentos ou ajustes. Consulte o sistema de ponto para acompanhar as atualizações.</p>
</td></tr>
<tr><td style="padding:20px 24px;background:#f8fafc;color:#64748b;font-size:11px;line-height:1.8;">
Enviado em: <strong>$(ConvertTo-HtmlEncodedText (Get-Date).ToString('dd/MM/yyyy HH:mm:ss'))</strong><br>
Sistema: <strong>PS Panel</strong><br>
Rotina: <strong>$(ConvertTo-HtmlEncodedText $routine)</strong><br>
Servidor: <strong>$(ConvertTo-HtmlEncodedText ([System.Environment]::MachineName))</strong>
</td></tr></table></td></tr></table></body></html>
"@
}

function New-BankHoursManagerEmailHtml {
    param([AllowEmptyCollection()][object[]]$Employees, [object]$Period, [bool]$TestMode, [string]$Lotacao = '2271')
    $Employees = @($Employees | Where-Object { $null -ne $_.Saldo -and $_.Saldo -isnot [DBNull] })
    $normalCount = @($Employees | Where-Object { $_.Situacao -eq 'Normal' }).Count
    $attentionCount = @($Employees | Where-Object { $_.Situacao -eq 'Atenção' }).Count
    $alertCount = @($Employees | Where-Object { $_.Situacao -eq 'Alerta' }).Count
    $index = 0
    $rows = foreach ($employee in ($Employees | Sort-Object Nome, Matricula)) {
        $balance = Format-BankHoursMinutes $employee.Saldo
        $background = if ($index % 2 -eq 0) { '#ffffff' } else { '#f8fafc' }
        $index++
        $color = (Get-BankHoursStatus $employee.Saldo).Cor
        '<tr style="background:{5};"><td style="padding:14px 16px;border-bottom:1px solid #e2e8f0;">{0}</td><td style="padding:14px 16px;border-bottom:1px solid #e2e8f0;font-weight:600;">{1}</td><td align="right" style="padding:14px 16px;border-bottom:1px solid #e2e8f0;white-space:nowrap;font-weight:700;">{2}</td><td style="padding:14px 16px;border-bottom:1px solid #e2e8f0;color:{6};font-weight:700;">{3}</td><td style="padding:14px 16px;border-bottom:1px solid #e2e8f0;font-size:12px;">{4}</td></tr>' -f
            (ConvertTo-HtmlEncodedText $employee.Matricula), (ConvertTo-HtmlEncodedText $employee.Nome),
            (ConvertTo-HtmlEncodedText $balance), (ConvertTo-HtmlEncodedText $employee.Situacao),
            (ConvertTo-HtmlEncodedText $employee.ResultadoEnvio), $background, $color
    }
    if ($Employees.Count -eq 0) { $rows = '<tr><td colspan="5" style="padding:24px 16px;text-align:center;color:#64748b;">Nenhum colaborador com saldo disponível.</td></tr>' }
    $testNotice = if ($TestMode) { '<p style="padding:14px 18px;background:#fef3c7;color:#92400e;border-radius:6px;"><strong>TESTE: todos os envios foram redirecionados ao endereço alternativo. Os colaboradores e o gestor não receberam estas mensagens nos endereços reais.</strong></p>' } else { '' }
    $routine = [System.IO.Path]::GetFileName($PSCommandPath)
    return @"
<!DOCTYPE html>
<html lang="pt-BR"><head><meta charset="utf-8"><meta name="viewport" content="width=device-width, initial-scale=1"></head>
<body style="margin:0;padding:0;background:#f1f5f9;font-family:Segoe UI,Arial,sans-serif;color:#334155;">
<table role="presentation" width="100%" cellpadding="0" cellspacing="0"><tr><td align="center" style="padding:28px 12px;">
<table role="presentation" width="840" cellpadding="0" cellspacing="0" style="width:100%;max-width:840px;background:#ffffff;border:1px solid #e2e8f0;border-radius:12px;overflow:hidden;">
<tr><td style="padding:28px;background:#0f172a;border-top:5px solid #22d3ee;">
<p style="margin:0 0 14px;color:#67e8f9;font-size:12px;letter-spacing:2px;font-weight:700;">PS PANEL / LOTAÇÃO $(ConvertTo-HtmlEncodedText $Lotacao)</p>
<h1 style="margin:0;color:#ffffff;font-size:26px;line-height:1.3;">Banco de horas</h1>
<p style="margin:10px 0 0;color:#cbd5e1;font-size:14px;">Consolidado do gestor</p>
</td></tr>
<tr><td style="padding:24px 28px;line-height:1.8;font-size:14px;">
$testNotice
<p style="margin:0 0 18px;">Competência: <strong>$(ConvertTo-HtmlEncodedText $Period.Competencia)</strong><br>
Saldo até: <strong>$(ConvertTo-HtmlEncodedText $Period.Fim.ToString('dd/MM/yyyy'))</strong><br>
Próximo fechamento: <strong>$(ConvertTo-HtmlEncodedText $Period.Fechamento.ToString('dd/MM/yyyy'))</strong><br>
Colaboradores com saldo disponível: <strong>$(ConvertTo-HtmlEncodedText $Employees.Count)</strong></p>
<table role="presentation" width="100%" cellpadding="0" cellspacing="0" style="margin:0 0 22px;border:1px solid #e2e8f0;background:#f8fafc;border-radius:8px;">
<tr><td width="33%" style="padding:16px;color:#166534;">Normal<br><strong style="font-size:26px;">$normalCount</strong></td><td width="34%" style="padding:16px;color:#92400e;">Atenção<br><strong style="font-size:26px;">$attentionCount</strong></td><td width="33%" style="padding:16px;color:#b91c1c;">Alerta<br><strong style="font-size:26px;">$alertCount</strong></td></tr>
</table>
<h2 style="margin:0 0 12px;font-size:18px;color:#0f172a;">Saldos e notificações</h2>
<table width="100%" cellpadding="0" cellspacing="0" style="border-collapse:collapse;border:1px solid #e2e8f0;font-size:13px;">
<thead style="background:#f1f5f9;"><tr><th align="left" style="padding:12px 16px;color:#475569;font-weight:600;">Matrícula</th><th align="left" style="padding:12px 16px;color:#475569;font-weight:600;">Colaborador</th><th align="left" style="padding:12px 16px;color:#475569;font-weight:600;">Saldo (hh:mm)</th><th align="left" style="padding:12px 16px;color:#475569;font-weight:600;">Situação</th><th align="left" style="padding:12px 16px;color:#475569;font-weight:600;">Email individual</th></tr></thead>
<tbody>$($rows -join '')</tbody></table>
<p style="margin:18px 0 0;color:#64748b;font-size:12px;line-height:1.8;">Envio individual somente para Atenção (25h até 30h) e Alerta (acima de 30h).
Enviado indica aceitação pelo servidor SMTP, sem confirmação de entrega ou leitura.</p>
</td></tr>
<tr><td style="padding:20px 28px;background:#f8fafc;border-top:1px solid #e2e8f0;font-size:11px;color:#64748b;line-height:1.8;">
Enviado em: <strong>$(ConvertTo-HtmlEncodedText (Get-Date).ToString('dd/MM/yyyy HH:mm:ss'))</strong><br>
Sistema: <strong>PS Panel</strong><br>
Rotina: <strong>$(ConvertTo-HtmlEncodedText $routine)</strong><br>
Servidor: <strong>$(ConvertTo-HtmlEncodedText ([System.Environment]::MachineName))</strong>
</td></tr></table></td></tr></table></body></html>
"@
}

$stage = 'validacao dos parametros'
try {
    if ([string]::IsNullOrWhiteSpace($SqlServer) -or $SqlServer.Length -gt 255 -or $SqlServer -match '[\x00-\x1f\x7f]') {
        throw 'SqlServer invalido.'
    }
    if ($Lotacao -cnotmatch '\A[0-9]{1,4}\z') { throw 'Lotacao deve conter de 1 a 4 digitos.' }
    $copyRecipients = @()
    if (-not [string]::IsNullOrEmpty($EmailCopia)) {
        if ($EmailCopia -match '[\x00-\x1f\x7f]') { throw 'EmailCopia nao aceita caracteres de controle.' }
        $copyRecipients = @($EmailCopia -split '[;,]' | ForEach-Object {
            $address = $_.Trim()
            Test-SingleEmailAddress $address
            $address
        })
    }
    $period = Get-BankHoursPeriod $DataExecucao
    $testMode = $PSBoundParameters.ContainsKey('EmailTeste')
    if ($testMode) { Test-SingleEmailAddress $EmailTeste }
    Test-SingleEmailAddress $EmailGestor
    $stage = 'consulta SQL do banco de horas'
    $records = @(Get-BankHoursRecords -Server $SqlServer -Period $period -Lotacao $Lotacao)
    $stage = 'validacao dos saldos, movimentos e destinatarios'
    $notifications = [System.Collections.Generic.List[object]]::new()
    $seen = @{}
    $missing = 0
    $normal = 0
    $invalidEmails = 0
    foreach ($record in $records) {
        if ([string]::IsNullOrWhiteSpace($record.Matricula) -or $seen.ContainsKey($record.Matricula) -or
            $record.QuantidadeSaldos -gt 1 -or $record.Invalidos -gt 0) {
            throw 'Cadastro duplicado, saldo inicial duplicado ou movimento invalido; nenhum email foi enviado.'
        }
        $seen[$record.Matricula] = $true
        $record | Add-Member -NotePropertyMembers @{
            Saldo = $null; Situacao = 'Sem dados'; ResultadoEnvio = 'Não enviado — sem saldo inicial'
        }
        if ($record.Inicial -is [DBNull] -or $null -eq $record.Inicial) { $missing++; continue }
        $record.Saldo = [long]$record.Inicial + $record.Creditos - $record.Debitos
        $record.Situacao = (Get-BankHoursStatus $record.Saldo).Nome
        if ($record.Situacao -eq 'Normal') {
            $record.ResultadoEnvio = 'Não enviado — situação Normal'
            $normal++; continue
        }
        $recipient = if ($testMode) { $EmailTeste } else { $record.Email }
        try { Test-SingleEmailAddress $recipient }
        catch {
            $record.ResultadoEnvio = 'Não enviado — email ausente ou inválido'
            $invalidEmails++; continue
        }
        $record.ResultadoEnvio = 'Não enviado — envio não autorizado ou simulado'
        $notifications.Add($record)
    }
    Write-Host "Competencia: $($period.Competencia); movimentos: $($period.Inicio.ToString('dd/MM/yyyy')) a $($period.Fim.ToString('dd/MM/yyyy')); fechamento: $($period.Fechamento.ToString('dd/MM/yyyy'))."
    Write-Host "Colaboradores consultados: $($records.Count); sem saldo inicial: $missing; situacao Normal (sem envio): $normal; relatorios individuais: $($notifications.Count)."
    $sent = 0
    $failed = $invalidEmails
    $loaded = $false
    foreach ($employee in $notifications) {
        if (-not $PSCmdlet.ShouldProcess("colaborador da lotacao $Lotacao", 'Enviar relatorio individual de banco de horas')) { continue }
        $stage = 'envio dos relatorios individuais'
        $recipient = if ($testMode) { $EmailTeste } else { $employee.Email }
        $subject = "[PSPanel] Banco de horas - Lotacao $Lotacao - saldo ate " + $period.Fim.ToString('dd/MM/yyyy')
        if ($testMode) { $subject = '[TESTE] ' + $subject }
        try {
            if (-not $loaded) {
                Import-Module (Join-Path $PSScriptRoot 'modules/PSPanel.Email/PSPanel.Email.psm1') -ErrorAction Stop
                $loaded = $true
            }
            $body = New-BankHoursEmailHtml -Employee $employee -Period $period -TestMode $testMode -Lotacao $Lotacao
            $emailParameters = @{ To = $recipient; Subject = $subject; Body = $body; BodyAsHtml = $true }
            if ($copyRecipients.Count -gt 0 -and -not $testMode) { $emailParameters.Cc = $copyRecipients }
            Send-PSPanelEmail @emailParameters -ErrorAction Stop
            $employee.ResultadoEnvio = if ($testMode) { 'Enviado — redirecionado para teste' } else { 'Enviado' }
            $sent++
        }
        catch {
            $employee.ResultadoEnvio = 'Não enviado — falha no envio'
            $failed++
        }
    }
    Write-Host "Relatorios enviados: $sent; falhas: $failed."
    $stage = 'envio do consolidado ao gestor'
    if ($PSCmdlet.ShouldProcess("gestor da lotacao $Lotacao", 'Enviar consolidado do banco de horas')) {
        if (-not $loaded) {
            Import-Module (Join-Path $PSScriptRoot 'modules/PSPanel.Email/PSPanel.Email.psm1') -ErrorAction Stop
            $loaded = $true
        }
        $recipient = if ($testMode) { $EmailTeste } else { $EmailGestor }
        $subject = "[PSPanel] Consolidado banco de horas - Lotacao $Lotacao - " + $period.Fim.ToString('dd/MM/yyyy')
        if ($testMode) { $subject = '[TESTE] ' + $subject }
        $body = New-BankHoursManagerEmailHtml -Employees $records -Period $period -TestMode $testMode -Lotacao $Lotacao
        Send-PSPanelEmail -To $recipient -Subject $subject -Body $body -BodyAsHtml -ErrorAction Stop
        Write-Host 'Consolidado do gestor enviado.'
    }
    $stage = 'resultado dos envios individuais (consolidado processado)'
    if ($failed -gt 0) { throw 'Um ou mais relatorios nao foram enviados.' }
}
catch {
    # Erros SQL/SMTP podem conter dados pessoais ou segredos; nao publica a excecao.
    Write-Error "Falha na etapa: $stage. Verifique parametros, dados e conectividade em ambiente autorizado." -ErrorAction Continue
    exit 1
}
