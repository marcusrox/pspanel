#requires -Version 5.1

<#
.SYNOPSIS
    Notifica colaboradores da lotacao informada que ultrapassaram duas horas extras no dia de referencia.
.DESCRIPTION
    Consulta somente registros HE da empresa 100 e da lotacao informada no BD_Financas,
    excluindo sabados e domingos. Soma os registros de cada matricula por dia.
    Envia um email individual somente quando o total do dia de referencia excede
    120 minutos, incluindo o historico de excessos entre referencia.AddMonths(-12)
    e a propria referencia, inclusive. Exatamente 2:00 nao gera aviso.
    A consulta e somente leitura. Nenhum dado e exportado para arquivos.
.PARAMETER SqlServer
    Instancia SQL Server opcional (padrao: serv01d), usando a identidade Windows do processo.
    Nao aceita valor vazio ou caracteres de controle. Banco fixo: BD_Financas.
.PARAMETER DataReferencia
    Data opcional no formato yyyy-MM-dd, a partir de 1901-01-01.
    Padrao: dia anterior, conforme a data local do servidor do PS Panel.
    Seleciona o dia inteiro, independentemente do horario armazenado em CDDATA.
.PARAMETER EmailTeste
    Endereco alternativo unico e opcional. Substitui todos os destinatarios reais,
    sem copia, e acrescenta TESTE ao assunto. Continua gerando um email por pessoa.
.PARAMETER Lotacao
    Numero opcional da lotacao em FUNCIONA.FUSIGLA, com 1 a 4 digitos.
    Padrao: 2271 (USI). Mantem zeros a esquerda quando informados.
.PARAMETER EmailCopia
    Enderecos opcionais para receber copia (CC) de cada aviso individual.
    Separe varios emails por ponto e virgula (;) ou virgula (,).
    Padrao: sem copia. Vazio equivale a nao informar. Ignorado no envio quando
    EmailTeste estiver informado, mantendo as mensagens restritas ao teste.
.PARAMETER WhatIf
    Consulta e avalia os dados, mas nao importa o modulo de email nem envia mensagens.
.PARAMETER Confirm
    Solicita confirmacao antes dos envios, conforme o comportamento de ShouldProcess.
.EXAMPLE
    .\Notificar-HorasExtras-Lotacao.ps1 -SqlServer 'SQL-EXEMPLO' -WhatIf
.EXAMPLE
    .\Notificar-HorasExtras-Lotacao.ps1 -SqlServer 'SQL-EXEMPLO' -Lotacao '1234' -DataReferencia '2026-12-14' -EmailTeste 'teste@example.com'
.EXAMPLE
    .\Notificar-HorasExtras-Lotacao.ps1 -Lotacao '1234' -EmailCopia 'gestor@example.com;chefia@example.com'
.INPUTS
    Nenhum.
.OUTPUTS
    Resumo de coleta, totais diarios e envios no console, sem dados pessoais, e emails individuais quando houver excessos.
.NOTES
    Requer permissao SELECT em CREDDEBI e FUNCIONA, autenticacao integrada e
    configuracao do modulo compartilhado PSPanel.Email. Nao consulta o AD.
    A conexao SQL usa Encrypt=True e TrustServerCertificate=True, conforme o
    padrao corporativo: o canal e criptografado, mas a cadeia e o nome do
    certificado SQL nao sao validados. Essa excecao nao se aplica ao SMTP.
    Agendar uma execucao diaria no PS Panel; executar novamente a mesma referencia
    pode reenviar avisos, pois nao ha armazenamento de controle de envios.
    Os dias historicos refletem a lotacao atual em FUNCIONA, sem reconstruir
    transferencias de lotacao. Duracoes invalidas interrompem antes dos envios.
    Falhas informam etapa, tipo de excecao, categoria e linha, sem publicar
    mensagens internas de SQL/SMTP, credenciais ou dados dos destinatarios.
#>
[CmdletBinding(SupportsShouldProcess = $true)]
param(
    [Parameter(Mandatory = $false)]
    [ValidateNotNullOrEmpty()]
    [string]$SqlServer = 'serv01d',

    [Parameter(Mandatory = $false)]
    [string]$DataReferencia = (Get-Date).Date.AddDays(-1).ToString('yyyy-MM-dd'),

    [Parameter(Mandatory = $false)]
    [string]$EmailTeste,

    [Parameter(Mandatory = $false)]
    [string]$Lotacao = '2271',

    [Parameter(Mandatory = $false)]
    [string]$EmailCopia
)

Set-StrictMode -Version 2.0
$ErrorActionPreference = 'Stop'

function ConvertTo-HtmlEncodedText {
    param([AllowNull()][object]$Value)
    return [System.Net.WebUtility]::HtmlEncode([string]$Value)
}

function Get-SafeOvertimeErrorDiagnostic {
    param([System.Management.Automation.ErrorRecord]$Record)
    return ('tipo: {0}; categoria: {1}; linha: {2}' -f
        $Record.Exception.GetType().Name, $Record.CategoryInfo.Category,
        $Record.InvocationInfo.ScriptLineNumber)
}

function ConvertTo-ReferenceDate {
    param([string]$Value)
    $date = [datetime]::MinValue
    if (-not [datetime]::TryParseExact($Value, 'yyyy-MM-dd', [System.Globalization.CultureInfo]::InvariantCulture,
        [System.Globalization.DateTimeStyles]::None, [ref]$date) -or
        $date -lt [datetime]'1901-01-01' -or $date -ge [datetime]'9999-12-31') {
        throw 'DataReferencia deve ser uma data valida no formato yyyy-MM-dd entre 1901-01-01 e 9999-12-30.'
    }
    return $date.Date
}

function Test-SingleEmailAddress {
    param([string]$Value)
    if ([string]::IsNullOrWhiteSpace($Value) -or $Value.Length -gt 320 -or $Value -match '[\x00-\x1f\x7f]' -or
        $Value -notmatch '^[^\s@<>";,\\]+@[^\s@<>";,\\]+\.[^\s@<>";,\\]+$') {
        throw 'Endereco de email ausente ou invalido; informe um unico endereco sem nome de exibicao.'
    }
    try { [void][System.Net.Mail.MailAddress]::new($Value) }
    catch { throw 'Endereco de email invalido.' }
}

function ConvertTo-OvertimeMinutes {
    param([AllowNull()][object]$Value)
    $text = ([string]$Value).Trim()
    if ($text -notmatch '^([0-9]{1,6}):([0-5][0-9])$') {
        throw 'CDHORAREAL invalido: esperado H:mm, com minutos entre 00 e 59. Nenhum aviso foi enviado.'
    }
    return ([long]$Matches[1] * 60 + [long]$Matches[2])
}

function Format-OvertimeMinutes {
    param([long]$Minutes)
    return ('{0}:{1:00}' -f [long][Math]::Floor($Minutes / 60), ($Minutes % 60))
}

function New-OvertimeSqlCommand {
    param([System.Data.SqlClient.SqlConnection]$Connection, [datetime]$ReferenceDate,
        [ValidatePattern('\A[0-9]{1,4}\z')][string]$Lotacao = '2271')
    $command = $Connection.CreateCommand()
    try {
        $command.CommandTimeout = 60
        $command.CommandText = @'
SELECT F.FUMATFUNC AS Matricula, F.FUNOMFUNC AS NomeFuncionario,
       F.FUEMAIL AS Email, CAST(C.CDDATA AS date) AS DataDia,
       C.CDHORAREAL AS HoraExtra
FROM CREDDEBI C
INNER JOIN FUNCIONA F
    ON F.FUCODEMP = C.CDEMPSIS AND F.FUMATFUNC = C.CDMATRICULA
WHERE C.CDEMPSIS = @Empresa
  AND F.FUSIGLA = @Lotacao
  AND C.CDTIPO = @Tipo
  AND C.CDDATA >= @InicioHistorico AND C.CDDATA < @FimReferencia
  AND (DATEDIFF(DAY, '19000101', CAST(C.CDDATA AS date)) % 7) BETWEEN 0 AND 4
ORDER BY F.FUMATFUNC, C.CDDATA;
'@
        [void]$command.Parameters.Add('@Empresa', [System.Data.SqlDbType]::VarChar, 3)
        $command.Parameters['@Empresa'].Value = '100'
        [void]$command.Parameters.Add('@Lotacao', [System.Data.SqlDbType]::VarChar, 4)
        $command.Parameters['@Lotacao'].Value = $Lotacao
        [void]$command.Parameters.Add('@Tipo', [System.Data.SqlDbType]::VarChar, 2)
        $command.Parameters['@Tipo'].Value = 'HE'
        [void]$command.Parameters.Add('@InicioHistorico', [System.Data.SqlDbType]::Date)
        $command.Parameters['@InicioHistorico'].Value = $ReferenceDate.AddMonths(-12).Date
        [void]$command.Parameters.Add('@FimReferencia', [System.Data.SqlDbType]::Date)
        $command.Parameters['@FimReferencia'].Value = $ReferenceDate.AddDays(1).Date
        return $command
    }
    catch { $command.Dispose(); throw }
}

function Get-OvertimeRecords {
    param([string]$Server, [datetime]$ReferenceDate, [string]$Lotacao = '2271')
    $builder = New-Object System.Data.SqlClient.SqlConnectionStringBuilder
    $builder['Data Source'] = $Server
    $builder['Initial Catalog'] = 'BD_Financas'
    $builder['Integrated Security'] = $true
    $builder['Connect Timeout'] = 15
    $builder['Encrypt'] = $true
    $builder['TrustServerCertificate'] = $true
    $builder['Application Name'] = 'PS Panel - Horas extras por lotacao'
    $connection = New-Object System.Data.SqlClient.SqlConnection
    $command = $null
    $reader = $null
    $records = [System.Collections.Generic.List[object]]::new()
    try {
        $connection.ConnectionString = $builder.ConnectionString
        $command = New-OvertimeSqlCommand -Connection $connection -ReferenceDate $ReferenceDate -Lotacao $Lotacao
        $connection.Open()
        $reader = $command.ExecuteReader()
        while ($reader.Read()) {
            $records.Add([pscustomobject]@{
                Matricula = [string]$reader['Matricula']
                NomeFuncionario = [string]$reader['NomeFuncionario']
                Email = [string]$reader['Email']
                DataDia = [datetime]$reader['DataDia']
                HoraExtra = [string]$reader['HoraExtra']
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

function Get-OvertimeNotifications {
    param([AllowEmptyCollection()][object[]]$Records, [datetime]$ReferenceDate, [ref]$Diagnostics)
    $ReferenceDate = $ReferenceDate.Date
    $summary = [ordered]@{
        RegistrosPeriodo = $Records.Count; RegistrosReferencia = 0; ColaboradoresReferencia = 0
        AbaixoLimite = 0; ExatamenteNoLimite = 0; AcimaLimite = 0; MaiorTotalMinutos = [long]0
    }
    $employees = @{}
    foreach ($record in $Records) {
        $day = ([datetime]$record.DataDia).Date
        if ($day -eq $ReferenceDate) { $summary.RegistrosReferencia++ }
        if ($day -lt $ReferenceDate.AddMonths(-12) -or $day -gt $ReferenceDate -or
            $day.DayOfWeek -in @([DayOfWeek]::Saturday, [DayOfWeek]::Sunday)) { continue }
        $id = ([string]$record.Matricula).Trim()
        if ([string]::IsNullOrWhiteSpace($id)) { throw 'Registro de hora extra sem matricula; nenhum aviso foi enviado.' }
        $name = ([string]$record.NomeFuncionario).Trim()
        $email = ([string]$record.Email).Trim()
        $minutes = ConvertTo-OvertimeMinutes $record.HoraExtra
        if (-not $employees.ContainsKey($id)) {
            $employees[$id] = [pscustomobject]@{ Matricula = $id; Nome = $name; Email = $email; Dias = @{} }
        }
        $employee = $employees[$id]
        if ($employee.Nome -cne $name -or $employee.Email -ine $email) {
            throw 'Cadastro divergente para a mesma matricula; nenhum aviso foi enviado.'
        }
        $key = $day.ToString('yyyy-MM-dd')
        if (-not $employee.Dias.ContainsKey($key)) {
            $employee.Dias[$key] = [pscustomobject]@{ Data = $day; Minutos = [long]0 }
        }
        $employee.Dias[$key].Minutos += $minutes
    }
    $referenceKey = $ReferenceDate.ToString('yyyy-MM-dd')
    foreach ($employee in ($employees.Values | Sort-Object Matricula)) {
        if (-not $employee.Dias.ContainsKey($referenceKey)) { continue }
        $total = [long]$employee.Dias[$referenceKey].Minutos
        $summary.ColaboradoresReferencia++
        if ($total -gt $summary.MaiorTotalMinutos) { $summary.MaiorTotalMinutos = $total }
        if ($total -lt 120) { $summary.AbaixoLimite++ }
        elseif ($total -eq 120) { $summary.ExatamenteNoLimite++ }
        else { $summary.AcimaLimite++ }
        if ($total -gt 120) {
            [pscustomobject]@{
                Matricula = $employee.Matricula; Nome = $employee.Nome; Email = $employee.Email
                MinutosReferencia = $employee.Dias[$referenceKey].Minutos
                Historico = @($employee.Dias.Values | Where-Object { $_.Minutos -gt 120 } | Sort-Object Data -Descending)
            }
        }
    }
    if ($null -ne $Diagnostics) { $Diagnostics.Value = [pscustomobject]$summary }
}

function New-OvertimeEmailHtml {
    param([object]$Notification, [datetime]$ReferenceDate, [bool]$TestMode, [string]$Lotacao = '2271')
    $historyRows = for ($index = 0; $index -lt $Notification.Historico.Count; $index++) {
        $day = $Notification.Historico[$index]
        $background = if ($day.Data.Date -eq $ReferenceDate.Date) { '#eff6ff' } elseif ($index % 2 -eq 0) { '#ffffff' } else { '#f8fafc' }
        $referenceLabel = if ($day.Data.Date -eq $ReferenceDate.Date) { ' <span style="font-size:11px;color:#1d4ed8;">&bull; Referência</span>' } else { '' }
        '<tr style="background:{0};"><td style="padding:12px 16px;border-bottom:1px solid #e2e8f0;">{1}{2}</td><td align="right" style="padding:12px 16px;border-bottom:1px solid #e2e8f0;font-weight:600;">{3}</td></tr>' -f $background, (ConvertTo-HtmlEncodedText $day.Data.ToString('dd/MM/yyyy')), $referenceLabel, (ConvertTo-HtmlEncodedText (Format-OvertimeMinutes $day.Minutos))
    }
    $testNotice = if ($TestMode) {
        '<tr><td style="padding:14px 28px;background:#fef3c7;color:#92400e;font-size:13px;"><strong>Modo de teste.</strong> Esta mensagem foi redirecionada ao email alternativo.</td></tr>'
    } else { '' }
    $routine = [System.IO.Path]::GetFileName($PSCommandPath)
    return @"
<!DOCTYPE html>
<html lang="pt-BR"><head><meta charset="utf-8"><meta name="viewport" content="width=device-width, initial-scale=1"></head>
<body style="margin:0;padding:0;background:#f1f5f9;color:#334155;font-family:'Segoe UI',Arial,sans-serif;">
<table role="presentation" width="100%" cellpadding="0" cellspacing="0" style="background:#f1f5f9;"><tr><td align="center" style="padding:28px 12px;">
<table role="presentation" width="680" cellpadding="0" cellspacing="0" style="width:100%;max-width:680px;background:#ffffff;border:1px solid #e2e8f0;border-radius:12px;overflow:hidden;">
<tr><td style="padding:28px;background:#0f172a;border-top:5px solid #22d3ee;">
<p style="margin:0 0 16px;color:#67e8f9;font-size:12px;letter-spacing:2px;font-weight:700;">PS PANEL &nbsp; / &nbsp; LOTAÇÃO $(ConvertTo-HtmlEncodedText $Lotacao)</p>
<h1 style="margin:0;color:#ffffff;font-size:26px;line-height:1.3;font-weight:700;">Atenção às horas extras</h1>
<p style="margin:10px 0 0;color:#cbd5e1;font-size:14px;line-height:1.6;">Acompanhamento da jornada &bull; $(ConvertTo-HtmlEncodedText $ReferenceDate.ToString('dd/MM/yyyy'))</p>
</td></tr>
$testNotice
<tr><td style="padding:28px 28px 18px;">
<p style="margin:0 0 12px;font-size:17px;line-height:1.6;">Olá, <strong>$(ConvertTo-HtmlEncodedText $Notification.Nome)</strong>.</p>
<p style="margin:0;color:#475569;font-size:14px;line-height:1.8;">Identificamos um total diário de horas extras <strong>acima de 2:00</strong> na data de referência.
Matrícula: <strong>$(ConvertTo-HtmlEncodedText $Notification.Matricula)</strong>.</p>
</td></tr>
<tr><td style="padding:0 28px 24px;">
<table role="presentation" width="100%" cellpadding="0" cellspacing="0" style="background:#f8fafc;border:1px solid #e2e8f0;border-radius:8px;">
<tr><td width="50%" style="padding:18px 12px;border-right:1px solid #e2e8f0;vertical-align:top;"><p style="margin:0 0 8px;font-size:11px;color:#64748b;">DATA DE REFERÊNCIA</p><p style="margin:0;font-size:16px;font-weight:700;color:#0f172a;">$(ConvertTo-HtmlEncodedText $ReferenceDate.ToString('dd/MM/yyyy'))</p></td>
<td width="50%" style="padding:18px 12px;vertical-align:top;"><p style="margin:0 0 8px;font-size:11px;color:#64748b;">TOTAL DE HORAS EXTRAS</p><p style="margin:0;font-size:26px;font-weight:700;color:#0f172a;">$(ConvertTo-HtmlEncodedText (Format-OvertimeMinutes $Notification.MinutosReferencia))</p></td>
</tr>
</table>
</td></tr>
<tr><td style="padding:0 28px 26px;">
<table role="presentation" width="100%" cellpadding="0" cellspacing="0"><tr><td style="padding:18px 20px;background:#fffbeb;border-left:4px solid #f59e0b;">
<h2 style="margin:0 0 8px;color:#92400e;font-size:16px;">O que você precisa fazer</h2>
<p style="margin:0 0 10px;font-size:14px;line-height:1.8;color:#78350f;">Conforme apontado pela auditoria, as horas extras devem respeitar o limite de <strong>2 horas diárias</strong>, previsto no art. 59 da CLT e no MGP. A extensão da jornada deve ser previamente acordada com a chefia e o gestor, que devem acompanhar o saldo e o prazo de compensação.</p>
<p style="margin:0;font-size:14px;line-height:1.8;color:#78350f;">Por favor, justifique ao seu gestor o motivo pelo qual realizou essa quantidade de horas extras.</p>
<p style="margin:10px 0 0;font-size:14px;line-height:1.8;color:#78350f;">Caso a realização dessas horas já tenha sido alinhada com o gestor, <strong>desconsidere este aviso</strong>.</p>
</td></tr></table>
</td></tr>
<tr><td style="padding:0 28px 14px;">
<h2 style="margin:0 0 8px;font-size:18px;color:#0f172a;">Seu histórico nos últimos 12 meses</h2>
<p style="margin:0;font-size:13px;line-height:1.8;color:#64748b;">$(ConvertTo-HtmlEncodedText $Notification.Historico.Count) dia(s) com total acima de 2:00 &bull;
$(ConvertTo-HtmlEncodedText $ReferenceDate.AddMonths(-12).ToString('dd/MM/yyyy')) a $(ConvertTo-HtmlEncodedText $ReferenceDate.ToString('dd/MM/yyyy')).</p>
</td></tr>
<tr><td style="padding:0 28px 24px;">
<table width="100%" cellpadding="0" cellspacing="0" style="border-collapse:collapse;border:1px solid #e2e8f0;font-size:13px;">
<thead><tr style="background:#f1f5f9;color:#475569;"><th align="left" style="padding:12px 16px;font-weight:600;">Dia</th><th align="right" style="padding:12px 16px;font-weight:600;">Total HE (h:mm)</th></tr></thead>
<tbody>$($historyRows -join '')</tbody>
</table>
<p style="margin:12px 0 0;font-size:12px;color:#64748b;line-height:1.7;">O histórico inclui a data de referência e considera somente dias úteis, com os registros de HE somados por dia. Totais iguais a 2:00 não geram aviso.</p>
</td></tr>
<tr><td style="padding:20px 28px;background:#f8fafc;border-top:1px solid #e2e8f0;font-size:11px;color:#64748b;line-height:1.8;">
Enviado em: <strong>$(ConvertTo-HtmlEncodedText (Get-Date).ToString('dd/MM/yyyy HH:mm:ss'))</strong><br>
Sistema: <strong>PS Panel</strong><br>
Rotina: <strong>$(ConvertTo-HtmlEncodedText $routine)</strong><br>
Servidor: <strong>$(ConvertTo-HtmlEncodedText ([System.Environment]::MachineName))</strong>
</td></tr>
</table>
</td></tr></table>
</body></html>
"@
}

$stage = 'validacao dos parametros'
$attempted = 0
$sent = 0
$failed = 0
try {
    if ([string]::IsNullOrWhiteSpace($SqlServer) -or $SqlServer.Length -gt 255 -or $SqlServer -match '[\x00-\x1f\x7f]') {
        throw 'SqlServer invalido.'
    }
    if ($Lotacao -cnotmatch '\A[0-9]{1,4}\z') {
        throw 'Lotacao deve conter de 1 a 4 digitos.'
    }
    $referenceDate = ConvertTo-ReferenceDate $DataReferencia
    $testMode = $PSBoundParameters.ContainsKey('EmailTeste')
    if ($testMode) { Test-SingleEmailAddress $EmailTeste }
    $hasEmailCopia = -not [string]::IsNullOrEmpty($EmailCopia)
    $copyRecipients = @()
    if ($hasEmailCopia) {
        if ($EmailCopia -match '[\x00-\x1f\x7f]') {
            throw 'EmailCopia nao aceita caracteres de controle.'
        }
        $copyRecipients = @($EmailCopia -split '[;,]' | ForEach-Object {
            $address = $_.Trim()
            Test-SingleEmailAddress $address
            $address
        })
    }
    $stage = 'consulta SQL de horas extras'
    $records = @(Get-OvertimeRecords -Server $SqlServer -ReferenceDate $referenceDate -Lotacao $Lotacao)
    $stage = 'avaliacao das horas extras e destinatarios'
    $diagnostics = $null
    $notifications = @(Get-OvertimeNotifications -Records $records -ReferenceDate $referenceDate -Diagnostics ([ref]$diagnostics))
    Write-Host "Origem SQL: $SqlServer / BD_Financas; empresa: 100; lotacao: $Lotacao; tipo: HE."
    Write-Host "Coleta: registros HE no periodo: $($diagnostics.RegistrosPeriodo); na referencia: $($diagnostics.RegistrosReferencia); colaboradores com HE no dia: $($diagnostics.ColaboradoresReferencia)."
    Write-Host "Totais diarios: abaixo de 2:00: $($diagnostics.AbaixoLimite); exatamente 2:00: $($diagnostics.ExatamenteNoLimite); acima de 2:00: $($diagnostics.AcimaLimite); maior total: $(Format-OvertimeMinutes $diagnostics.MaiorTotalMinutos)."
    if ($referenceDate.DayOfWeek -in @([DayOfWeek]::Saturday, [DayOfWeek]::Sunday)) {
        Write-Host 'A referencia e sabado ou domingo; esses dias sao excluidos da avaliacao.'
    }
    elseif ($diagnostics.RegistrosReferencia -eq 0) {
        Write-Host "Nenhum registro HE da empresa 100/lotacao $Lotacao foi retornado para a referencia. Confira a instancia, o banco e a data usados na consulta de comparacao."
    }
    elseif ($notifications.Count -eq 0) {
        Write-Host 'Foram encontrados registros HE, mas nenhum total diario ultrapassou 2:00. Totais iguais a 2:00 nao geram aviso.'
    }
    # Valida todos os destinatarios antes do primeiro envio.
    foreach ($notification in $notifications) {
        $recipient = if ($testMode) { $EmailTeste } else { $notification.Email }
        Test-SingleEmailAddress $recipient
    }
    $emailModuleLoaded = $false
    foreach ($notification in $notifications) {
        # Nao coloca nome, matricula ou email nos logs, inclusive em WhatIf.
        if (-not $PSCmdlet.ShouldProcess("colaborador da lotacao $Lotacao", 'Enviar aviso individual de horas extras')) { continue }
        $attempted++
        $stage = 'carregamento do modulo PSPanel.Email'
        if (-not $emailModuleLoaded) {
            Import-Module (Join-Path $PSScriptRoot 'modules/PSPanel.Email/PSPanel.Email.psm1') -ErrorAction Stop
            $emailModuleLoaded = $true
        }
        $stage = 'montagem do email individual'
        $recipient = if ($testMode) { $EmailTeste } else { $notification.Email }
        $subject = 'Atenção às horas extras - ' + $referenceDate.ToString('dd/MM/yyyy')
        if ($testMode) { $subject = '[TESTE] ' + $subject }
        $body = New-OvertimeEmailHtml -Notification $notification -ReferenceDate $referenceDate -TestMode $testMode -Lotacao $Lotacao
        $stage = 'preparacao dos parametros de envio'
        $emailParameters = @{
            To = $recipient
            Subject = $subject
            Body = $body
            BodyAsHtml = $true
        }
        if ($hasEmailCopia -and -not $testMode) { $emailParameters.Cc = $copyRecipients }
        $stage = 'envio de avisos individuais'
        try {
            Send-PSPanelEmail @emailParameters -ErrorAction Stop
            $sent++
        }
        catch {
            $failed++
            Write-Warning "Falha no envio do aviso ${attempted}: $(Get-SafeOvertimeErrorDiagnostic $_)."
        }
    }
    Write-Host "Referencia: $($referenceDate.ToString('yyyy-MM-dd')); colaboradores com excesso: $($notifications.Count); enviados: $sent; falhas: $failed."
    if ($failed -gt 0) { throw 'Um ou mais avisos nao foram enviados.' }
}
catch {
    # Nao publica erros do SQL/SMTP, que podem conter dados corporativos ou segredos.
    Write-Host "Resumo parcial: avisos iniciados: $attempted; enviados: $sent; falhas de envio: $failed."
    Write-Error "Falha na etapa: $stage; $(Get-SafeOvertimeErrorDiagnostic $_). Verifique parametros, dados e conectividade em ambiente autorizado." -ErrorAction Continue
    exit 1
}
