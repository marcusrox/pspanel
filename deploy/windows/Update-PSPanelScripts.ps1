param(
    [Parameter(Mandatory)][ValidatePattern('^[0-9a-f]{40}$')][string] $Commit,
    [Parameter(Mandatory)][bool] $Preview,
    [ValidatePattern('^[0-9a-f]{40}$')][string] $ExpectedPreviousCommit
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$PSNativeCommandUseErrorActionPreference = $false

$root = 'C:\Apps\PSPanel'
$git = (Get-Command git.exe -CommandType Application | Select-Object -First 1).Source

function Invoke-ScriptsGit {
    param([string[]] $Arguments)

    $ErrorActionPreference = 'Continue'
    $output = @(& $git -C $root @Arguments 2>&1)
    if ($LASTEXITCODE -ne 0) {
        throw "Git '$($Arguments[0])' falhou: $($output -join ' ')"
    }
    $output | ForEach-Object { [string]$_ }
}

function Assert-CleanCheckout {
    if (Invoke-ScriptsGit @('status', '--porcelain', '--untracked-files=no')) {
        throw 'A VM tem alteracoes locais rastreadas. O deploy nao descarta essas alteracoes.'
    }
}

function Assert-PublishedCommit {
    $main = Invoke-ScriptsGit @('ls-remote', '--heads', 'origin', 'refs/heads/main')
    if ($main -ne "$Commit`trefs/heads/main") {
        throw 'O commit informado deve ser o HEAD publicado em origin/main.'
    }
}

function Get-ScriptChanges([string] $PreviousCommit) {
    foreach ($line in (Invoke-ScriptsGit @('diff', '--name-status', '--no-renames', $PreviousCommit, $Commit, '--'))) {
        if ($line -cnotmatch '^[AM]\tscripts-ps/[A-Za-z0-9_-][A-Za-z0-9_.-]*\.ps1$' -or $line.Contains('..')) {
            throw "Alteracao fora do escopo de -ScriptsOnly: $line. Use o deploy completo."
        }
        $relativePath = ($line -split "`t", 2)[1]
        $entry = Invoke-ScriptsGit @('ls-tree', $Commit, '--', $relativePath)
        if ($entry -notmatch '^100(?:644|755) blob [0-9a-f]{40}\t') {
            throw "O arquivo $relativePath nao e um script regular."
        }
        $relativePath
    }
}

function Assert-ScriptSyntax([string[]] $Paths) {
    if ($Paths.Count -eq 0) { return }

    $temp = Join-Path ([IO.Path]::GetTempPath()) ('pspanel-scripts-' + [guid]::NewGuid())
    New-Item -ItemType Directory -Path $temp | Out-Null
    try {
        $archive = Join-Path $temp 'scripts.zip'
        $extract = Join-Path $temp 'extracted'
        Invoke-ScriptsGit (@('archive', '--format=zip', "--output=$archive", $Commit, '--') + $Paths) | Out-Null
        if (-not ('System.IO.Compression.ZipFile' -as [type])) {
            Add-Type -AssemblyName System.IO.Compression.FileSystem
        }
        [System.IO.Compression.ZipFile]::ExtractToDirectory($archive, $extract)
        foreach ($path in $Paths) {
            $parseErrors = $null
            [void][System.Management.Automation.Language.Parser]::ParseFile(
                (Join-Path $extract $path), [ref]$null, [ref]$parseErrors
            )
            if ($parseErrors.Count) {
                throw "Erro de sintaxe em ${path}: $($parseErrors[0].Message)"
            }
        }
    } finally {
        Remove-Item -LiteralPath $temp -Recurse -Force
    }
}

Assert-CleanCheckout
$previous = Invoke-ScriptsGit @('rev-parse', 'HEAD')
if (-not $Preview -and $previous -ne $ExpectedPreviousCommit) {
    throw 'O commit ativo mudou desde a simulacao. Simule novamente.'
}
Assert-PublishedCommit
if (-not (Test-Path -LiteralPath (Join-Path $root 'src\services\scriptDeploymentGate.js') -PathType Leaf)) {
    throw 'Instale primeiro uma release completa que inclua o bloqueio de execucoes manuais.'
}

# Store the target object without changing refs or checked-out files in a preview.
Invoke-ScriptsGit @('fetch', '--no-tags', '--no-write-fetch-head', 'origin', $Commit) | Out-Null
$paths = @(Get-ScriptChanges $previous)
if ($paths.Count -eq 0 -and $previous -ne $Commit) {
    throw 'Nao ha mudancas em scripts entre o commit ativo e o publicado.'
}
Assert-ScriptSyntax $paths

$result = [pscustomobject]@{
    Status = 'SimulacaoAprovada'
    PreviousCommit = $previous
    TargetCommit = $Commit
    ActiveCommit = $previous
    Scripts = $paths
}
if ($Preview) { return $result }
if ($paths.Count -eq 0) {
    $result.Status = 'SemAlteracoes'
    return $result
}

$lockPath = Join-Path (Split-Path -Parent $root) 'PSPanel.deploy.lock'
$lock = [IO.File]::Open($lockPath, [IO.FileMode]::OpenOrCreate, [IO.FileAccess]::ReadWrite, [IO.FileShare]::None)
$directory = Join-Path $root 'log\script-deploy'
$marker = Join-Path $directory 'paused'
$ownsMarker = $false
$restoreWorker = $false
$keepPaused = $false
try {
    Assert-CleanCheckout
    if ((Invoke-ScriptsGit @('rev-parse', 'HEAD')) -ne $previous) {
        throw 'O commit ativo mudou durante a pre-validacao. Simule novamente.'
    }

    New-Item -ItemType Directory -Path $directory -Force | Out-Null
    $stream = [IO.File]::Open($marker, [IO.FileMode]::CreateNew, [IO.FileAccess]::Write, [IO.FileShare]::Read)
    $ownsMarker = $true
    $stream.Dispose()

    $scheduler = New-Object -ComObject 'Schedule.Service'
    $scheduler.Connect()
    $worker = $scheduler.GetFolder('\').GetTask('PSPanel Schedule Worker')
    if ($worker.Enabled) {
        $restoreWorker = $true
        $worker.Enabled = $false
    }
    $deadline = (Get-Date).AddSeconds(60)
    while ($worker.GetInstances(0).Count -gt 0 -or
        @(Get-ChildItem -LiteralPath $directory -Directory -Filter 'manual-*').Count -gt 0) {
        if ((Get-Date) -ge $deadline) {
            throw 'Ainda ha execucoes em andamento. Nenhum script foi atualizado.'
        }
        Start-Sleep -Seconds 1
    }

    Assert-PublishedCommit
    Assert-CleanCheckout
    try {
        Invoke-ScriptsGit @('switch', '--detach', '--no-overwrite-ignore', $Commit) | Out-Null
        $result.ActiveCommit = Invoke-ScriptsGit @('rev-parse', 'HEAD')
        if ($result.ActiveCommit -ne $Commit) { throw 'O commit ativo nao corresponde ao aprovado.' }
        Assert-CleanCheckout
    } catch {
        $deploymentError = $_
        $keepPaused = $true
        if ((Invoke-ScriptsGit @('rev-parse', 'HEAD')) -ne $previous) {
            Invoke-ScriptsGit @('switch', '--detach', '--no-overwrite-ignore', $previous) | Out-Null
        }
        Assert-CleanCheckout
        $keepPaused = $false
        throw $deploymentError
    }
    $result.Status = 'Sucesso'
} finally {
    try {
        if ($keepPaused) {
            Write-Warning "Rollback nao confirmado. Execucoes permanecem pausadas. Commit anterior: $previous."
        } else {
            try {
                if ($restoreWorker) { $worker.Enabled = $true }
            } finally {
                if ($ownsMarker) { Remove-Item -LiteralPath $marker }
            }
        }
    } finally {
        $lock.Dispose()
    }
}
return $result
