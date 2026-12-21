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

    # Windows PowerShell 5.1 turns each stderr line of a native command into an
    # ErrorRecord when it is redirected, and with ErrorActionPreference = 'Stop'
    # the first one aborts the script, even on success (git writes progress and
    # "is okay" messages to stderr). Only the exit code decides success here.
    $ErrorActionPreference = 'Continue'
    $output = @(& git @Arguments 2>&1)
    $exitCode = $LASTEXITCODE

    if ($exitCode -ne 0) {
        $details = ($output | ForEach-Object { [string]$_ }) -join [Environment]::NewLine
        throw "$Operation falló (git exit code $exitCode). $details"
    }

    # Return stdout lines only; stderr messages are informational on success.
    return @($output | Where-Object { $_ -isnot [System.Management.Automation.ErrorRecord] } | ForEach-Object { [string]$_ })
}

function Test-BundleRestore {
    param(
        [Parameter(Mandatory = $true)][string]$Path,
        [Parameter(Mandatory = $true)][string[]]$ExpectedHeads
    )

    # Clone the bundle into a throwaway repository and compare every ref with
    # the ones the bundle advertises. This proves the bundle can rebuild the
    # repository without GitHub.
    # The temporary clone lives next to the bundle (same drive as the backup)
    # instead of %TEMP%, which may not have room for a large repository.
    $restoreDir = Join-Path (Split-Path -Parent $Path) (".bundle-restore-" + [guid]::NewGuid().ToString('N'))
    try {
        Invoke-Git -Arguments @('clone', '--mirror', '--quiet', $Path, $restoreDir) -Operation 'Restauración de prueba desde el bundle' | Out-Null
        Invoke-Git -Arguments @('-C', $restoreDir, 'fsck', '--connectivity-only', '--no-progress') -Operation 'Comprobación de conectividad del repositorio restaurado' | Out-Null

        $restored = @(Invoke-Git -Arguments @('-C', $restoreDir, 'for-each-ref', '--format=%(objectname) %(refname)') -Operation 'Lectura de referencias restauradas')
        $restored = @($restored | Where-Object { $_ } | Sort-Object)
        $expected = @($ExpectedHeads | Where-Object { $_ -and ($_ -notmatch ' HEAD$') } | Sort-Object)

        $difference = @(Compare-Object -ReferenceObject $expected -DifferenceObject $restored)
        if ($difference.Count -gt 0) {
            $missing = @($difference | Where-Object { $_.SideIndicator -eq '<=' } | ForEach-Object { $_.InputObject })
            $extra = @($difference | Where-Object { $_.SideIndicator -eq '=>' } | ForEach-Object { $_.InputObject })
            throw ("La restauración de prueba no coincide con el bundle. Faltan: {0}. Sobran: {1}." -f ($missing -join ', '), ($extra -join ', '))
        }

        return $restored.Count
    }
    finally {
        if (Test-Path -LiteralPath $restoreDir) {
            Remove-Item -LiteralPath $restoreDir -Recurse -Force -ErrorAction SilentlyContinue
            if (Test-Path -LiteralPath $restoreDir) {
                Write-Warning "No se pudo borrar la carpeta temporal de restauración: $restoreDir"
            }
        }
    }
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
$promoted = $false

# A run interrupted between the two Move-Item calls below can leave only the
# .previous copy. Put it back before doing anything else.
if ((-not (Test-Path -LiteralPath $BundlePath)) -and (Test-Path -LiteralPath $backupBundle)) {
    Move-Item -LiteralPath $backupBundle -Destination $BundlePath -Force
}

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

    $restoredRefs = Test-BundleRestore -Path $temporaryBundle -ExpectedHeads $bundleHeads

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
        $promoted = $true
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
    $promoted = $false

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
        RestoreTest = 'PASSED'
        RestoredReferenceCount = $restoredRefs
        Message = 'Bundle creado, verificado, restaurado en prueba y promovido correctamente.'
    }

    $report | ConvertTo-Json -Depth 8 | Set-Content -LiteralPath $ReportPath -Encoding UTF8
    Write-Host "Bundle creado y verificado: $BundlePath" -ForegroundColor Green
    Write-Host "SHA256: $finalHash"
}
catch {
    if (Test-Path -LiteralPath $temporaryBundle) {
        Remove-Item -LiteralPath $temporaryBundle -Force -ErrorAction SilentlyContinue
    }
    # If the new bundle was already promoted but a later check failed, remove it
    # so it never stands in for a validated copy, then restore the previous one.
    if ($promoted -and (Test-Path -LiteralPath $BundlePath)) {
        Remove-Item -LiteralPath $BundlePath -Force -ErrorAction SilentlyContinue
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
    # Writing the report must not hide the original error (e.g. disk full).
    try { $failureReport | ConvertTo-Json -Depth 8 | Set-Content -LiteralPath $ReportPath -Encoding UTF8 } catch { }
    throw
}
