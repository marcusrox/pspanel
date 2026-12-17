const test = require('node:test');
const assert = require('node:assert/strict');
const fs = require('node:fs');
const os = require('node:os');
const path = require('node:path');
const { spawnSync } = require('node:child_process');

// Segue a restricao dos testes de horas extras: nao contornar o bloqueio local
// do Kaspersky a scripts temporarios. Execucao somente em ambiente autorizado.
const enabled = process.env.PSPANEL_RUN_BANK_HOURS_TESTS === '1';
const sourcePath = path.join(__dirname, '../scripts-ps/Notificar-BancoHoras-Lotacao.ps1');

test('banco de horas: periodos, limites, saldo negativo, HTML e envio individual', {
    skip: enabled ? false : 'PowerShell isolado depende de ambiente autorizado; bloqueio local do Kaspersky.'
}, () => {
    const source = fs.readFileSync(sourcePath, 'utf8').replace(/^\uFEFF/, '');
    const marker = "$stage = 'validacao dos parametros'";
    assert.equal(source.split(marker).length, 2);
    const scenario = `
$p = Get-BankHoursPeriod '2027-01-01'
if ($p.Competencia -ne '202612' -or $p.Inicio.ToString('yyyy-MM-dd') -ne '2026-12-16' -or
    $p.Fim.ToString('yyyy-MM-dd') -ne '2026-12-31' -or $p.Fechamento.ToString('yyyy-MM-dd') -ne '2027-01-15') { throw 'Virada de ano' }
if ((Get-BankHoursPeriod '2028-03-01').Fim.Day -ne 29) { throw 'Ano bissexto' }
if ((Get-BankHoursPeriod '2027-03-01').Fim.Day -ne 28) { throw 'Fevereiro' }
if ((Get-BankHoursPeriod '2027-01-20').Competencia -ne '202612') { throw 'Execucao manual' }
foreach ($value in @('2027-02-30', '01/01/2027', '')) {
    $rejected = $false
    try { Get-BankHoursPeriod $value | Out-Null } catch { $rejected = $true }
    if (-not $rejected) { throw 'Data invalida aceita' }
}
foreach ($item in @(@(-61, 'Normal'), @(1499, 'Normal'), @(1500, 'Atenção'), @(1800, 'Atenção'), @(1801, 'Alerta'))) {
    if ((Get-BankHoursStatus $item[0]).Nome -ne $item[1]) { throw 'Faixa incorreta' }
}
if ((Format-BankHoursMinutes -61) -ne '-01:01' -or (Format-BankHoursMinutes 1801) -ne '30:01') { throw 'Formatacao' }
function Import-Module { [CmdletBinding()] param($Name) }
function Get-BankHoursRecords {
    param($Server, $Period, $Lotacao)
    if ($Lotacao -ne '0123') { throw 'Lotacao nao chegou a consulta' }
    $balances = @(-61, 1499, 1500, 1800, 1801, [DBNull]::Value)
    foreach ($id in 0..5) {
        [pscustomobject]@{ Matricula = [string]$id; Nome = '<b>Pessoa</b>';
            Email = $(if ($id -lt 2) { '' } else { 'real@example.com' });
            Inicial = $(if ($id -eq 5) { [DBNull]::Value } else { [long]($balances[$id] - 30) });
            Creditos = [long]60; Debitos = [long]30; QuantidadeSaldos = 1; Invalidos = 0 }
    }
}
function Send-PSPanelEmail {
    [CmdletBinding()] param($To, $Subject, $Body, [switch]$BodyAsHtml, [string[]]$Cc = @())
    if (-not $BodyAsHtml) { throw 'HTML nao habilitado' }
    if ($testMode -and ($To -ne 'teste@example.com' -or $Subject -notlike '[[]TESTE[]]*' -or $Cc.Count -ne 0)) { throw 'Modo de teste incorreto' }
    if ($Body -notlike '*LOTAÇÃO 0123*' -or $Subject -notlike '*Lotacao 0123*') { throw 'Lotacao ausente no email' }
    if (-not $testMode) {
        if ($Subject -like '*Consolidado*') {
            if ($To -ne 'gestor@example.com' -or $Cc.Count -ne 0) { throw 'Gestor com copia ou destinatario incorreto' }
        } elseif ($To -ne 'real@example.com' -or $Cc.Count -ne 2 -or $Cc[0] -ne 'chefia@example.com' -or $Cc[1] -ne 'acompanhamento@example.com') { throw 'Copia individual incorreta' }
    }
    if ($Body -notlike '*&lt;b&gt;Pessoa&lt;/b&gt;*' -or $Body -notlike '*15/01/2027*') { throw 'HTML incorreto' }
    if ($Subject -like '*Consolidado*') {
        foreach ($text in @('Normal', 'Atenção', 'Alerta', '-01:01', '24:59', '25:00', '30:00', '30:01', 'Não enviado — situação Normal')) {
            if (-not $Body.Contains($text)) { throw 'Consolidado incompleto' }
        }
        if ($Body -match 'Sem dados|Indisponível|Não enviado — sem saldo inicial') { throw 'Saldo nulo no consolidado' }
        if (($testMode -and $Body -notlike '*redirecionados*') -or $Body -notlike '*Colaboradores com saldo disponível: <strong>5</strong>*') { throw 'Consolidado incorreto' }
        $expected = if ($script:SimulateFailure) { 'Não enviado — falha no envio' } elseif ($testMode) { 'Enviado — redirecionado para teste' } else { 'Enviado' }
        if (-not $Body.Contains($expected)) { throw 'Resultado individual incorreto' }
        Write-Host 'CONSOLIDADO_SIMULADO'
        return
    }
    if ($Body -match 'Movimentações:|Composição do saldo|Saldo inicial da competência|Créditos \(HE\)|Débitos \(AS e AE\)|Faixas de acompanhamento:') { throw 'Detalhes removidos presentes no HTML' }
    if ($Body -notlike '*Saldo acumulado (hh:mm)*' -or $Body -notlike '*font-size:32px*') { throw 'Saldo sem destaque' }
    if ($Body -match 'Situação: Normal') { throw 'Envio indevido para Normal' }
    if ($script:SimulateFailure) { throw 'Falha SMTP ficticia' }
    Write-Host 'ENVIO_SIMULADO'
}
`;
    const directory = fs.mkdtempSync(path.join(os.tmpdir(), 'pspanel-bank-hours-'));
    try {
        const file = path.join(directory, 'Notificar-BancoHoras-Lotacao.ps1');
        const content = source.replace(marker, '$script:SimulateFailure = $false\n' + scenario + '\n' + marker);
        fs.writeFileSync(file, '\uFEFF' + content);
        const run = (extra = [], testMode = true) => spawnSync('powershell.exe', [
            '-NoProfile', '-File', file, '-SqlServer', 'SQL-FICTICIO',
            '-DataExecucao', '2027-01-01', ...(extra.includes('-Lotacao') ? [] : ['-Lotacao', '0123']), '-EmailGestor', 'gestor@example.com',
            ...(testMode ? ['-EmailTeste', 'teste@example.com'] : []), ...extra
        ], { encoding: 'utf8', timeout: 20000 });
        const result = run();
        assert.equal(result.status, 0, result.stderr);
        assert.equal((result.stdout.match(/ENVIO_SIMULADO/g) || []).length, 3);
        assert.equal((result.stdout.match(/CONSOLIDADO_SIMULADO/g) || []).length, 1);
        assert.match(result.stdout, /sem saldo inicial: 1/);
        assert.match(result.stdout, /situacao Normal \(sem envio\): 2/);
        for (const separator of [';', ',']) {
            const cc = ['-EmailCopia', 'chefia@example.com' + separator + ' acompanhamento@example.com'];
            for (const testMode of [true, false]) {
                const copied = run(cc, testMode);
                assert.equal(copied.status, 0, copied.stderr);
                assert.equal((copied.stdout.match(/ENVIO_SIMULADO/g) || []).length, 3);
                assert.equal((copied.stdout.match(/CONSOLIDADO_SIMULADO/g) || []).length, 1);
            }
        }
        for (const args of [
            ['-Lotacao', '12;3'], ['-Lotacao', '12345'],
            ['-EmailCopia', 'chefia@example.com;invalido'], ['-EmailCopia', 'chefia@example.com;'],
            ['-EmailCopia', 'chefia@example.com\nBcc:outro@example.com']
        ]) {
            const invalid = run(args);
            assert.equal(invalid.status, 1);
            assert.doesNotMatch(invalid.stdout, /ENVIO_SIMULADO|CONSOLIDADO_SIMULADO/);
        }
        const preview = run(['-WhatIf']);
        assert.equal(preview.status, 0, preview.stderr);
        assert.doesNotMatch(preview.stdout, /ENVIO_SIMULADO/);
        assert.doesNotMatch(preview.stdout, /CONSOLIDADO_SIMULADO/);
        fs.writeFileSync(file, '\uFEFF' + content.replace('$script:SimulateFailure = $false', '$script:SimulateFailure = $true'));
        const failure = run();
        assert.equal(failure.status, 1);
        assert.equal((failure.stdout.match(/CONSOLIDADO_SIMULADO/g) || []).length, 1);
        assert.match(failure.stdout, /falhas: 3/);
    } finally {
        fs.rmSync(directory, { recursive: true, force: true });
    }
});
