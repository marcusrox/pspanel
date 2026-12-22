#Requires -Version 7.0
<#
.SYNOPSIS
    Prepara, publica e implanta uma release do PS Panel em um unico comando.

.DESCRIPTION
    Na estacao DEV, valida main e WinRM, calcula a proxima versao e pede
    autorizacao para atualizar release.js, validar, commitar e publicar. A
    implantacao usa o fluxo remoto existente, com simulacao e confirmacao
    separada. Com -Version, ignora a publicacao e usa uma tag ja publicada.

.PARAMETER ComputerName
    FQDN da VM Windows interna, acessivel via WinRM com Kerberos.

.PARAMETER Version
    Tag ja publicada no origin para retomar ou simular apenas o deploy.

.PARAMETER ScriptsOnly
    Atualiza somente scripts .ps1 da raiz de scripts-ps, sem publicar release.

.PARAMETER Commit
    SHA completo do HEAD publicado em origin/main para usar com -ScriptsOnly.

.PARAMETER HealthCheckUrl
    URL corporativa opcional para verificacao a partir da estacao DEV.

.EXAMPLE
    .\deploy\windows\Publish-PSPanelRelease.ps1 -ComputerName 'pspanel.exemplo.local'

.EXAMPLE
    .\deploy\windows\Publish-PSPanelRelease.ps1 -ComputerName 'pspanel.exemplo.local' -Version 'v2026.12.22-091' -WhatIf

.NOTES
    Sem -Version, WhatIf verifica o plano sem atualizar arquivos, executar
    o validador (npm ci), publicar uma tag ou simular o atualizador remoto.
    Encerre os processos DEV que usam node_modules antes de publicar.
#>
[CmdletBinding(SupportsShouldProcess = $true, ConfirmImpact = 'High')]
param(
    [Parameter(Mandatory)]
    [ValidatePattern('^(?=.{1,253}$)(?=.*[A-Za-z])(?:[A-Za-z0-9](?:[A-Za-z0-9-]{0,61}[A-Za-z0-9])?\.)+[A-Za-z0-9](?:[A-Za-z0-9-]{0,61}[A-Za-z0-9])?$')]
    [string] $ComputerName,

    [ValidatePattern('^v\d{4}\.\d{2}\.\d{2}-\d{3}$')]
    [string] $Version,

    [switch] $ScriptsOnly,

    [ValidatePattern('^[0-9a-f]{40}$')]
    [string] $Commit,

    [ValidateScript({
        $_.IsAbsoluteUri -and $_.Scheme -in @('http', 'https') -and
            -not ($_.UserInfo -or $_.Query -or $_.Fragment)
    })]
    [uri] $HealthCheckUrl
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$PSNativeCommandUseErrorActionPreference = $false

if ($ScriptsOnly) {
    if (-not $Commit -or $Version -or $HealthCheckUrl) {
        throw 'Use -ScriptsOnly com -Commit, sem -Version nem -HealthCheckUrl.'
    }

    $scriptUpdater = Join-Path $PSScriptRoot 'Update-PSPanelScripts.ps1'
    $session = New-PSSession -ComputerName $ComputerName -Authentication Kerberos
    try {
        $preview = Invoke-Command -Session $session -FilePath $scriptUpdater -ArgumentList @($Commit, $true)
        if ($preview.Status -ne 'SimulacaoAprovada' -or $preview.TargetCommit -ne $Commit) {
            throw 'A simulacao de deploy de scripts nao foi aprovada.'
        }
        Write-Host "Commit ativo: $($preview.PreviousCommit); destino: $Commit"
        $preview.Scripts | ForEach-Object { Write-Host "  $_" }
        if ($PSCmdlet.ShouldProcess("$ComputerName / $Commit", 'implantar apenas os scripts PowerShell')) {
            Invoke-Command -Session $session -FilePath $scriptUpdater -ArgumentList @($Commit, $false, $preview.PreviousCommit)
        } elseif ($WhatIfPreference) {
            $preview
        }
    } finally {
        Remove-PSSession -Session $session -Confirm:$false -WhatIf:$false
    }
    return
}
if ($Commit) {
    throw '-Commit exige -ScriptsOnly.'
}

$deploy = Join-Path $PSScriptRoot 'Invoke-PSPanelRemoteDeploy.ps1'
$deployParams = @{ ComputerName = $ComputerName }
if ($HealthCheckUrl) {
    $deployParams.HealthCheckUrl = $HealthCheckUrl
}

if ($Version) {
    & $deploy @deployParams -Version $Version -WhatIf:$WhatIfPreference -Confirm:(-not $WhatIfPreference)
    return
}

$root = (Resolve-Path -LiteralPath (Join-Path $PSScriptRoot '..\..')).Path
$git = (Get-Command git.exe -CommandType Application | Select-Object -First 1).Source

function Invoke-ReleaseGit {
    param([string[]] $Arguments, [switch] $ShowOutput)

    $output = @(& $git -C $root @Arguments 2>&1)
    $code = $LASTEXITCODE
    if ($code -ne 0 -or $ShowOutput) {
        foreach ($line in $output) { Write-Host ([string]$line) }
    }
    if ($code -ne 0) {
        throw "Git '$($Arguments[0])' falhou com codigo $code."
    }
    if (-not $ShowOutput) {
        $output | ForEach-Object { [string]$_ }
    }
}

function Assert-CleanMain {
    if ((Invoke-ReleaseGit @('branch', '--show-current')) -ne 'main' -or
        (Invoke-ReleaseGit @('status', '--porcelain'))) {
        throw 'A publicacao exige a branch main e uma arvore de trabalho limpa.'
    }
}

Assert-CleanMain
$originalCommit = Invoke-ReleaseGit @('rev-parse', 'HEAD')
$remoteMain = Invoke-ReleaseGit @('ls-remote', '--heads', 'origin', 'refs/heads/main')
if ($remoteMain -ne "$originalCommit`trefs/heads/main") {
    throw 'A main local deve estar sincronizada com origin/main antes da publicacao.'
}

[void](Test-WSMan -ComputerName $ComputerName -Authentication Kerberos)

$releasePath = Join-Path $root 'src\config\release.js'
$releaseText = Get-Content -LiteralPath $releasePath -Raw -Encoding utf8
$versionMatches = [regex]::Matches($releaseText, 'version\s*:\s*[''"](?<version>v\d{4}\.\d{2}\.\d{2}-\d{3})[''"]')
if ($versionMatches.Count -ne 1) {
    throw 'src/config/release.js deve conter exatamente um campo version valido.'
}
$currentVersion = $versionMatches[0].Groups['version']
$tags = @(Invoke-ReleaseGit @('tag', '--list', 'v*'))
$tags += @(Invoke-ReleaseGit @('ls-remote', '--tags', '--refs', 'origin', 'refs/tags/v*') |
    ForEach-Object { ($_ -split 'refs/tags/', 2)[1] })
$today = (Get-Date).ToString('yyyy.MM.dd', [cultureinfo]::InvariantCulture)
$sequence = 0
foreach ($candidate in @($currentVersion.Value) + $tags) {
    if ($candidate -cmatch '^v(?<date>\d{4}\.\d{2}\.\d{2})-(?<sequence>\d{3})$') {
        if ($Matches.date -cgt $today) {
            throw "A versao $candidate tem data posterior a data da estacao ($today)."
        }
        $sequence = [Math]::Max($sequence, [int]$Matches.sequence)
    }
}
if ($sequence -ge 999) {
    throw 'A sequencia de releases atingiu o limite de tres digitos.'
}
$Version = 'v{0}-{1:D3}' -f $today, ($sequence + 1)

if (-not $PSCmdlet.ShouldProcess("origin/main / $Version", 'atualizar release.js, validar, fazer commit, push e publicar a tag')) {
    if ($WhatIfPreference) {
        Write-Host "Plano local para $ComputerName. Nenhuma release publicada; a simulacao remota exige uma tag existente."
    }
    return
}

Assert-CleanMain
if ((Invoke-ReleaseGit @('rev-parse', 'HEAD')) -ne $originalCommit) {
    throw 'O HEAD mudou desde a verificacao inicial. Execute o comando novamente.'
}
$updatedText = $releaseText.Remove($currentVersion.Index, $currentVersion.Length).Insert($currentVersion.Index, $Version)
Set-Content -LiteralPath $releasePath -Value $updatedText -Encoding utf8 -NoNewline

$validator = Join-Path $PSScriptRoot 'Test-PSPanelRelease.ps1'
& (Join-Path $PSHOME 'pwsh.exe') -NoProfile -File $validator -ProjectRoot $root
if ($LASTEXITCODE -ne 0) {
    throw 'A validacao falhou. A mudanca em release.js ficou local e nenhuma tag foi publicada.'
}
if ((Invoke-ReleaseGit @('branch', '--show-current')) -ne 'main' -or
    (Invoke-ReleaseGit @('rev-parse', 'HEAD')) -ne $originalCommit -or
    (@(Invoke-ReleaseGit @('status', '--porcelain')) -join "`n") -cne ' M src/config/release.js' -or
    (Get-Content -LiteralPath $releasePath -Raw -Encoding utf8) -cne $updatedText) {
    throw 'A arvore local mudou durante a validacao. Nenhuma alteracao foi publicada.'
}

$message = "Prepara release $Version"
Invoke-ReleaseGit -Arguments @('commit', '-m', $message, '--', 'src/config/release.js') -ShowOutput
Assert-CleanMain
$releaseCommit = Invoke-ReleaseGit @('rev-parse', 'HEAD')
if ((Invoke-ReleaseGit @('rev-parse', 'HEAD^')) -ne $originalCommit -or
    (@(Invoke-ReleaseGit @('diff-tree', '--no-commit-id', '--name-only', '-r', 'HEAD')) -join "`n") -cne 'src/config/release.js' -or
    (Invoke-ReleaseGit @('show', 'HEAD:src/config/release.js') | Out-String).TrimEnd() -cne $updatedText.TrimEnd()) {
    throw 'O commit nao corresponde a alteracao de versao validada. Nenhuma alteracao foi publicada.'
}
Invoke-ReleaseGit -Arguments @('push', 'origin', "${releaseCommit}:refs/heads/main") -ShowOutput

$tagScript = Join-Path $PSScriptRoot 'New-PSPanelReleaseTag.ps1'
$publication = & $tagScript -ProjectRoot $root -Confirm:$false
if (-not $publication.Published -or $publication.Tag -cne $Version -or $publication.Commit -ne $releaseCommit) {
    throw 'A publicacao nao retornou a tag e o commit esperados. O deploy nao foi iniciado.'
}

Write-Host "Tag $Version publicada. Para retomar sem publicar outra release, use -Version $Version."
& $deploy @deployParams -Version $Version -ExpectedCommit $releaseCommit -Confirm
