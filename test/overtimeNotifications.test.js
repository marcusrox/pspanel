const test = require('node:test');
const assert = require('node:assert/strict');
const fs = require('node:fs');
const os = require('node:os');
const path = require('node:path');
const { spawnSync } = require('node:child_process');

const executable = process.platform === 'win32' ? 'pwsh.exe' : 'pwsh';
// Testes de processo sao opt-in: o Kaspersky deste host bloqueou os scripts
// temporarios. Nao repetir automaticamente nem contornar a protecao local.
const enabled = process.env.PSPANEL_RUN_OVERTIME_POWERSHELL_TESTS === '1';
const available = enabled && spawnSync(executable, ['-NoProfile', '-Command', '$PSVersionTable.PSVersion.Major'], {
    encoding: 'utf8', timeout: 10000
}).status === 0;
const skipReason = !enabled
    ? 'Testes PowerShell isolados dependem de ambiente autorizado; bloqueados pelo Kaspersky neste host.'
    : (!available ? 'PowerShell 7 indisponivel.' : false);
const sourcePath = path.join(__dirname, '../scripts-ps/Notificar-HorasExtras-Lotacao.ps1');
const original = fs.readFileSync(sourcePath, 'utf8').replace(/^\uFEFF/, '');
const marker = "$stage = 'validacao dos parametros'";

function runScript(content, args = []) {
    const directory = fs.mkdtempSync(path.join(os.tmpdir(), 'pspanel-overtime-test-'));
    try {
        const file = path.join(directory, 'Notificar-HorasExtras-Lotacao.ps1');
        // BOM permite que o mesmo arquivo de teste seja interpretado pelo PowerShell 5.1.
        fs.writeFileSync(file, '\uFEFF' + content);
        return spawnSync(executable, ['-NoProfile', '-File', file, ...args], {
            encoding: 'utf8', timeout: 20000
        });
    } finally {
        fs.rmSync(directory, { recursive: true, force: true });
    }
}

function runScenario(scenario, args = ['-DataReferencia', '2026-12-15']) {
    assert.equal(original.split(marker).length, 2, 'bootstrap deve ser substituido exatamente uma vez');
    const mocks = `
$script:Scenario = '${scenario}'
function Import-Module { [CmdletBinding()] param($Name) Write-Host 'MODULO_SIMULADO' }
function Get-OvertimeRecords {
    param($Server, $ReferenceDate, $Lotacao)
    Write-Host ('SQL_SIMULADO:' + $ReferenceDate.ToString('yyyy-MM-dd'))
    Write-Host ('LOTACAO_SIMULADA:' + $Lotacao)
    if ($script:Scenario -eq 'sql-error') { throw 'segredo-ficticio de conexao' }
    if ($script:Scenario -eq 'empty') { return }
    function Row($id, $date, $hours) {
        [pscustomobject]@{ Matricula = $id; NomeFuncionario = '<script>ficticio</script>'; Email = ($id + '@example.com'); DataDia = [datetime]$date; HoraExtra = $hours }
    }
    if ($script:Scenario -eq 'reference-dec14') { return (Row 'a' '2026-12-14' '02:16') }
    if ($script:Scenario -eq 'under-limit') { return @((Row 'a' '2026-12-14' '01:46'), (Row 'b' '2026-12-14' '02:00')) }
    $rows = @(
        (Row 'a' '2026-12-15T08:30:00' '1:15'), (Row 'a' '2026-12-15T18:00:00' '1:00'),
        (Row 'a' '2025-12-15' '3:00'), (Row 'a' '2025-12-12' '9:00'),
        (Row 'a' '2026-12-16' '9:00'), (Row 'a' '2026-12-12' '9:00'),
        (Row 'a' '2026-12-13' '9:00'), (Row 'a' '2026-12-02' '2:00'),
        (Row 'a' '2026-12-01' '1:30'), (Row 'a' '2026-12-01' '1:00'),
        (Row 'b' '2026-12-15' '2:00'), (Row 'c' '2026-12-15' '1:59'),
        (Row 'd' '2026-12-01' '4:00')
    )
    if ($script:Scenario -eq 'invalid-duration') { $rows += Row 'z' '2026-12-15' '2:60' }
    if ($script:Scenario -eq 'invalid-recipient') { $rows += Row 'invalido;' '2026-12-15' '2:01' }
    if ($script:Scenario -eq 'smtp-error') { $rows += Row 'z' '2026-12-15' '2:01' }
    if ($script:Scenario -eq 'conflict') { $rows[1].Email = 'outra@example.com' }
    return $rows
}
function Send-PSPanelEmail {
    [CmdletBinding()] param($To, $Subject, $Body, [switch]$BodyAsHtml, [string[]]$Cc = @())
    if ($script:Scenario -eq 'smtp-error' -and $To -eq 'a@example.com') { throw 'segredo-ficticio SMTP' }
    if (-not $BodyAsHtml) { throw 'HTML nao habilitado' }
    Write-Host ('EMAIL_SIMULADO:' + (@{ To = $To; Subject = $Subject; Body = $Body; Cc = @($Cc) } | ConvertTo-Json -Compress))
}
if ($script:Scenario -eq 'render-error') {
    function New-OvertimeEmailHtml {
        param($Notification, $ReferenceDate, $TestMode, $Lotacao)
        throw 'segredo-ficticio montagem a@example.com'
    }
}
`;
    return runScript(original.replace(marker, mocks + '\n' + marker), ['-SqlServer', 'SQL-FICTICIO', ...args]);
}

function emails(result) {
    return result.stdout.split(/\r?\n/).filter(line => line.startsWith('EMAIL_SIMULADO:'))
        .map(line => JSON.parse(line.slice('EMAIL_SIMULADO:'.length)));
}

test('horas extras: parser de duracao, datas e parametros SQL sem abrir conexao', { skip: skipReason }, () => {
    const quotedPath = "'" + sourcePath.replace(/'/g, "''") + "'";
    const result = runScript(`
Set-StrictMode -Version 2.0
$ErrorActionPreference = 'Stop'
$errors = $null
$ast = [System.Management.Automation.Language.Parser]::ParseFile(${quotedPath}, [ref]$null, [ref]$errors)
if ($errors.Count) { throw 'Erro de sintaxe' }
foreach ($node in $ast.EndBlock.Statements) {
    if ($node -is [System.Management.Automation.Language.FunctionDefinitionAst]) { . ([scriptblock]::Create($node.Extent.Text)) }
}
foreach ($item in @(@('0:00', 0), @('2:00', 120), @('2:01', 121), @(' 02:15 ', 135), @('25:30', 1530))) {
    if ((ConvertTo-OvertimeMinutes $item[0]) -ne $item[1]) { throw 'Conversao de duracao incorreta' }
}
foreach ($value in @($null, '', '2', '2:60', '2:1', '-2:00', '2:00:00', 'a:00', '1.5:00')) {
    $failed = $false
    try { ConvertTo-OvertimeMinutes $value | Out-Null } catch { $failed = $true }
    if (-not $failed) { throw 'Duracao invalida aceita' }
}
if ((Format-OvertimeMinutes 1530) -ne '25:30') { throw 'Formatacao incorreta' }
foreach ($value in @('a@example.com' + [char]10, 'Nome <a@example.com>', 'a@example.com;b@example.com')) {
    $failed = $false
    try { Test-SingleEmailAddress $value | Out-Null } catch { $failed = $true }
    if (-not $failed) { throw 'Email invalido aceito' }
}
foreach ($date in @([datetime]'2026-12-12', [datetime]'2026-12-13')) {
    $record = [pscustomobject]@{ Matricula = 'teste'; NomeFuncionario = 'Teste'; Email = 'teste@example.com'; DataDia = $date; HoraExtra = '2:01' }
    if (@(Get-OvertimeNotifications -Records @($record) -ReferenceDate $date).Count -ne 0) { throw 'Fim de semana gerou aviso' }
}
foreach ($value in @('2026-02-30', '15/12/2026', '2026-12-15T12:00:00', '1900-12-31', '9999-12-31')) {
    $failed = $false
    try { ConvertTo-ReferenceDate $value | Out-Null } catch { $failed = $true }
    if (-not $failed) { throw 'Referencia invalida aceita' }
}
$connection = [System.Data.SqlClient.SqlConnection]::new()
$command = $null
try {
    foreach ($date in @([datetime]'2026-12-15', [datetime]'2024-02-29')) {
        $command = New-OvertimeSqlCommand -Connection $connection -ReferenceDate $date
        if ($command.Parameters.Count -ne 5 -or $command.CommandTimeout -ne 60) { throw 'Contrato SQL incorreto' }
        if ($command.Parameters['@InicioHistorico'].Value -ne $date.AddMonths(-12)) { throw 'Inicio incorreto' }
        if ($command.Parameters['@FimReferencia'].Value -ne $date.AddDays(1)) { throw 'Fim incorreto' }
        if ($command.Parameters['@Lotacao'].Value -ne '2271' -or $command.Parameters['@Empresa'].Value -ne '100' -or $command.Parameters['@Tipo'].Value -ne 'HE') { throw 'Filtro incorreto' }
        if ($command.CommandText -notmatch 'C.CDDATA >= @InicioHistorico AND C.CDDATA < @FimReferencia' -or $command.CommandText -notmatch 'BETWEEN 0 AND 4') { throw 'Intervalo ou dias uteis ausentes' }
        $command.Dispose()
    }
    $command = New-OvertimeSqlCommand -Connection $connection -ReferenceDate ([datetime]'2026-12-15') -Lotacao '0123'
    if ($command.Parameters['@Lotacao'].Value -ne '0123') { throw 'Lotacao personalizada nao chegou ao SQL' }
    if ($command.Parameters['@Lotacao'].Size -ne 4) { throw 'Tamanho do parametro incorreto' }
} finally { if ($null -ne $command) { $command.Dispose() }; $connection.Dispose() }
Write-Host 'UNIDADES_APROVADAS'
`);
    assert.equal(result.status, 0, result.stderr);
    assert.match(result.stdout, /UNIDADES_APROVADAS/);
});

test('horas extras: soma diaria, limite estrito e historico individual de 12 meses', { skip: skipReason }, () => {
    const result = runScenario('ok');
    assert.equal(result.status, 0, result.stderr);
    const sent = emails(result);
    assert.equal(sent.length, 1);
    assert.equal(sent[0].To, 'a@example.com');
    assert.deepEqual(sent[0].Cc, []);
    assert.match(result.stdout, /LOTACAO_SIMULADA:2271/);
    assert.equal(sent[0].Subject, 'Atenção às horas extras - 15/12/2026');
    assert.match(sent[0].Body, /2:15/);
    assert.match(sent[0].Body, /2:30/);
    assert.match(sent[0].Body, /15\/12\/2025/);
    assert.match(sent[0].Body, /01\/12\/2026/);
    for (const date of ['12/12/2025', '16/12/2026', '12/12/2026', '13/12/2026', '02/12/2026']) {
        assert.ok(!sent[0].Body.includes(date), date);
    }
    assert.match(sent[0].Body, /justifique ao seu gestor/);
    assert.match(sent[0].Body, /Conforme apontado pela auditoria/);
    assert.ok(sent[0].Body.includes('Caso a realização dessas horas já tenha sido alinhada com o gestor, <strong>desconsidere este aviso</strong>.'));
    assert.doesNotMatch(sent[0].Body, /além de 2:00/i);
    assert.match(sent[0].Body, /&lt;script&gt;/);
    assert.ok(!sent[0].Body.includes('<script>'));
    for (const label of ['Enviado em:', 'Sistema:', 'Rotina:', 'Servidor:']) assert.ok(sent[0].Body.includes(label));
    assert.match(result.stdout, /colaboradores com excesso: 1; enviados: 1; falhas: 0/);
});

test('horas extras: lotacao opcional aparece no painel com padrao 2271', () => {
    const { parseScriptParametersFromContent } = require('../src/services/powerShellParameters');
    const info = parseScriptParametersFromContent(original);
    const lotacao = info.parameters.find(parameter => parameter.name === 'Lotacao');
    assert.ok(lotacao);
    assert.equal(lotacao.mandatory, false);
    assert.equal(lotacao.defaultValue, "'2271'");
    assert.match(lotacao.description, /1 a 4 digitos/);
    const emailCopia = info.parameters.find(parameter => parameter.name === 'EmailCopia');
    assert.ok(emailCopia);
    assert.equal(emailCopia.mandatory, false);
    assert.match(emailCopia.description, /copia \(CC\)/);
    assert.match(emailCopia.description, /ponto e virgula/);
});

test('horas extras: CC acompanha cada aviso e fica desativado no modo de teste', { skip: skipReason }, () => {
    const args = ['-DataReferencia', '2026-12-15', '-EmailCopia', 'gestor@example.com'];
    const result = runScenario('ok', args);
    assert.equal(result.status, 0, result.stderr);
    assert.equal(emails(result).length, 1);
    assert.deepEqual(emails(result)[0].Cc, ['gestor@example.com']);
    assert.ok(!result.stdout.replace(/^EMAIL_SIMULADO:.*$/gm, '').includes('gestor@example.com'));

    const redirected = runScenario('invalid-recipient', [...args, '-EmailTeste', 'teste@example.com']);
    assert.equal(redirected.status, 0, redirected.stderr);
    assert.equal(emails(redirected).length, 2);
    for (const sent of emails(redirected)) {
        assert.equal(sent.To, 'teste@example.com');
        assert.deepEqual(sent.Cc, []);
    }

    for (const separator of [';', ',']) {
        const multipleArgs = ['-DataReferencia', '2026-12-15', '-EmailCopia', 'gestor@example.com' + separator + ' chefia@example.com'];
        const multiple = runScenario('ok', multipleArgs);
        assert.equal(multiple.status, 0, multiple.stderr);
        assert.deepEqual(emails(multiple)[0].Cc, ['gestor@example.com', 'chefia@example.com']);
        const testMode = runScenario('ok', [...multipleArgs, '-EmailTeste', 'teste@example.com']);
        assert.equal(testMode.status, 0, testMode.stderr);
        assert.deepEqual(emails(testMode)[0].Cc, []);
    }

    const empty = runScenario('ok', ['-DataReferencia', '2026-12-15', '-EmailCopia', '']);
    assert.equal(empty.status, 0, empty.stderr);
    assert.deepEqual(emails(empty)[0].Cc, []);
});

test('horas extras: lotacao personalizada vai para consulta e corpo, sem alterar o assunto do email', { skip: skipReason }, () => {
    const result = runScenario('ok', ['-DataReferencia', '2026-12-15', '-Lotacao', '0123']);
    assert.equal(result.status, 0, result.stderr);
    assert.match(result.stdout, /LOTACAO_SIMULADA:0123/);
    assert.match(result.stdout, /lotacao: 0123/);
    const sent = emails(result);
    assert.equal(sent.length, 1);
    assert.equal(sent[0].Subject, 'Atenção às horas extras - 15/12/2026');
    assert.match(sent[0].Body, /LOTAÇÃO 0123/);
    assert.ok(!sent[0].Subject.includes('USI'));
});

test('horas extras: EmailTeste substitui todos os destinatarios e WhatIf nao importa SMTP', { skip: skipReason }, () => {
    const redirected = runScenario('invalid-recipient', ['-DataReferencia', '2026-12-15', '-EmailTeste', 'teste@example.com']);
    assert.equal(redirected.status, 0, redirected.stderr);
    assert.equal(emails(redirected).length, 2);
    for (const sent of emails(redirected)) {
        assert.equal(sent.To, 'teste@example.com');
        assert.match(sent.Subject, /^\[TESTE\]/);
        assert.match(sent.Body, /redirecionada ao email alternativo/);
    }
    const simulated = runScenario('ok', ['-DataReferencia', '2026-12-15', '-WhatIf']);
    assert.equal(simulated.status, 0, simulated.stderr);
    assert.equal(emails(simulated).length, 0);
    assert.ok(!simulated.stdout.includes('MODULO_SIMULADO'));
    assert.ok(!simulated.stdout.includes('a@example.com'));
});

test('horas extras: sem excesso nao envia; data padrao e ontem', { skip: skipReason }, () => {
    const result = runScenario('empty', []);
    assert.equal(result.status, 0, result.stderr);
    assert.match(result.stdout, /SQL_SIMULADO:\d{4}-\d{2}-\d{2}/);
    assert.equal(emails(result).length, 0);
    assert.ok(!result.stdout.includes('MODULO_SIMULADO'));
    const local = new Date();
    local.setDate(local.getDate() - 1);
    const yesterday = [local.getFullYear(), String(local.getMonth() + 1).padStart(2, '0'), String(local.getDate()).padStart(2, '0')].join('-');
    assert.ok(result.stdout.includes('SQL_SIMULADO:' + yesterday));
});

test('horas extras: falhas de dados, SQL e parametros interrompem sem envio e sem expor erros', { skip: skipReason }, () => {
    for (const scenario of ['invalid-duration', 'invalid-recipient', 'sql-error', 'conflict']) {
        const result = runScenario(scenario);
        assert.equal(result.status, 1, scenario + ': ' + result.stderr);
        assert.match(result.stderr, /Falha na etapa:/, scenario + ": " + JSON.stringify({ stdout: result.stdout, stderr: result.stderr, error: result.error }));
        assert.match(result.stdout, /SQL_SIMULADO:/);
        assert.equal(emails(result).length, 0);
        assert.ok(!result.stdout.includes('MODULO_SIMULADO'));
        assert.ok(!result.stderr.includes('segredo-ficticio'));
    }
    for (const args of [
        ['-EmailCopia', 'invalido'],
        ['-EmailCopia', 'a@example.com;invalido'],
        ['-EmailCopia', 'a@example.com;'],
        ['-EmailCopia', 'a@example.com,,b@example.com'],
        ['-EmailCopia', 'a@example.com\nBcc:outro@example.com'],
        ['-EmailCopia', '   '],
        ['-Lotacao', ''],
        ['-Lotacao', '12345'],
        ['-Lotacao', 'USI'],
        ['-Lotacao', '12;3'],
        ['-Lotacao', '2271\n'],
        ['-DataReferencia', '2026-02-30'],
        ['-DataReferencia', '2026-12-15', '-EmailTeste', 'a@example.com;b@example.com'],
        ['-DataReferencia', '2026-12-15', '-EmailTeste', '']
    ]) {
        const result = runScenario('ok', args);
        assert.equal(result.status, 1, result.stderr);
        assert.match(result.stderr, /Falha na etapa: validacao dos parametros/);
        assert.ok(!result.stdout.includes('SQL_SIMULADO'));
    }
});

test('horas extras: falha SMTP permite demais avisos e retorna erro ao final', { skip: skipReason }, () => {
    const result = runScenario('smtp-error');
    assert.equal(result.status, 1);
    assert.equal(emails(result).length, 1);
    assert.equal(emails(result)[0].To, 'z@example.com');
    assert.match(result.stdout, /enviados: 1; falhas: 1/);
    assert.match(result.stdout, /Falha no envio do aviso 1: tipo: \w+; categoria: \w+; linha: \d+/);
    assert.ok(!result.stderr.includes('segredo-ficticio'));
    assert.ok(!result.stdout.includes('segredo-ficticio'));
});

test('horas extras: erro de montagem informa etapa e diagnostico sem expor dados', { skip: skipReason }, () => {
    const result = runScenario('render-error');
    assert.equal(result.status, 1);
    assert.equal(emails(result).length, 0);
    assert.match(result.stderr, /Falha na etapa: montagem do email individual; tipo: \w+; categoria: \w+; linha: \d+/);
    assert.match(result.stdout, /Resumo parcial: avisos iniciados: 1; enviados: 0; falhas de envio: 0/);
    for (const output of [result.stdout, result.stderr]) {
        assert.ok(!output.includes('segredo-ficticio'));
        assert.ok(!output.includes('a@example.com'));
    }
});


test('horas extras: 14/12/2026 com 02:16 gera aviso sem exibir o excedente', { skip: skipReason }, () => {
    const result = runScenario('reference-dec14', ['-DataReferencia', '2026-12-14']);
    assert.equal(result.status, 0, result.stderr);
    const sent = emails(result);
    assert.equal(sent.length, 1);
    assert.match(sent[0].Body, /2:16/);
    assert.doesNotMatch(sent[0].Body, /0:16/);
    assert.match(sent[0].Body, /14\/12\/2026/);
    assert.match(result.stdout, /na referencia: 1; colaboradores com HE no dia: 1/);
    assert.match(result.stdout, /acima de 2:00: 1; maior total: 2:16/);
});

test('horas extras: resultado zero explica os registros abaixo e exatamente no limite', { skip: skipReason }, () => {
    const result = runScenario('under-limit', ['-DataReferencia', '2026-12-14']);
    assert.equal(result.status, 0, result.stderr);
    assert.equal(emails(result).length, 0);
    assert.match(result.stdout, /na referencia: 2; colaboradores com HE no dia: 2/);
    assert.match(result.stdout, /abaixo de 2:00: 1; exatamente 2:00: 1; acima de 2:00: 0; maior total: 2:00/);
    assert.match(result.stdout, /nenhum total diario ultrapassou 2:00/);
});
