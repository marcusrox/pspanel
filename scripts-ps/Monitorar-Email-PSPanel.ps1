#requires -Version 5.1

<#
.SYNOPSIS
    Verifica o servico de email do PS Panel e apresenta todo o diagnostico na saida padrao.
.DESCRIPTION
    Usa o modulo e a configuracao SMTP compartilhados pelos scripts do PS Panel.
    Verifica carregamento das bibliotecas, configuracao, DNS, conexao TCP,
    negociacao SMTP/TLS, autenticacao e resposta ao comando NOOP.
    Mostra hostname, IPs resolvidos, endpoints da sondagem TCP, tempos por etapa,
    protocolo/cifra TLS, capacidades SMTP e mecanismos de autenticacao anunciados.
    Nao envia emails, nao gera arquivos e nao altera a configuracao.
    Cada execucao faz uma verificacao; use Agendamentos para monitorar periodicamente.
    Sucesso retorna codigo 0. Falha retorna codigo 1, com diagnostico na saida
    padrao, sem Write-Error, cores ANSI ou exposicao de credenciais/destinatarios.
.PARAMETER TimeoutSegundos
    Tempo limite opcional, de 1 a 120 segundos por etapa de rede. Padrao: 15.
    Valores invalidos tambem sao relatados na saida padrao, com codigo 1.
.EXAMPLE
    .\Monitorar-Email-PSPanel.ps1
.EXAMPLE
    .\Monitorar-Email-PSPanel.ps1 -TimeoutSegundos 30
.INPUTS
    Nenhum.
.OUTPUTS
    Linhas de texto na saida padrao com horario, etapa, resultado e resumo final.
.NOTES
    Requer configuracao de email salva no PS Panel e acesso ao servidor SMTP.
    Reutiliza PSPanel.Email e as bibliotecas MailKit/MimeKit locais.
    Usa TLS na porta 465 e STARTTLS obrigatorio na porta 587, com validacao de
    certificado e revogacao habilitadas, conforme o modulo compartilhado.
    Faz autenticacao real com a conta configurada; nao confirma entrega de
    mensagens, permissoes de destinatarios ou aceitacao de um remetente especifico.
    Nao depende de notificacoes por email para apresentar falhas. Nenhuma
    mensagem interna de excecao ou resposta bruta do servidor e publicada.
#>
param(
    [string]$TimeoutSegundos = '15'
)

Set-StrictMode -Version 2.0
$ErrorActionPreference = 'Stop'
$WarningPreference = 'SilentlyContinue'
$VerbosePreference = 'SilentlyContinue'
$DebugPreference = 'SilentlyContinue'
$InformationPreference = 'SilentlyContinue'
$ProgressPreference = 'SilentlyContinue'

function Write-EmailMonitorStatus {
    param([string]$Status, [string]$Stage, [string]$Detail)
    # Console.Out garante stdout mesmo dentro de funcoes que retornam objetos.
    [Console]::Out.WriteLine(('[{0}] [{1}] {2}: {3}' -f
        (Get-Date).ToString('yyyy-MM-dd HH:mm:ss'), $Status, $Stage,
        ($Detail -replace '[\x00-\x1f\x7f]', ' ')))
}

function Import-EmailMonitorModule {
    $modulePath = Join-Path $PSScriptRoot 'modules/PSPanel.Email/PSPanel.Email.psm1'
    return Import-Module -Name $modulePath -PassThru -ErrorAction Stop -WarningAction SilentlyContinue -Verbose:$false
}

function Get-EmailMonitorConfiguration {
    param([object]$Module)
    # A leitura e validacao permanecem no modulo compartilhado, sem duplicar segredos.
    return & $Module { Get-PSPanelEmailConfiguration }
}

function Test-EmailMonitorDns {
    param([string]$Server, [int]$TimeoutMilliseconds)
    $task = [System.Net.Dns]::GetHostAddressesAsync($Server)
    if (-not $task.Wait($TimeoutMilliseconds)) {
        throw [System.TimeoutException]::new()
    }
    $addresses = @($task.GetAwaiter().GetResult())
    if ($addresses.Count -eq 0) { throw [System.Net.Sockets.SocketException]::new() }
    return $addresses
}

function Test-EmailMonitorTcp {
    param([string]$Server, [int]$Port, [int]$TimeoutMilliseconds)
    $probe = [System.Net.Sockets.TcpClient]::new()
    $clock = [System.Diagnostics.Stopwatch]::StartNew()
    try {
        $task = $probe.ConnectAsync($Server, $Port)
        if (-not $task.Wait($TimeoutMilliseconds)) {
            throw [System.TimeoutException]::new()
        }
        [void]$task.GetAwaiter().GetResult()
        return [pscustomobject]@{
            LocalEndpoint = $probe.Client.LocalEndPoint.ToString()
            RemoteEndpoint = $probe.Client.RemoteEndPoint.ToString()
            DurationMilliseconds = [long]$clock.Elapsed.TotalMilliseconds
        }
    }
    finally { $clock.Stop(); $probe.Dispose() }
}

function Get-EmailMonitorOptionalProperty {
    param([object]$Object, [string]$Name)
    try {
        $value = $Object.$Name
        if ($null -ne $value -and [string]$value -ne '') { return [string]$value }
    } catch { }
    return 'nao informado pela plataforma'
}

function Write-EmailMonitorTlsDetails {
    param([object]$Client)
    # Metadados opcionais nao devem tornar a verificacao indisponivel em runtimes antigos.
    Write-EmailMonitorStatus 'INFO' 'TLS negociado' ('Protocolo: {0}; cifra: {1}; algoritmo: {2}; forca: {3} bits.' -f
        (Get-EmailMonitorOptionalProperty $Client 'SslProtocol'),
        (Get-EmailMonitorOptionalProperty $Client 'SslCipherSuite'),
        (Get-EmailMonitorOptionalProperty $Client 'SslCipherAlgorithm'),
        (Get-EmailMonitorOptionalProperty $Client 'SslCipherStrength'))
    Write-EmailMonitorStatus 'INFO' 'Capacidades SMTP' (Get-EmailMonitorOptionalProperty $Client 'Capabilities')
}

function Write-EmailMonitorAuthenticationDetails {
    param([object]$Client)
    $mechanisms = @($Client.AuthenticationMechanisms | Sort-Object)
    $description = if ($mechanisms.Count) { $mechanisms -join ', ' } else { 'nenhum' }
    Write-EmailMonitorStatus 'INFO' 'Autenticacao SMTP' ('Mecanismos anunciados apos TLS: {0}. Negociacao automatica pelo MailKit; usuario e senha omitidos.' -f $description)
}

function New-EmailMonitorClient {
    return [MailKit.Net.Smtp.SmtpClient]::new()
}

function Get-EmailMonitorFailureReason {
    param([System.Management.Automation.ErrorRecord]$Record, [string]$Stage)
    $exception = $Record.Exception
    while ($null -ne $exception) {
        $type = $exception.GetType().Name
        if ($type -in @('TimeoutException', 'OperationCanceledException', 'TaskCanceledException')) {
            return 'Tempo limite excedido. Verifique conectividade, firewall e disponibilidade do servidor.'
        }
        if ($type -eq 'SocketException') {
            return ('Falha de rede ({0}). Verifique DNS, porta, firewall e servidor SMTP.' -f $exception.SocketErrorCode)
        }
        if ($type -eq 'SslHandshakeException' -or
            ($type -eq 'AuthenticationException' -and $Stage -eq 'SMTP e TLS')) {
            return 'Falha na negociacao TLS. Verifique certificado, cadeia de confianca, revogacao e relogio do servidor.'
        }
        if ($type -eq 'AuthenticationException' -and $Stage -eq 'Autenticacao SMTP') {
            return 'Autenticacao recusada. Confira a conta configurada e as politicas de autenticacao SMTP do provedor.'
        }
        if ($type -eq 'SmtpCommandException') {
            return ('Comando SMTP recusado (codigo {0}). Verifique as politicas do servidor.' -f [int]$exception.StatusCode)
        }
        $exception = $exception.InnerException
    }
    switch ($Stage) {
        'Parametros' { return 'TimeoutSegundos deve ser um numero inteiro de 1 a 120.' }
        'Bibliotecas' { return 'Nao foi possivel carregar PSPanel.Email e suas DLLs. Verifique arquivos, permissoes e compatibilidade do PowerShell.' }
        'Configuracao' { return 'Configuracao SMTP ausente, ilegivel ou invalida. Confira os campos de email nas Configuracoes do PS Panel e a compatibilidade entre porta e TLS.' }
        'Autenticacao SMTP' { return 'Nao foi possivel autenticar. Confira credenciais e politicas de autenticacao SMTP.' }
        default { return 'A etapa nao foi concluida. Verifique disponibilidade, acesso e compatibilidade do servidor SMTP.' }
    }
}

$monitorStage = 'Parametros'
$monitorExitCode = 1
$monitorClient = $null
$monitorCancellation = $null
$monitorClock = [System.Diagnostics.Stopwatch]::StartNew()
try {
    $timeout = 0
    if (-not [int]::TryParse($TimeoutSegundos, [ref]$timeout) -or $timeout -lt 1 -or $timeout -gt 120) {
        throw 'Timeout invalido.'
    }
    $timeoutMilliseconds = $timeout * 1000
    Write-EmailMonitorStatus 'INFO' 'Monitoramento' 'Verificacao iniciada. Nenhum email sera enviado.'
    Write-EmailMonitorStatus 'INFO' 'Ambiente' ('PowerShell {0}; limite por etapa: {1} s.' -f $PSVersionTable.PSVersion, $timeout)

    $monitorStage = 'Bibliotecas'
    $module = Import-EmailMonitorModule
    Write-EmailMonitorStatus 'OK' $monitorStage 'Modulo de email e bibliotecas carregados.'

    $monitorStage = 'Configuracao'
    $config = Get-EmailMonitorConfiguration -Module $module
    Write-EmailMonitorStatus 'OK' $monitorStage ('Servidor: {0}; porta: {1}; seguranca: {2}. Conta e senha omitidas.' -f $config.Host, $config.Port, $config.Security)

    $monitorStage = 'DNS'
    Write-EmailMonitorStatus 'INFO' $monitorStage ('Resolvendo servidor: {0}; limite: {1} s.' -f $config.Host, $timeout)
    $stepClock = [System.Diagnostics.Stopwatch]::StartNew()
    $resolvedAddresses = @(Test-EmailMonitorDns -Server $config.Host -TimeoutMilliseconds $timeoutMilliseconds)
    foreach ($address in $resolvedAddresses) {
        Write-EmailMonitorStatus 'OK' $monitorStage ('IP resolvido: {0}; familia: {1}.' -f $address.IPAddressToString, $address.AddressFamily)
    }
    Write-EmailMonitorStatus 'OK' $monitorStage ('Resolucao concluida em {0} ms.' -f [long]$stepClock.Elapsed.TotalMilliseconds)

    $monitorStage = 'TCP'
    Write-EmailMonitorStatus 'INFO' $monitorStage ('Conectando ao servidor {0}, porta {1}; limite: {2} s. IPs candidatos: {3}.' -f
        $config.Host, $config.Port, $timeout, (($resolvedAddresses | ForEach-Object { $_.IPAddressToString }) -join ', '))
    $tcpResult = Test-EmailMonitorTcp -Server $config.Host -Port $config.Port -TimeoutMilliseconds $timeoutMilliseconds
    Write-EmailMonitorStatus 'OK' $monitorStage ('Sondagem conectada; origem: {0}; destino: {1}; tempo: {2} ms.' -f
        $tcpResult.LocalEndpoint, $tcpResult.RemoteEndpoint, $tcpResult.DurationMilliseconds)

    $monitorStage = 'SMTP e TLS'
    Write-EmailMonitorStatus 'INFO' $monitorStage ('Abrindo sessao SMTP com {0}, porta {1}, modo {2}; validacao de certificado e revogacao habilitadas.' -f
        $config.Host, $config.Port, $config.Security)
    $monitorClient = New-EmailMonitorClient
    $monitorClient.CheckCertificateRevocation = $true
    $monitorClient.Timeout = $timeoutMilliseconds
    $socketOption = if ($config.Port -eq 465) {
        [MailKit.Security.SecureSocketOptions]::SslOnConnect
    } else {
        [MailKit.Security.SecureSocketOptions]::StartTls
    }
    $monitorCancellation = [System.Threading.CancellationTokenSource]::new($timeoutMilliseconds)
    $stepClock.Restart()
    $monitorClient.Connect($config.Host, $config.Port, $socketOption, $monitorCancellation.Token)
    if (-not $monitorClient.IsSecure) { throw 'Conexao sem TLS.' }
    Write-EmailMonitorStatus 'OK' $monitorStage ('Conexao SMTP segura estabelecida; certificado validado; tempo: {0} ms.' -f [long]$stepClock.Elapsed.TotalMilliseconds)
    Write-EmailMonitorTlsDetails -Client $monitorClient

    $monitorStage = 'Autenticacao SMTP'
    Write-EmailMonitorAuthenticationDetails -Client $monitorClient
    $stepClock.Restart()
    $monitorCancellation.CancelAfter($timeoutMilliseconds)
    $monitorClient.Authenticate($config.Username, $config.Password, $monitorCancellation.Token)
    if (-not $monitorClient.IsAuthenticated) { throw 'Autenticacao nao confirmada.' }
    Write-EmailMonitorStatus 'OK' $monitorStage ('Conta configurada autenticada com sucesso; tempo: {0} ms.' -f [long]$stepClock.Elapsed.TotalMilliseconds)

    $monitorStage = 'Resposta SMTP'
    Write-EmailMonitorStatus 'INFO' $monitorStage 'Enviando NOOP na sessao autenticada.'
    $stepClock.Restart()
    $monitorCancellation.CancelAfter($timeoutMilliseconds)
    $monitorClient.NoOp($monitorCancellation.Token)
    Write-EmailMonitorStatus 'OK' $monitorStage ('Servidor respondeu ao comando NOOP apos a autenticacao; tempo: {0} ms.' -f [long]$stepClock.Elapsed.TotalMilliseconds)
    $monitorExitCode = 0
}
catch {
    # Somente textos controlados e o nome do tipo sao publicados, nunca Exception.Message.
    $reason = Get-EmailMonitorFailureReason -Record $_ -Stage $monitorStage
    Write-EmailMonitorStatus 'ERRO' $monitorStage $reason
    Write-EmailMonitorStatus 'INFO' 'Diagnostico' ('Tipo: {0}; categoria: {1}.' -f $_.Exception.GetType().Name, $_.CategoryInfo.Category)
}
finally {
    if ($null -ne $monitorClient) {
        try {
            if ($monitorClient.IsConnected) {
                $monitorClient.Disconnect($false, [System.Threading.CancellationToken]::None)
            }
        }
        catch { Write-EmailMonitorStatus 'AVISO' 'Encerramento' 'Nao foi possivel encerrar a sessao SMTP normalmente.' }
        try { $monitorClient.Dispose() }
        catch { Write-EmailMonitorStatus 'AVISO' 'Encerramento' 'Nao foi possivel liberar o cliente SMTP normalmente.' }
    }
    if ($null -ne $monitorCancellation) { $monitorCancellation.Dispose() }
    $monitorClock.Stop()
}

$monitorResult = if ($monitorExitCode -eq 0) { 'SERVICO DISPONIVEL' } else { 'FALHA NO MONITORAMENTO' }
Write-EmailMonitorStatus 'RESUMO' $monitorResult ('Duracao: {0} ms; codigo de saida: {1}. Sem envio de emails.' -f
    [long]$monitorClock.Elapsed.TotalMilliseconds, $monitorExitCode)
exit $monitorExitCode
