[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)]
    [string]$Repository,

    [Parameter(Mandatory = $true)]
    [string]$MirrorPath,

    [Parameter(Mandatory = $true)]
    [string]$BundlePath,

    [Parameter(Mandatory = $true)]
    [string]$ReportPath
)

$ErrorActionPreference = 'Stop'

function Invoke-Git {
    param(
        [Parameter(Mandatory = $true)][string[]]$Arguments,
        [Parameter(Mandatory = $true)][string]$Operation
    )

    $output = @(& git @Arguments 2>&1)
    $exitCode = $LASTEXITCODE

    if ($exitCode -ne 0) {
        $details = ($output | ForEach-Object { [string]$_ }) -join [Environment]::NewLine
        throw "$Operation falló (git exit code $exitCode). $details"
    }

    return $output
}

function Get-Sha256 {
    param([Parameter(Mandatory = $true)][string]$Path)
    (Get-FileHash -LiteralPath $Path -Algorithm SHA256).Hash.ToLowerInvariant()
}

$startedAt = Get-Date
$gitCommand = Get-Command git -ErrorAction SilentlyContinue
if (-not $gitCommand) {
    throw 'Git no está instalado o no está disponible en PATH.'
}
if (-not (Test-Path -LiteralPath $MirrorPath -PathType Container)) {
    throw "No existe el Git mirror: $MirrorPath"
}

$bundleDirectory = Split-Path -Parent $BundlePath
$reportDirectory = Split-Path -Parent $ReportPath
New-Item -ItemType Directory -Force -Path $bundleDirectory, $reportDirectory | Out-Null

$temporaryBundle = "$BundlePath.partial"
$backupBundle = "$BundlePath.previous"
$report = $null

try {
    # A mirror repository stores branches and tags under refs/*.
    $refs = @(Invoke-Git -Arguments @('-C', $MirrorPath, 'for-each-ref', '--format=%(refname)') -Operation 'Enumeración de referencias')
    $refs = @($refs | Where-Object { -not [string]::IsNullOrWhiteSpace([string]$_) })

    if ($refs.Count -eq 0) {
        $report = [PSCustomObject]@{
            Repository = $Repository
            Status = 'SKIPPED_EMPTY'
            StartedAt = $startedAt.ToString('o')
            FinishedAt = (Get-Date).ToString('o')
            Bundle = $BundlePath
            Size = 0
            SHA256 = $null
            References = @()
            Message = 'El repositorio no contiene referencias; no hay historial que empaquetar.'
        }
        $report | ConvertTo-Json -Depth 8 | Set-Content -LiteralPath $ReportPath -Encoding UTF8
        Write-Host "Sin referencias Git; se omite el bundle para $Repository." -ForegroundColor Yellow
        return
    }

    if (Test-Path -LiteralPath $temporaryBundle) {
        Remove-Item -LiteralPath $temporaryBundle -Force
    }

    # --all includes all refs (branches, tags and other advertised refs).
    Invoke-Git -Arguments @('-C', $MirrorPath, 'bundle', 'create', $temporaryBundle, '--all') -Operation 'Creación del bundle' | Out-Null

    if (-not (Test-Path -LiteralPath $temporaryBundle -PathType Leaf)) {
        throw 'Git no generó el archivo bundle.'
    }
    if ((Get-Item -LiteralPath $temporaryBundle).Length -le 0) {
        throw 'Git generó un bundle vacío.'
    }

    # Verify the bundle before replacing any previous known-good copy.
    Invoke-Git -Arguments @('-C', $MirrorPath, 'bundle', 'verify', $temporaryBundle) -Operation 'Verificación del bundle' | Out-Null

    $bundleHeads = @(Invoke-Git -Arguments @('-C', $MirrorPath, 'bundle', 'list-heads', $temporaryBundle) -Operation 'Lectura de referencias del bundle')
    $bundleHeads = @($bundleHeads | Where-Object { -not [string]::IsNullOrWhiteSpace([string]$_) })
    if ($bundleHeads.Count -eq 0) {
        throw 'El bundle pasó la verificación, pero no contiene referencias.'
    }

    $hash = Get-Sha256 -Path $temporaryBundle
    $size = (Get-Item -LiteralPath $temporaryBundle).Length

    # Keep the previous bundle until the new one has passed all checks.
    if (Test-Path -LiteralPath $BundlePath) {
        if (Test-Path -LiteralPath $backupBundle) {
            Remove-Item -LiteralPath $backupBundle -Force
        }
        Move-Item -LiteralPath $BundlePath -Destination $backupBundle -Force
    }

    try {
        Move-Item -LiteralPath $temporaryBundle -Destination $BundlePath -Force
    }
    catch {
        if (Test-Path -LiteralPath $backupBundle) {
            Move-Item -LiteralPath $backupBundle -Destination $BundlePath -Force
        }
        throw
    }

    # Verify the final path too, not just the temporary file.
    Invoke-Git -Arguments @('-C', $MirrorPath, 'bundle', 'verify', $BundlePath) -Operation 'Verificación final del bundle' | Out-Null
    $finalHash = Get-Sha256 -Path $BundlePath
    if ($finalHash -ne $hash) {
        throw 'El SHA256 del bundle cambió durante la promoción.'
    }

    if (Test-Path -LiteralPath $backupBundle) {
        Remove-Item -LiteralPath $backupBundle -Force
    }

    $report = [PSCustomObject]@{
        Repository = $Repository
        Status = 'CREATED_VERIFIED'
        StartedAt = $startedAt.ToString('o')
        FinishedAt = (Get-Date).ToString('o')
        Bundle = $BundlePath
        Size = $size
        SHA256 = $finalHash
        ReferenceCount = $bundleHeads.Count
        References = @($bundleHeads)
        Verification = 'git bundle verify'
        Message = 'Bundle creado, verificado y promovido correctamente.'
    }

    $report | ConvertTo-Json -Depth 8 | Set-Content -LiteralPath $ReportPath -Encoding UTF8
    Write-Host "Bundle creado y verificado: $BundlePath" -ForegroundColor Green
    Write-Host "SHA256: $finalHash"
}
catch {
    if (Test-Path -LiteralPath $temporaryBundle) {
        Remove-Item -LiteralPath $temporaryBundle -Force -ErrorAction SilentlyContinue
    }
    if ((-not (Test-Path -LiteralPath $BundlePath)) -and (Test-Path -LiteralPath $backupBundle)) {
        Move-Item -LiteralPath $backupBundle -Destination $BundlePath -Force
    }

    $failureReport = [PSCustomObject]@{
        Repository = $Repository
        Status = 'FAILED'
        StartedAt = $startedAt.ToString('o')
        FinishedAt = (Get-Date).ToString('o')
        Bundle = $BundlePath
        Error = $_.Exception.Message
    }
    $failureReport | ConvertTo-Json -Depth 8 | Set-Content -LiteralPath $ReportPath -Encoding UTF8
    throw
}
