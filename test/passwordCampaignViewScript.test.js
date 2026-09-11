const test = require('node:test');
const assert = require('node:assert/strict');
const fs = require('fs');
const path = require('path');
const {
    parseScriptParametersFromContent,
    buildPowerShellArgs,
    formatProvidedParams,
    isSensitiveParameterName
} = require('../src/services/powerShellParameters');

const scriptPath = path.join(
    __dirname,
    '..',
    'scripts-ps',
    'Enviar-Campanha-TrocaSenha-View.ps1'
);
const script = fs.readFileSync(scriptPath, 'utf8');

test('campanha View possui ajuda completa e parametros seguros', () => {
    assert.match(script, /^#requires -Version 5\.1/m);
    for (const section of [
        '.SYNOPSIS',
        '.DESCRIPTION',
        '.PARAMETER TestRecipient',
        '.PARAMETER Bcc',
        '.PARAMETER ReportRecipient',
        '.PARAMETER LastChangeAgeDays',
        '.PARAMETER ChangeDeadline',
        '.PARAMETER WhatIf',
        '.EXAMPLE',
        '.INPUTS',
        '.OUTPUTS',
        '.NOTES'
    ]) {
        assert.ok(script.includes(section), `secao ausente: ${section}`);
    }

    const parsed = parseScriptParametersFromContent(script);
    const whatIfParameter = parsed.parameters.find((parameter) => parameter.name === 'WhatIf');
    const lastChangeAgeParameter = parsed.parameters.find((parameter) => parameter.name === 'LastChangeAgeDays');
    const deadlineParameter = parsed.parameters.find((parameter) => parameter.name === 'ChangeDeadline');
    assert.ok(whatIfParameter, 'WhatIf deve ser declarado no bloco param');
    assert.equal(whatIfParameter.type, 'switch');
    assert.equal(lastChangeAgeParameter.type, 'int');
    assert.equal(lastChangeAgeParameter.defaultValue, '90');
    assert.equal(deadlineParameter.type, 'string');
    assert.equal(isSensitiveParameterName(lastChangeAgeParameter.name), false);
    assert.equal(isSensitiveParameterName(deadlineParameter.name), false);
    assert.equal(parsed.parameters.some((parameter) => /password|senha/i.test(parameter.name)), false);
    assert.deepEqual(buildPowerShellArgs(parsed.parameters, { WhatIf: true }, ''), ['-WhatIf']);
    assert.equal(
        formatProvidedParams(parsed.parameters, {
            LastChangeAgeDays: '120',
            ChangeDeadline: '30/09/2026'
        }, ''),
        '-LastChangeAgeDays 120 -ChangeDeadline 30/09/2026'
    );
    assert.doesNotMatch(script, /SupportsShouldProcess|WhatIfPreference|ShouldProcess/);
    assert.doesNotMatch(script, /\$Credential|\$SearchBase|\$LdapFilter|\$SmtpHost|\$SmtpPassword/);
});

test('relatorio completo e opcional e respeita WhatIf', () => {
    assert.match(script, /\[string\[\]\]\$ReportRecipient/);
    assert.match(script, /ContainsKey\('ReportRecipient'\)/);
    assert.match(script, /\$reportRequested = \$validatedReportRecipients\.Count -gt 0/);
    assert.match(script, /if \(\$reportRequested\)[\s\S]*New-CampaignReportHtml[\s\S]*Send-PSPanelEmail/);

    const whatIfBranch = script.indexOf('if ($WhatIf.IsPresent)');
    const reportBlock = script.indexOf('if ($reportRequested)');
    assert.ok(whatIfBranch >= 0);
    assert.ok(reportBlock > whatIfBranch);

    for (const field of [
        'PasswordLastSet',
        'Email cadastrado',
        'Destinat&aacute;rio efetivo',
        'Resultado',
        'Contas .view avaliadas',
        'Contas eleg&iacute;veis'
    ]) {
        assert.ok(script.includes(field), `campo ausente no relatorio: ${field}`);
    }
    assert.doesNotMatch(script, /Export-Csv|\.csv\b/i);
});

test('campanha seleciona usuarios habilitados .view pelo PasswordLastSet', () => {
    assert.match(script, /Get-ADDomain\s+-ErrorAction Stop/);
    assert.match(script, /Get-ADUser[\s\S]*-Server \$pdcEmulator[\s\S]*-Filter \{ Enabled -eq \$true -and SamAccountName -like '\*\.view' \}/);
    assert.match(script, /'PasswordLastSet'/);
    assert.match(script, /\[int\]\$LastChangeAgeDays\s*=\s*90/);
    assert.match(script, /\.AddDays\(-\$LastChangeAgeDays\)/);
    assert.match(script, /\.EndsWith\(\$script:AccountSuffix, \[System\.StringComparison\]::OrdinalIgnoreCase\)/);
    assert.match(script, /\$passwordLastSet -gt \$lastChangeCutoff/);
    assert.match(script, /ConvertTo-ValidatedMailAddresses[\s\S]*-FieldName 'mail' -RequireExactlyOne/);
    assert.match(script, /Dictionary\[string, int\].*OrdinalIgnoreCase/s);
});

test('campanha pre-valida o lote antes de carregar email', () => {
    const preValidation = script.indexOf("$stage = 'pre-validacao do publico da campanha'");
    const invalidMailCheck = script.indexOf('if ($invalidMailCount -gt 0)');
    const duplicateMailCheck = script.indexOf('if ($duplicateMailCount -gt 0)');
    const whatIfBranch = script.indexOf('if ($WhatIf.IsPresent)');
    const moduleImport = script.indexOf('Import-Module $emailModulePath');
    const sendEmail = script.indexOf('Send-PSPanelEmail @sendParameters');

    assert.ok(preValidation >= 0);
    assert.ok(invalidMailCheck > preValidation);
    assert.ok(duplicateMailCheck > invalidMailCheck);
    assert.ok(whatIfBranch > duplicateMailCheck);
    assert.ok(moduleImport > whatIfBranch);
    assert.ok(sendEmail > moduleImport);
});

test('campanha protege destinatarios nos modos teste e simulacao', () => {
    assert.match(script, /\[switch\]\$WhatIf/);
    assert.match(script, /if \(\$WhatIf\.IsPresent\)[\s\S]*\$skippedCount = \$eligibleAccounts\.Count/);
    assert.match(script, /\$mailTo = if \(\$isTestMode\) \{ \$validatedTestRecipients\[0\] \} else \{ \$account\.Mail \}/);
    assert.match(script, /\$sendParameters\.Bcc = \$validatedBcc/);
    assert.match(script, /\[TESTE\]/);
    assert.match(script, /nenhuma entrega foi feita ao destinat&aacute;rio original/);
    assert.doesNotMatch(script, /Write-(?:Output|Host|Verbose|Information)[^\r\n]*(?:\.Mail|SamAccountName|DisplayName|GivenName|DistinguishedName)/i);
});

test('campanha contem todas as orientacoes e usa o modulo compartilhado', () => {
    assert.match(script, /https:\/\/trocasenha\.desenbahia\.ba\.gov\.br/);
    assert.match(script, /https:\/\/centraldeservicos\.desenbahia\.ba\.gov\.br/);
    assert.match(script, /mais de 14 caracteres/);
    assert.match(script, /faltarem 7 dias/);
    assert.match(script, /troca da sua senha\$deadlineSuffix/);
    assert.match(script, /data de expira&ccedil;&atilde;o \(definida pela pol&iacute;tica\)/);
    assert.match(script, /TryParseExact\([\s\S]*'dd\/MM\/yyyy'/);
    assert.doesNotMatch(script, /pelo menos uma vez por ano/);
    assert.match(script, /VPN/);
    assert.match(script, /Import-Module \$emailModulePath/);
    assert.match(script, /Send-PSPanelEmail @sendParameters/);
    assert.doesNotMatch(script, /Send-MailMessage|System\.Net\.Mail\.SmtpClient/);
    assert.doesNotMatch(script, /Set-AD|New-AD|Remove-AD|Disable-AD|Enable-AD/);
});
