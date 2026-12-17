const test = require('node:test');
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const net = require('node:net');
const { spawnSync } = require('node:child_process');
const { parseScriptParametersFromContent } = require('../src/services/powerShellParameters');

const scriptPath = path.join(__dirname, '../scripts-ps/Monitorar-Email-PSPanel.ps1');
const source = fs.readFileSync(scriptPath, 'utf8');
const executable = process.platform === 'win32' ? 'pwsh.exe' : 'pwsh';
const probe = spawnSync(executable, ['-NoProfile', '-NonInteractive', '-Command', '$PSVersionTable.PSVersion.Major'], {
    encoding: 'utf8', timeout: 10000
});
const skipReason = probe.status === 0 ? false : 'PowerShell indisponivel para validacao local.';

function runMonitorHelpers(code) {
    const quotedPath = "'" + scriptPath.replace(/'/g, "''") + "'";
    const loadFunctions = `
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version 2.0
$ast = [System.Management.Automation.Language.Parser]::ParseFile(${quotedPath}, [ref]$null, [ref]$null)
foreach ($node in $ast.EndBlock.Statements) {
    if ($node -is [System.Management.Automation.Language.FunctionDefinitionAst]) {
        . ([scriptblock]::Create($node.Extent.Text))
    }
}
`;
    return spawnSync(executable, ['-NoProfile', '-NonInteractive', '-Command', loadFunctions + code], {
        encoding: 'utf8', timeout: 10000
    });
}

test('monitor de email apresenta timeout opcional e ajuda no painel', () => {
    const info = parseScriptParametersFromContent(source);
    assert.equal(info.parameters.length, 1);
    assert.equal(info.parameters[0].name, 'TimeoutSegundos');
    assert.equal(info.parameters[0].mandatory, false);
    assert.equal(info.parameters[0].defaultValue, "'15'");
    assert.match(info.parameters[0].description, /1 a 120 segundos/);
});

test('monitor de email rejeita parametros somente em stdout, sem ler configuracao ou usar SMTP', { skip: skipReason }, () => {
    for (const value of ['invalido', '0', '121', '', 'segredo-ficticio@example.com']) {
        const result = spawnSync(executable, ['-NoProfile', '-NonInteractive', '-File', scriptPath, '-TimeoutSegundos', value], {
            encoding: 'utf8', timeout: 10000
        });
        assert.equal(result.status, 1);
        assert.equal(result.stderr, '');
        assert.match(result.stdout, /\[ERRO\] Parametros:/);
        assert.match(result.stdout, /\[RESUMO\] FALHA NO MONITORAMENTO:/);
        assert.match(result.stdout, /codigo de saida: 1/);
        assert.ok(!result.stdout.includes('[OK] Bibliotecas'));
        assert.ok(!result.stdout.includes('segredo-ficticio'));
        assert.ok(!result.stdout.includes('\x1b['));
    }
});

test('monitor mostra servidor, IP e porta antes de timeout TCP sem expor credenciais', { skip: skipReason }, () => {
    const marker = "$monitorStage = 'Parametros'";
    assert.equal(source.split(marker).length, 2);
    const overrides = `
$TimeoutSegundos = '1'
function Import-EmailMonitorModule { return [pscustomobject]@{} }
function Get-EmailMonitorConfiguration {
    param($Module)
    return [pscustomobject]@{
        Host = 'smtp.example.invalid'; Port = 587; Security = 'starttls'
        Username = 'conta-segredo-ficticio'; Password = 'senha-segredo-ficticio'
    }
}
function Test-EmailMonitorDns {
    param($Server, $TimeoutMilliseconds)
    return [System.Net.IPAddress]::Parse('192.0.2.10')
}
function Test-EmailMonitorTcp {
    param($Server, $Port, $TimeoutMilliseconds)
    throw [System.TimeoutException]::new('mensagem-segredo-ficticio')
}
`;
    const result = runMonitorHelpers(overrides + source.slice(source.indexOf(marker)));
    assert.equal(result.status, 1, result.stderr);
    assert.equal(result.stderr, '');
    assert.match(result.stdout, /Servidor: smtp\.example\.invalid; porta: 587; seguranca: starttls/);
    assert.match(result.stdout, /IP resolvido: 192\.0\.2\.10; familia: InterNetwork/);
    assert.match(result.stdout, /Conectando ao servidor smtp\.example\.invalid, porta 587/);
    assert.match(result.stdout, /\[ERRO\] TCP: Tempo limite excedido/);
    assert.ok(!result.stdout.includes('segredo-ficticio'));
    assert.ok(!result.stdout.includes('\x1b['));
});

test('monitor apresenta TLS, capacidades e mecanismos anunciados sem credenciais', { skip: skipReason }, () => {
    const result = runMonitorHelpers(`
$client = [pscustomobject]@{
    SslProtocol = 'Tls13'; SslCipherSuite = 'TLS_AES_256_GCM_SHA384'
    SslCipherAlgorithm = 'Aes256'; SslCipherStrength = 256
    Capabilities = 'Authentication, Size'; AuthenticationMechanisms = @('PLAIN', 'LOGIN')
    Username = 'conta-segredo-ficticio'; Password = 'senha-segredo-ficticio'
}
Write-EmailMonitorTlsDetails $client
Write-EmailMonitorAuthenticationDetails $client
Write-EmailMonitorStatus 'INFO' 'Teste' ("texto" + [char]27 + "[31m" + [char]10 + 'controlado')
if ((Get-EmailMonitorOptionalProperty $client 'PropriedadeAusente') -ne 'nao informado pela plataforma') { throw 'Fallback ausente' }
`);
    assert.equal(result.status, 0, result.stderr);
    assert.equal(result.stderr, '');
    assert.match(result.stdout, /Protocolo: Tls13; cifra: TLS_AES_256_GCM_SHA384/);
    assert.match(result.stdout, /forca: 256 bits/);
    assert.match(result.stdout, /Capacidades SMTP: Authentication, Size/);
    assert.match(result.stdout, /Mecanismos anunciados apos TLS: LOGIN, PLAIN/);
    assert.match(result.stdout, /Negociacao automatica pelo MailKit/);
    assert.ok(!result.stdout.includes('segredo-ficticio'));
    assert.ok(!result.stdout.includes('\x1b['));
});

test('sondagem TCP informa endpoints reais em servidor local isolado', { skip: skipReason, timeout: 15000 }, async t => {
    const server = net.createServer(socket => socket.destroy());
    await new Promise((resolve, reject) => {
        server.once('error', reject);
        server.listen(0, '127.0.0.1', resolve);
    });
    t.after(() => new Promise(resolve => server.close(resolve)));
    const port = server.address().port;
    assert.notEqual(port, 3000);
    const result = runMonitorHelpers(`
$result = Test-EmailMonitorTcp -Server '127.0.0.1' -Port ${port} -TimeoutMilliseconds 1000
$result | ConvertTo-Json -Compress
`);
    assert.equal(result.status, 0, result.stderr);
    assert.equal(result.stderr, '');
    const detail = JSON.parse(result.stdout.trim());
    const normalizeEndpoint = value => value.replace(/^\[::ffff:(127\.0\.0\.1)\]:/, '$1:');
    assert.equal(normalizeEndpoint(detail.RemoteEndpoint), `127.0.0.1:${port}`);
    assert.match(normalizeEndpoint(detail.LocalEndpoint), /^127\.0\.0\.1:\d+$/);
    assert.ok(detail.DurationMilliseconds >= 0);
});
