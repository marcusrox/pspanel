const test = require('node:test');
const assert = require('node:assert/strict');
const fs = require('fs');
const os = require('os');
const path = require('path');
const { spawnSync } = require('node:child_process');

const executable = process.platform === 'win32' ? 'pwsh.exe' : 'pwsh';
const available = spawnSync(executable, ['-NoProfile', '-Command', '$PSVersionTable.PSVersion.Major'], { encoding: 'utf8' }).status === 0;
const original = fs.readFileSync(path.join(__dirname, '../scripts-ps/Aviso-Expiracao-Senha-AD.ps1'), 'utf8');

// Executa uma copia isolada com AD, importacao e envio simulados, sem ler SMTP real.
function runScenario(scenario, args = []) {
    const directory = fs.mkdtempSync(path.join(os.tmpdir(), 'pspanel-expiry-test-'));
    const scriptPath = path.join(directory, 'Aviso-Expiracao-Senha-AD.ps1');
    const mocks = `
$script:Scenario = '${scenario}'
function Import-Module {
    [CmdletBinding()] param([Parameter(Position=0)]$Name)
    if ($script:Scenario -eq 'module' -and $Name -ne 'ActiveDirectory') { throw 'Biblioteca de email ausente: MimeKit.dll' }
}
function Get-ADUser {
    if ($script:Scenario -eq 'ad') { throw 'Servidor AD indisponivel' }
    foreach ($day in @(1, 3, 5, 8)) {
        [pscustomobject]@{
            DisplayName = 'Usuario de teste'; SamAccountName = "usuario$day"
            Enabled = $true; PasswordNeverExpires = $false; mail = "usuario$day@example.com"
            'msDS-UserPasswordExpiryTimeComputed' = @((Get-Date).Date.AddDays($day).AddHours(12).ToFileTimeUtc())
        }
    }
}
function Send-PSPanelEmail {
    [CmdletBinding()] param($FromName, $To, $Cc, $Subject, $Body, [switch]$BodyAsHtml)
    if ($script:Scenario -eq 'report' -and $BodyAsHtml) { throw '535 Authentication failed password=segredo-ficticio' }
    if ($script:Scenario -eq 'notice' -and -not $BodyAsHtml) { throw 'Conexao SMTP: tempo limite excedido' }
    if ($BodyAsHtml) { Write-Host "RELATORIO_SIMULADO: $To $Subject" }
    else { Write-Host "AVISO_SIMULADO: $To" }
}
`;
    try {
        fs.writeFileSync(scriptPath, original.replace('Set-StrictMode -Version Latest', mocks + '\nSet-StrictMode -Version Latest'));
        return spawnSync(executable, ['-NoProfile', '-File', scriptPath, ...args], { encoding: 'utf8', timeout: 20000 });
    } finally {
        fs.rmSync(directory, { recursive: true, force: true });
    }
}

test('erros da rotina de expiracao aparecem em stderr sem acessar servicos reais', { skip: !available }, () => {
    for (const [scenario, stage, cause] of [
        ['module', 'Carregamento do modulo PSPanel.Email', 'MimeKit.dll'],
        ['ad', 'Consulta de usuarios', 'Servidor AD indisponivel'],
        ['report', 'Envio do relatorio final', '535 Authentication failed'],
        ['notice', 'Envio de aviso individual', 'tempo limite excedido']
    ]) {
        const result = runScenario(scenario);
        assert.equal(result.status, 1, result.stderr);
        assert.ok(result.stderr.includes(stage), result.stderr);
        assert.ok(result.stderr.includes(cause), result.stderr);
        assert.ok(!result.stderr.includes('segredo-ficticio'));
        if (scenario === 'notice') assert.ok(result.stdout.includes('RELATORIO_SIMULADO:'));
    }
});

test('WhatIf envia somente relatorio e dias repetidos nao duplicam avisos', { skip: !available }, () => {
    const simulation = runScenario('ok', ['-WhatIf']);
    assert.equal(simulation.status, 0, simulation.stderr);
    assert.equal(simulation.stderr, '');
    assert.ok(simulation.stdout.includes('RELATORIO_SIMULADO: msouza@desenbahia.ba.gov.br [SIMULACAO]'));
    assert.ok(!simulation.stdout.includes('AVISO_SIMULADO:'));
    const normal = runScenario('ok', ['-DiasAntecedencia', '5,3,1,5']);
    assert.equal(normal.status, 0, normal.stderr);
    assert.equal((normal.stdout.match(/AVISO_SIMULADO:/g) || []).length, 3);
});
