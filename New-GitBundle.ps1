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
    # Nombres de ramas y tags en UTF-8, sin depender de la página de códigos.
    $previousEncoding = $null
    try { $previousEncoding = [Console]::OutputEncoding; [Console]::OutputEncoding = New-Object System.Text.UTF8Encoding($false) } catch { }
    try {
        $output = @(& git -c core.longpaths=true @Arguments 2>&1)
        $exitCode = $LASTEXITCODE
    }
    finally {
        if ($previousEncoding) { try { [Console]::OutputEncoding = $previousEncoding } catch { } }
    }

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

function Assert-ContainsPreviousBundle {
    # Compuerta: el bundle nuevo tiene que contener TODO lo del anterior, por nombre
    # y por commit. Cada referencia anterior debe estar igual, conservada como
    # refs/respaldo/<tipo>/<nombre>/<oid12>, o como antecesora de la misma rama.
    # Es independiente del código que conserva la historia: si ese código falla,
    # el bundle anterior queda intacto.
    param([string[]]$PreviousHeads, [string[]]$NewHeads)

    $archive = 'refs/respaldo/'
    $exact = New-Object 'System.Collections.Generic.Dictionary[string,string]' ([System.StringComparer]::Ordinal)
    # Las conservadas llevan el commit en el nombre: en Windows, Feature y feature
    # con el mismo commit comparten archivo y quedan con una sola grafía.
    $kept = New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::OrdinalIgnoreCase)
    foreach ($line in $NewHeads) {
        $oid, $name = ([string]$line) -split ' ', 2
        $exact[$name] = $oid
        if ($name.StartsWith($archive)) { [void]$kept.Add("$name $oid") }
    }

    $missing = @()
    foreach ($line in $PreviousHeads) {
        $oid, $name = ([string]$line) -split ' ', 2
        if (-not $name -or -not $name.StartsWith('refs/')) { continue }
        if ($exact.ContainsKey($name) -and $exact[$name] -ceq $oid) { continue }
        if ($name.StartsWith($archive)) {
            if ($kept.Contains("$name $oid")) { continue }
        }
        else {
            if ($kept.Contains(($archive + $name.Substring(5) + '/' + $oid.Substring(0, 12) + ' ' + $oid))) { continue }
            if ($exact.ContainsKey($name) -and -not $name.StartsWith('refs/tags/')) {
                $isAncestor = $true
                try { Invoke-Git -Arguments @('-C', $MirrorPath, 'merge-base', '--is-ancestor', $oid, $exact[$name]) -Operation 'Comparación con el bundle anterior' | Out-Null }
                catch { $isAncestor = $false }
                if ($isAncestor) { continue }
            }
        }
        $missing += "$name ($($oid.Substring(0, 12)))"
    }
    if ($missing.Count -gt 0) {
        throw ("El bundle nuevo no contiene {0} referencias del anterior, así que no lo reemplaza. Faltan: {1}" -f $missing.Count, ((@($missing) | Select-Object -First 5) -join ', '))
    }
}

function Get-Sha256 {
    param([Parameter(Mandatory = $true)][string]$Path)
    (Get-FileHash -LiteralPath $Path -Algorithm SHA256).Hash.ToLowerInvariant()
}

function Save-Report {
    # Primero a un temporal: un corte no deja el reporte a medio escribir.
    param([Parameter(Mandatory = $true)]$Object)
    $Object | ConvertTo-Json -Depth 8 | Set-Content -LiteralPath "$ReportPath.partial" -Encoding UTF8
    Move-Item -LiteralPath "$ReportPath.partial" -Destination $ReportPath -Force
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
        Save-Report -Object $report
        Write-Host "Sin referencias Git; se omite el bundle para $Repository." -ForegroundColor Yellow
        return
    }

    # Restauraciones de prueba que dejó una corrida cortada (también las que hacía
    # -VerifyOnly en versiones anteriores).
    foreach ($pattern in @('.bundle-restore-*', '.bundle-verify-*')) {
        Get-ChildItem -LiteralPath (Split-Path -Parent $BundlePath) -Directory -Force -Filter $pattern -ErrorAction SilentlyContinue |
            Where-Object { ((Get-Date) - $_.LastWriteTime).TotalHours -gt 24 } |
            ForEach-Object { Remove-Item -LiteralPath $_.FullName -Recurse -Force -ErrorAction SilentlyContinue }
    }
    # Restos de una corrida cortada. Sin borrar el .lock, git no vuelve a crear el bundle.
    foreach ($leftover in @($temporaryBundle, "$temporaryBundle.lock")) {
        if (Test-Path -LiteralPath $leftover) { Remove-Item -LiteralPath $leftover -Force }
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

    if (Test-Path -LiteralPath $BundlePath -PathType Leaf) {
        # Si el anterior no se puede leer, esto corta con error y no se lo reemplaza.
        $previousHeads = @(Invoke-Git -Arguments @('bundle', 'list-heads', $BundlePath) -Operation 'Lectura del bundle anterior')
        Assert-ContainsPreviousBundle -PreviousHeads $previousHeads -NewHeads $bundleHeads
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

    Save-Report -Object $report
    Write-Host "Bundle creado y verificado: $BundlePath" -ForegroundColor Green
    Write-Host "SHA256: $finalHash"
}
catch {
    foreach ($leftover in @($temporaryBundle, "$temporaryBundle.lock")) {
        if (Test-Path -LiteralPath $leftover) { Remove-Item -LiteralPath $leftover -Force -ErrorAction SilentlyContinue }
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
    try { Save-Report -Object $failureReport } catch { }
    throw
}
