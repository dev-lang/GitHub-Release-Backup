[CmdletBinding()]
param(
    [string]$Repository,
    [string]$Owner,
    [string]$Repo,
    [string]$Destination = "D:\GitHub-Backups",
    [ValidateSet('Auto', 'GitHub', 'Gitea', 'GitLab', 'Git')][string]$Provider = 'Auto',
    [string]$ServerUrl,
    [switch]$SkipGitMirror,
    [switch]$VerifyOnly,
    # Archivo .txt (una URL por línea) o .csv (columnas Repository, Provider, ServerUrl).
    [string]$RepositoryList,
    # Crea una carpeta nueva DDMMYYYYHHMMSSmmm dentro del destino para esta copia.
    [switch]$Snapshot,
    [ValidateRange(1, 10)][int]$RetryCount = 5,
    [ValidateRange(1, 60)][int]$RetryDelaySeconds = 3
)

$ErrorActionPreference = 'Stop'
# The progress bar of Invoke-WebRequest slows downloads heavily in Windows
# PowerShell 5.1 and floods redirected output; the log already reports progress.
$ProgressPreference = 'SilentlyContinue'
$script:StartedAt = Get-Date
$script:Failures = New-Object System.Collections.Generic.List[object]
$script:Results = New-Object System.Collections.Generic.List[object]

function Write-Log {
    param(
        [Parameter(Mandatory=$true)][string]$Message,
        [ValidateSet('INFO','WARN','ERROR','SUCCESS','DEBUG')][string]$Level = 'INFO'
    )

    $line = "{0} [{1}] {2}" -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $Level, $Message
    if ($script:LogFile) { Add-Content -LiteralPath $script:LogFile -Value $line -Encoding UTF8 }

    switch ($Level) {
        'ERROR'   { Write-Host $line -ForegroundColor Red }
        'WARN'    { Write-Host $line -ForegroundColor Yellow }
        'SUCCESS' { Write-Host $line -ForegroundColor Green }
        'DEBUG'   { Write-Host $line -ForegroundColor DarkGray }
        default   { Write-Host $line }
    }
}

function Get-HttpStatusCode {
    param([System.Exception]$Exception)
    try {
        if ($Exception.Response -and $Exception.Response.StatusCode) {
            return [int]$Exception.Response.StatusCode
        }
    } catch {}
    return $null
}

function Get-RetryAfterSeconds {
    param([System.Exception]$Exception)
    try {
        $value = $Exception.Response.Headers['Retry-After']
        if ($value) {
            $seconds = 0
            if ([int]::TryParse([string]$value, [ref]$seconds)) {
                return [Math]::Max(1, [Math]::Min(300, $seconds))
            }
            $retryDate = [DateTimeOffset]::MinValue
            if ([DateTimeOffset]::TryParse([string]$value, [ref]$retryDate)) {
                return [Math]::Max(1, [Math]::Min(300, [int][Math]::Ceiling(($retryDate.LocalDateTime - (Get-Date)).TotalSeconds)))
            }
        }
        $reset = $Exception.Response.Headers['X-RateLimit-Reset']
        if ($reset) {
            $resetEpoch = 0
            if ([long]::TryParse([string]$reset, [ref]$resetEpoch)) {
                $resetAt = [DateTimeOffset]::FromUnixTimeSeconds($resetEpoch).LocalDateTime
                return [Math]::Max(1, [Math]::Min(300, [int][Math]::Ceiling(($resetAt - (Get-Date)).TotalSeconds)))
            }
        }
    } catch {}
    return $null
}

function Invoke-WithRetry {
    param(
        [Parameter(Mandatory=$true)][scriptblock]$Action,
        [Parameter(Mandatory=$true)][string]$Operation
    )

    for ($attempt = 1; $attempt -le $script:RetryCount; $attempt++) {
        try {
            return (& $Action)
        }
        catch {
            $status = Get-HttpStatusCode -Exception $_.Exception
            $isRateLimit = $false
            if ($status -eq 403) {
                $isRateLimit = ($_.Exception.Message -match 'rate limit')
                try { if ($_.Exception.Response.Headers['X-RateLimit-Remaining'] -eq '0' -or $_.Exception.Response.Headers['Retry-After']) { $isRateLimit = $true } } catch {}
            }
            $nonRetryable = ($status -in @(400, 401, 404, 422)) -or ($status -eq 403 -and -not $isRateLimit)
            if ($nonRetryable -or $attempt -ge $script:RetryCount) {
                throw
            }

            $wait = Get-RetryAfterSeconds -Exception $_.Exception
            if (-not $wait) {
                $wait = [Math]::Min(60, $script:RetryDelaySeconds * [Math]::Pow(2, ($attempt - 1)))
                $wait += (Get-Random -Minimum 0 -Maximum 3)
            }

            Write-Log -Level WARN -Message ("{0}: intento {1}/{2} falló{3}. Reintentando en {4}s. {5}" -f $Operation, $attempt, $script:RetryCount, $(if ($status) { " (HTTP $status)" } else { '' }), $wait, $_.Exception.Message)
            Start-Sleep -Seconds ([int]$wait)
        }
    }
}

function Get-Sha256 {
    param([Parameter(Mandatory=$true)][string]$Path)
    return (Get-FileHash -LiteralPath $Path -Algorithm SHA256).Hash.ToLowerInvariant()
}

function Invoke-GitCapture {
    # Runs git and returns its exit code and combined output without letting
    # stderr lines abort the script under Windows PowerShell 5.1.
    param([Parameter(Mandatory=$true)][string[]]$Arguments)
    $ErrorActionPreference = 'Continue'
    # Sin preguntas por usuario/contraseña en la consola: un repo que pide
    # credenciales falla en lugar de dejar el backup esperando.
    $previousPrompt = $env:GIT_TERMINAL_PROMPT
    $env:GIT_TERMINAL_PROMPT = '0'
    try {
        $output = @(& git @Arguments 2>&1 | ForEach-Object { [string]$_ })
        $code = $LASTEXITCODE
    }
    finally {
        if ($null -eq $previousPrompt) { Remove-Item Env:GIT_TERMINAL_PROMPT -ErrorAction SilentlyContinue } else { $env:GIT_TERMINAL_PROMPT = $previousPrompt }
    }
    return [PSCustomObject]@{ ExitCode = $code; Output = ($output -join ' ') }
}

function Test-GitBundleFile {
    # `git bundle verify` must run inside a repository, so use an empty
    # temporary one (a full bundle has no prerequisites). It only checks the
    # header and refs, not the pack data, so the bundle is also restored into
    # a temporary repository and checked with fsck.
    param([Parameter(Mandatory=$true)][string]$Path)
    # Temporary repositories live next to the bundle (same drive as the backup).
    $tempRoot = Join-Path (Split-Path -Parent $Path) (".bundle-verify-" + [guid]::NewGuid().ToString('N'))
    $emptyRepo = Join-Path $tempRoot 'empty.git'
    $restoreRepo = Join-Path $tempRoot 'restore.git'
    try {
        $steps = @(
            @('init', '--quiet', '--bare', $emptyRepo),
            @('-C', $emptyRepo, 'bundle', 'verify', $Path),
            @('clone', '--mirror', '--quiet', $Path, $restoreRepo),
            # Same criterion as at creation time: the clone already ran
            # index-pack (object hashes and pack checksum); a full fsck would
            # reject legacy-but-valid objects found in real repositories.
            @('-C', $restoreRepo, 'fsck', '--connectivity-only', '--no-progress')
        )
        foreach ($step in $steps) {
            $result = Invoke-GitCapture -Arguments $step
            if ($result.ExitCode -ne 0) { return $result }
        }
        return $result
    }
    finally {
        if (Test-Path -LiteralPath $tempRoot) {
            Remove-Item -LiteralPath $tempRoot -Recurse -Force -ErrorAction SilentlyContinue
            if (Test-Path -LiteralPath $tempRoot) {
                Write-Warning "No se pudo borrar la carpeta temporal de verificación: $tempRoot"
            }
        }
    }
}

function Add-Result {
    param(
        [string]$File,
        [string]$Status,
        [string]$LocalSHA256,
        [string]$RemoteSHA256,
        [string]$Message
    )
    $script:Results.Add([PSCustomObject]@{
        Timestamp    = (Get-Date).ToString('o')
        File         = $File
        Status       = $Status
        Size         = if (Test-Path -LiteralPath $File) { (Get-Item -LiteralPath $File).Length } else { 0 }
        SHA256       = $LocalSHA256
        RemoteSHA256 = $RemoteSHA256
        Message      = $Message
    })
}

function Test-ExistingFile {
    param(
        [string]$Path,
        [object]$ExpectedSize,
        [string]$ExpectedDigest,
        [string]$PreviousDigest
    )

    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) { return $false }

    $item = Get-Item -LiteralPath $Path
    if (($null -ne $ExpectedSize) -and $item.Length -ne [long]$ExpectedSize) { return $false }

    $local = Get-Sha256 -Path $Path
    if ($ExpectedDigest) {
        return ($local -eq $ExpectedDigest.ToLowerInvariant())
    }

    # For endpoints without a remote digest (source archives), trust an existing
    # file only when it matches the checksum recorded by the previous manifest.
    if ($PreviousDigest) {
        return ($local -eq $PreviousDigest.ToLowerInvariant())
    }

    return $false
}

function Invoke-VerifiedDownload {
    param(
        [Parameter(Mandatory=$true)][string]$Url,
        [Parameter(Mandatory=$true)][string]$Path,
        [string]$Operation,
        [object]$ExpectedSize,
        [string]$ExpectedDigest,
        [string]$PreviousDigest,
        # Un fallo de un archivo opcional se registra como aviso, no como error.
        [switch]$Optional
    )

    if (Test-ExistingFile -Path $Path -ExpectedSize $ExpectedSize -ExpectedDigest $ExpectedDigest -PreviousDigest $PreviousDigest) {
        $hash = Get-Sha256 -Path $Path
        Write-Log -Level SUCCESS -Message "Verificado, se conserva: $Path"
        Add-Result -File $Path -Status 'SKIPPED_VERIFIED' -LocalSHA256 $hash -RemoteSHA256 $ExpectedDigest -Message 'Archivo existente verificado.'
        return
    }

    $parent = Split-Path -Parent $Path
    New-Item -ItemType Directory -Force -Path $parent | Out-Null
    $partial = "$Path.partial"

    if (Test-Path -LiteralPath $partial) {
        Remove-Item -LiteralPath $partial -Force
    }

    try {
        Invoke-WithRetry -Operation $Operation -Action {
            if (Test-Path -LiteralPath $partial) {
                Remove-Item -LiteralPath $partial -Force
            }

            Invoke-WebRequest -Uri $Url -Headers $script:Headers -OutFile $partial -UseBasicParsing

            if (-not (Test-Path -LiteralPath $partial -PathType Leaf)) {
                throw "La descarga no generó el archivo esperado."
            }

            $downloaded = Get-Item -LiteralPath $partial
            if ($downloaded.Length -le 0) {
                throw "La descarga generó un archivo vacío."
            }
            if (($null -ne $ExpectedSize) -and $downloaded.Length -ne [long]$ExpectedSize) {
                throw "Tamaño incorrecto: esperado $([long]$ExpectedSize), recibido $($downloaded.Length)."
            }

            if ($ExpectedDigest) {
                $actual = Get-Sha256 -Path $partial
                if ($actual -ne $ExpectedDigest.ToLowerInvariant()) {
                    throw "SHA256 remoto no coincide. Esperado: $ExpectedDigest; recibido: $actual"
                }
            }
        } | Out-Null

        # Replace the destination only after the temporary download is complete
        # and has passed size/digest validation.
        Move-Item -LiteralPath $partial -Destination $Path -Force | Out-Null

        $hash = Get-Sha256 -Path $Path
        $status = if ($ExpectedDigest) { 'DOWNLOADED_VERIFIED' } else { 'DOWNLOADED_HASHED' }
        $message = if ($ExpectedDigest) { "Descarga validada contra SHA256 de $($script:Source.ProviderName)." } else { "Descarga completada; $($script:Source.ProviderName) no publicó digest para este archivo." }
        Write-Log -Level SUCCESS -Message "Descargado: $Path"
        Add-Result -File $Path -Status $status -LocalSHA256 $hash -RemoteSHA256 $ExpectedDigest -Message $message
    }
    catch {
        if (Test-Path -LiteralPath $partial) {
            Remove-Item -LiteralPath $partial -Force -ErrorAction SilentlyContinue
        }
        if ($Optional) {
            Write-Log -Level WARN -Message ("No se pudo descargar {0} (link opcional, no cuenta como error): {1}" -f $Operation, $_.Exception.Message)
            return
        }
        $script:Failures.Add([PSCustomObject]@{ Operation = $Operation; File = $Path; Error = $_.Exception.Message })
        Write-Log -Level ERROR -Message ("Falló {0}: {1}" -f $Operation, $_.Exception.Message)
    }
}

function Read-RepositoryList {
    # TXT: una URL por línea; se ignoran líneas vacías y las que empiezan con #.
    # CSV: columna Repository (o Url) y, opcionales, Provider y ServerUrl.
    param([Parameter(Mandatory=$true)][string]$Path)

    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) { throw "No se encontró la lista de repositorios: $Path" }
    $entries = @()
    if ([IO.Path]::GetExtension($Path) -eq '.csv') {
        # Excel en español guarda los CSV separados por punto y coma.
        $header = [string](Get-Content -LiteralPath $Path -Encoding UTF8 -TotalCount 1)
        $delimiter = if ($header.Contains(';') -and -not $header.Contains(',')) { ';' } else { ',' }
        $rows = @(Import-Csv -LiteralPath $Path -Encoding UTF8 -Delimiter $delimiter)
        foreach ($row in $rows) {
            $url = if ($row.PSObject.Properties['Repository']) { $row.Repository } elseif ($row.PSObject.Properties['Url']) { $row.Url } else { $null }
            if (-not $url -or ([string]$url).Trim().StartsWith('#')) { continue }
            $providerValue = if ($row.PSObject.Properties['Provider'] -and $row.Provider) { ([string]$row.Provider).Trim() } else { $null }
            if ($providerValue -and $providerValue -notin @('Auto', 'GitHub', 'Gitea', 'GitLab')) { throw "Plataforma no válida en la lista para ${url}: $providerValue" }
            $serverValue = if ($row.PSObject.Properties['ServerUrl'] -and $row.ServerUrl) { ([string]$row.ServerUrl).Trim() } else { $null }
            $entries += [PSCustomObject]@{ Repository = ([string]$url).Trim(); Provider = $providerValue; ServerUrl = $serverValue }
        }
    }
    else {
        foreach ($line in @(Get-Content -LiteralPath $Path -Encoding UTF8)) {
            $value = ([string]$line).Trim()
            if (-not $value -or $value.StartsWith('#')) { continue }
            $entries += [PSCustomObject]@{ Repository = $value; Provider = $null; ServerUrl = $null }
        }
    }

    # Sin repetidos (misma URL, sin importar mayúsculas ni la barra final).
    $seen = @{}
    $unique = @()
    foreach ($entry in $entries) {
        $key = $entry.Repository.TrimEnd('/').ToLowerInvariant() -replace '\.git$', ''
        if ($seen.ContainsKey($key)) { Write-Log -Level WARN -Message "Repositorio repetido en la lista, se omite: $($entry.Repository)"; continue }
        $seen[$key] = $true
        $unique += $entry
    }
    # Sin coma: el llamador envuelve con @().
    return $unique
}

# -----------------------------------------------------------------------------
# 0. COPIA NUEVA (-Snapshot) Y LISTA DE REPOSITORIOS (-RepositoryList)
# -----------------------------------------------------------------------------
# Absolute, normalized path: git resolves relative paths against its own -C
# directory, and the manifest derives relative names from $BaseDir.
$Destination = [IO.Path]::GetFullPath($ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($Destination))

if ($Snapshot) {
    if ($VerifyOnly) {
        throw '-Snapshot no se puede usar con -VerifyOnly. Para verificar una copia, indicá su carpeta en -Destination.'
    }
    # Una carpeta por copia: un force push posterior en el repositorio no toca
    # las copias anteriores. Formato pedido: día, mes, año, hora, minutos,
    # segundos y milisegundos (DDMMYYYYHHMMSSmmm).
    $Destination = Join-Path $Destination (Get-Date -Format 'ddMMyyyyHHmmssfff')
    if (Test-Path -LiteralPath $Destination) { throw "La carpeta de la copia ya existe: $Destination" }
    New-Item -ItemType Directory -Force -Path $Destination | Out-Null
    Write-Log -Message "Carpeta de esta copia: $Destination"
}

if ($RepositoryList) {
    if ($Repository -or $Owner -or $Repo) {
        throw 'Usá -RepositoryList o un repositorio (-Repository / -Owner y -Repo), no los dos.'
    }
    $listPath = [IO.Path]::GetFullPath($ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($RepositoryList))
    $entries = @(Read-RepositoryList -Path $listPath)
    if ($entries.Count -eq 0) { throw "La lista no tiene repositorios: $listPath" }

    $listStarted = Get-Date
    $listReportDir = Join-Path $Destination 'list-reports'
    New-Item -ItemType Directory -Force -Path $listReportDir | Out-Null
    $stamp = Get-Date -Format 'yyyyMMdd_HHmmss'
    $script:LogFile = Join-Path $listReportDir ("list_{0}_{1}.log" -f $stamp, $(if ($VerifyOnly) { 'verify' } else { 'backup' }))
    Write-Log -Message ("Lista: {0} ({1} repositorios). Destino: {2}" -f $listPath, $entries.Count, $Destination)

    $listResults = @()
    $i = 0
    foreach ($entry in $entries) {
        $i++
        Write-Log -Message ("===== [{0}/{1}] {2} =====" -f $i, $entries.Count, $entry.Repository)
        $childArgs = @{
            Repository = $entry.Repository
            Destination = $Destination
            RetryCount = $RetryCount
            RetryDelaySeconds = $RetryDelaySeconds
        }
        $entryProvider = if ($entry.Provider) { $entry.Provider } else { $Provider }
        if ($entryProvider -and $entryProvider -ne 'Auto') { $childArgs.Provider = $entryProvider }
        $entryServer = if ($entry.ServerUrl) { $entry.ServerUrl } else { $ServerUrl }
        if ($entryServer) { $childArgs.ServerUrl = $entryServer }
        if ($SkipGitMirror) { $childArgs.SkipGitMirror = $true }
        if ($VerifyOnly) { $childArgs.VerifyOnly = $true }

        $entryStarted = Get-Date
        $message = ''
        $global:LASTEXITCODE = $null
        try {
            # Cada repositorio corre con el mismo script, aislado: si uno falla, sigue el siguiente.
            & $PSCommandPath @childArgs
            $code = if ($null -eq $LASTEXITCODE) { 0 } else { [int]$LASTEXITCODE }
        }
        catch {
            $code = 1
            $message = $_.Exception.Message
            Write-Log -Level ERROR -Message ("{0}: {1}" -f $entry.Repository, $message)
        }
        $status = switch ($code) { 0 { 'OK' } 2 { 'VERIFY_FAILED' } default { 'FAILED' } }
        $listResults += [PSCustomObject]@{
            Repository = $entry.Repository
            Provider = $entryProvider
            ExitCode = $code
            Status = $status
            Message = $message
            StartedAt = $entryStarted.ToString('o')
            FinishedAt = (Get-Date).ToString('o')
        }
    }

    $failed = @($listResults | Where-Object { $_.Status -eq 'FAILED' })
    $verifyFailed = @($listResults | Where-Object { $_.Status -eq 'VERIFY_FAILED' })
    $listExit = if ($failed.Count -gt 0) { 1 } elseif ($verifyFailed.Count -gt 0) { 2 } else { 0 }

    $listReport = [PSCustomObject]@{
        List = $listPath
        Destination = $Destination
        Mode = $(if ($VerifyOnly) { 'VerifyOnly' } else { 'Backup' })
        StartedAt = $listStarted.ToString('o')
        FinishedAt = (Get-Date).ToString('o')
        Total = $listResults.Count
        Ok = @($listResults | Where-Object { $_.Status -eq 'OK' }).Count
        Failed = $failed.Count
        VerifyFailed = $verifyFailed.Count
        ExitCode = $listExit
        Repositories = $listResults
    }
    $listReportPath = Join-Path $listReportDir ("list_{0}.json" -f $stamp)
    $listReport | ConvertTo-Json -Depth 6 | Set-Content -LiteralPath $listReportPath -Encoding UTF8

    Write-Log -Message '===== Resumen de la lista ====='
    foreach ($result in $listResults) {
        $level = switch ($result.Status) { 'OK' { 'SUCCESS' } default { 'ERROR' } }
        Write-Log -Level $level -Message ("{0}  {1} (código {2})" -f $result.Status.PadRight(13), $result.Repository, $result.ExitCode)
    }
    Write-Log -Message ("Total: {0}; correctos: {1}; con errores: {2}; verificación con errores: {3}. Reporte: {4}" -f $listReport.Total, $listReport.Ok, $listReport.Failed, $listReport.VerifyFailed, $listReportPath)
    exit $listExit
}

# -----------------------------------------------------------------------------
# 1. IDENTIFICAR REPOSITORIO Y PREPARAR CARPETAS
# -----------------------------------------------------------------------------
$ProvidersScript = Join-Path $PSScriptRoot 'BackupProviders.ps1'
if (-not (Test-Path -LiteralPath $ProvidersScript -PathType Leaf)) {
    throw "No se encontró BackupProviders.ps1 junto al script: $ProvidersScript"
}
. $ProvidersScript

# -VerifyOnly trabaja sin red: no consulta la plataforma para detectarla.
$script:Source = Resolve-BackupSource -Repository $Repository -Owner $Owner -Repo $Repo -Provider $Provider -ServerUrl $ServerUrl -Offline:$VerifyOnly -BackupRoot $Destination
$Owner = $script:Source.Namespace
$Repo = $script:Source.Name

if ($script:Source.Provider -eq 'Git' -and -not $VerifyOnly) {
    # Un repositorio Git genérico solo tiene mirror y bundle.
    if ($SkipGitMirror) { throw 'Con un repositorio Git genérico no hay releases: -SkipGitMirror dejaría el backup vacío.' }
    if (-not (Get-Command git -ErrorAction SilentlyContinue)) { throw 'Para un repositorio Git genérico hace falta Git instalado.' }
}

$BaseDir = Join-Path $Destination $Repo
$ReleaseDir = Join-Path $BaseDir 'releases'
$LogDir = Join-Path $BaseDir 'logs'
$MetadataDir = Join-Path $BaseDir 'metadata'
$MirrorDir = Join-Path $Destination "$Repo-git-mirror.git"
$ManifestPath = Join-Path $BaseDir 'SHA256-MANIFEST.csv'
$BundlePath = Join-Path $BaseDir "$Repo.bundle"
$BundleReportPath = Join-Path $MetadataDir 'git-bundle-report.json'
$BundleScript = Join-Path $PSScriptRoot 'New-GitBundle.ps1'
$script:LogFile = Join-Path $LogDir ("backup_{0}.log" -f (Get-Date -Format 'yyyyMMdd_HHmmss'))
$script:RetryCount = $RetryCount
$script:RetryDelaySeconds = $RetryDelaySeconds
$script:Headers = $script:Source.Headers

New-Item -ItemType Directory -Force -Path $ReleaseDir, $LogDir, $MetadataDir | Out-Null

Write-Log -Message ("Inicio. Repositorio: {0} ({1})" -f $script:Source.FullPath, $(if ($script:Source.ProviderName) { "$($script:Source.ProviderName), $($script:Source.Server)" } else { $script:Source.Server }))
Write-Log -Message "Destino: $BaseDir"

# Read previous manifest to validate files when the platform does not publish a digest.
$PreviousManifest = @{}
if (Test-Path -LiteralPath $ManifestPath) {
    try {
        Import-Csv -LiteralPath $ManifestPath | ForEach-Object {
            if ($_.File -and $_.SHA256) { $PreviousManifest[$_.File] = $_ }
        }
    }
    catch { Write-Log -Level WARN -Message "No se pudo leer el manifiesto anterior: $($_.Exception.Message)" }
}

# -----------------------------------------------------------------------------
# 2. MODO VERIFICACIÓN LOCAL
# -----------------------------------------------------------------------------
if ($VerifyOnly) {
    if (-not (Test-Path -LiteralPath $ManifestPath)) {
        Write-Log -Level ERROR -Message 'No existe SHA256-MANIFEST.csv. No hay backup que verificar.'
        exit 2
    }

    $manifest = Import-Csv -LiteralPath $ManifestPath
    $checked = 0
    $bad = 0

    foreach ($entry in $manifest) {
        $path = Join-Path $BaseDir $entry.File
        $checked++
        if (-not (Test-Path -LiteralPath $path -PathType Leaf)) {
            $bad++
            Write-Log -Level ERROR -Message "Falta archivo: $($entry.File)"
            continue
        }

        $item = Get-Item -LiteralPath $path
        $hash = Get-Sha256 -Path $path
        if (($entry.Size -and [long]$entry.Size -ne $item.Length) -or ($entry.SHA256 -and $entry.SHA256.ToLowerInvariant() -ne $hash)) {
            $bad++
            Write-Log -Level ERROR -Message "Integridad incorrecta: $($entry.File)"
        }
        else {
            Write-Log -Level SUCCESS -Message "OK: $($entry.File)"
        }
    }

    if (Test-Path -LiteralPath $BundlePath -PathType Leaf) {
        if (-not (Get-Command git -ErrorAction SilentlyContinue)) {
            $bad++
            Write-Log -Level ERROR -Message 'No se puede verificar el Git bundle: Git no está instalado.'
        }
        else {
            $bundleCheck = Test-GitBundleFile -Path $BundlePath
            if ($bundleCheck.ExitCode -ne 0) {
                $bad++
                Write-Log -Level ERROR -Message ("Git bundle inválido: {0}" -f $bundleCheck.Output)
            }
            else {
                Write-Log -Level SUCCESS -Message "Git bundle: verify, restauración de prueba y fsck correctos ($Repo.bundle)."
            }
        }
    }

    Write-Log -Message "Verificación terminada. Revisados: $checked; con errores: $bad."
    if ($bad -gt 0) { exit 2 }
    exit 0
}

# -----------------------------------------------------------------------------
# 2b. LA CARPETA NO DEBE SER DE OTRO REPOSITORIO
# -----------------------------------------------------------------------------
# La carpeta se llama como el repositorio: dos repos con el mismo nombre (de otro
# dueño u otra plataforma) se mezclarían. Los reportes anteriores a esta versión
# no guardan Server, y entonces eran de github.com.
$previousReportPath = Join-Path $MetadataDir 'backup-report.json'
if (Test-Path -LiteralPath $previousReportPath) {
    try { $previousReport = Get-Content -LiteralPath $previousReportPath -Raw -Encoding UTF8 | ConvertFrom-Json } catch { $previousReport = $null }
    if ($previousReport -and $previousReport.Repository) {
        $previousServer = if ($previousReport.Server) { [string]$previousReport.Server } else { 'https://github.com' }
        $sameRepo = ([string]$previousReport.Repository -eq $script:Source.FullPath) -and ($previousServer.TrimEnd('/') -eq $script:Source.Server.TrimEnd('/'))
        if (-not $sameRepo) {
            Write-Log -Level ERROR -Message ("La carpeta {0} ya tiene el backup de {1} ({2}). Usá otra carpeta de destino para {3} ({4})." -f $BaseDir, $previousReport.Repository, $previousServer, $script:Source.FullPath, $script:Source.Server)
            exit 1
        }
    }
}

# -----------------------------------------------------------------------------
# 3. CONSULTAR RELEASES CON RETRY
# -----------------------------------------------------------------------------
try {
    $AllReleases = @(Get-SourceReleases -Source $script:Source)
}
catch {
    Write-Log -Level ERROR -Message "No se pudieron consultar los releases: $($_.Exception.Message)"
    exit 1
}
if ($script:Source.Provider -eq 'Git') {
    Write-Log -Message 'Repositorio Git genérico: no tiene releases; se respaldan el Git mirror y el bundle.'
}
else {
    Write-Log -Level SUCCESS -Message "Releases encontrados: $($AllReleases.Count)"
}

# Save fresh release index atomically.
$indexPath = Join-Path $BaseDir 'releases-index.json'
$indexTemp = "$indexPath.partial"
# -InputObject keeps an empty release list as "[]"; piping an empty array
# would write nothing and leave no file to promote.
ConvertTo-Json -InputObject @($AllReleases | ForEach-Object { $_.Raw }) -Depth 40 | Set-Content -LiteralPath $indexTemp -Encoding UTF8
Move-Item -LiteralPath $indexTemp -Destination $indexPath -Force | Out-Null

# -----------------------------------------------------------------------------
# 4. DESCARGAR ASSETS Y ARCHIVOS FUENTE
# -----------------------------------------------------------------------------
$index = 0
foreach ($release in $AllReleases) {
    $index++
    $tag = $release.TagName
    $safeTag = $tag -replace '[\\/:*?"<>|]', '_'
    $date = ([datetime]$release.FolderDate).ToString('yyyy-MM-dd')
    $folder = Join-Path $ReleaseDir ("{0}_{1}" -f $date, $safeTag)
    $assetsFolder = Join-Path $folder 'assets'
    New-Item -ItemType Directory -Force -Path $assetsFolder | Out-Null

    Write-Log -Message "Release [$index/$($AllReleases.Count)]: $tag"

    foreach ($asset in @($release.Assets)) {
        if (-not $asset.Url -or $asset.Url -notmatch '^https?://') {
            Write-Log -Level WARN -Message "Asset sin URL http(s) de descarga, se omite: $tag/$($asset.Name)"
            continue
        }
        $path = Join-Path $assetsFolder $asset.Name
        $relative = $path.Substring($BaseDir.Length + 1)
        $previousDigest = if ($PreviousManifest.ContainsKey($relative)) { $PreviousManifest[$relative].SHA256 } else { $null }
        Invoke-VerifiedDownload -Url $asset.Url -Path $path -Operation "Asset $tag/$($asset.Name)" -ExpectedSize $asset.Size -ExpectedDigest $asset.Digest -PreviousDigest $previousDigest -Optional:([bool]$asset.Optional)
    }

    foreach ($archive in @($release.Sources)) {
        if (-not $archive.Url -or $archive.Url -notmatch '^https?://') {
            Write-Log -Level WARN -Message "Archivo fuente sin URL http(s), se omite: $tag/$($archive.FileName)"
            continue
        }
        $sourcePath = Join-Path $folder $archive.FileName
        $relativeSource = $sourcePath.Substring($BaseDir.Length + 1)
        $label = 'Source ' + ($archive.FileName -replace '^source-code\.', '').ToUpperInvariant()
        Invoke-VerifiedDownload -Url $archive.Url -Path $sourcePath -Operation "$label $tag" -PreviousDigest $(if ($PreviousManifest.ContainsKey($relativeSource)) { $PreviousManifest[$relativeSource].SHA256 } else { $null })
    }

    $releaseInfo = Join-Path $folder 'release-info.json'
    $releaseTemp = "$releaseInfo.partial"
    $release.Raw | ConvertTo-Json -Depth 40 | Set-Content -LiteralPath $releaseTemp -Encoding UTF8
    Move-Item -LiteralPath $releaseTemp -Destination $releaseInfo -Force | Out-Null
}

# -----------------------------------------------------------------------------
# 5. GIT MIRROR (con registro de fallos)
# -----------------------------------------------------------------------------
if (-not $SkipGitMirror) {
    if (-not (Get-Command git -ErrorAction SilentlyContinue)) {
        Write-Log -Level WARN -Message 'Git no está instalado. Se omiten el Git Mirror y el Git bundle.'
    }
    else {
        $mirrorUpdated = $false
        Write-Log -Message 'Actualizando Git Mirror.'
        try {
            if (Test-Path -LiteralPath $MirrorDir) {
                # Un mirror con el mismo nombre de carpeta puede ser de otro repositorio.
                $origin = Invoke-GitCapture -Arguments @('-C', $MirrorDir, 'config', '--get', 'remote.origin.url')
                $normalize = { param($u) ([string]$u).Trim().TrimEnd('/') -replace '\.git$', '' }
                if ($origin.ExitCode -eq 0 -and ((& $normalize $origin.Output) -ne (& $normalize $script:Source.CloneUrl))) {
                    throw ("El mirror {0} es de {1}, no de {2}. Usá otra carpeta de destino." -f $MirrorDir, $origin.Output.Trim(), $script:Source.CloneUrl)
                }
            }
            Invoke-WithRetry -Operation 'Git Mirror' -Action {
                # Invoke-GitCapture keeps git's stderr progress from becoming a
                # terminating error when output is redirected (Windows PowerShell 5.1).
                $gitArgs = if (Test-Path -LiteralPath $MirrorDir) {
                    @('-C', $MirrorDir, 'remote', 'update', '--prune')
                }
                else {
                    @('clone', '--mirror', $script:Source.CloneUrl, $MirrorDir)
                }
                $gitResult = Invoke-GitCapture -Arguments $gitArgs
                if ($gitResult.ExitCode -ne 0) { throw "Git terminó con código $($gitResult.ExitCode). $($gitResult.Output)" }
            } | Out-Null
            Write-Log -Level SUCCESS -Message 'Git Mirror actualizado.'
            $mirrorUpdated = $true
        }
        catch {
            $script:Failures.Add([PSCustomObject]@{ Operation = 'Git Mirror'; File = $MirrorDir; Error = $_.Exception.Message })
            Write-Log -Level ERROR -Message "Git Mirror falló: $($_.Exception.Message)"
        }

        # ---------------------------------------------------------------------
        # 5b. GIT BUNDLE (solo con un mirror actualizado en esta ejecución)
        # ---------------------------------------------------------------------
        if ($mirrorUpdated) {
            Write-Log -Message 'Generando Git bundle.'
            try {
                if (-not (Test-Path -LiteralPath $BundleScript -PathType Leaf)) {
                    throw "No se encontró el generador de bundle: $BundleScript"
                }

                & $BundleScript -Repository $script:Source.FullPath -MirrorPath $MirrorDir -BundlePath $BundlePath -ReportPath $BundleReportPath | Out-Null

                $bundleReport = Get-Content -LiteralPath $BundleReportPath -Raw -Encoding UTF8 | ConvertFrom-Json
                switch ($bundleReport.Status) {
                    'CREATED_VERIFIED' {
                        Write-Log -Level SUCCESS -Message ("Git bundle creado, verificado y restaurado en prueba: {0} ({1} referencias)." -f $BundlePath, $bundleReport.ReferenceCount)
                        Add-Result -File $BundlePath -Status 'BUNDLE_VERIFIED' -LocalSHA256 $bundleReport.SHA256 -RemoteSHA256 '' -Message 'Git bundle verificado con git bundle verify y restauración de prueba.'
                    }
                    'SKIPPED_EMPTY' {
                        Write-Log -Level WARN -Message 'El repositorio no tiene historial Git; no se generó bundle.'
                    }
                    default {
                        throw "Estado inesperado del bundle: $($bundleReport.Status)"
                    }
                }
            }
            catch {
                $script:Failures.Add([PSCustomObject]@{ Operation = 'Git Bundle'; File = $BundlePath; Error = $_.Exception.Message })
                Write-Log -Level ERROR -Message "Git bundle falló (se conserva el bundle anterior, si existía): $($_.Exception.Message)"
            }
        }
        else {
            Write-Log -Level WARN -Message 'No se regenera el Git bundle porque el mirror no se actualizó.'
        }
    }
}
else {
    Write-Log -Message 'Git Mirror omitido (-SkipGitMirror); tampoco se regenera el Git bundle.'
}

# -----------------------------------------------------------------------------
# 6. MANIFIESTO SHA256 (solo archivos finales; excluye logs y manifiesto)
# -----------------------------------------------------------------------------
Write-Log -Message 'Generando manifiesto SHA256.'
$manifestRows = @()
$resultByPath = @{}
foreach ($result in $script:Results) {
    $resultByPath[$result.File] = $result
}
$filesToManifest = @(Get-ChildItem -LiteralPath $ReleaseDir -File -Recurse)
if (Test-Path -LiteralPath $BundlePath -PathType Leaf) {
    $filesToManifest += Get-Item -LiteralPath $BundlePath
}
elseif ($PreviousManifest.ContainsKey("$Repo.bundle")) {
    $script:Failures.Add([PSCustomObject]@{ Operation = 'Git Bundle'; File = $BundlePath; Error = 'El bundle registrado en el manifiesto anterior ya no existe.' })
    Write-Log -Level ERROR -Message 'Falta el Git bundle registrado en el manifiesto anterior.'
}
$filesToManifest | ForEach-Object {
    $hash = Get-Sha256 -Path $_.FullName
    $relative = $_.FullName.Substring($BaseDir.Length + 1)
    $priorResult = $null
    $priorManifest = $null
    if ($resultByPath.ContainsKey($_.FullName)) { $priorResult = $resultByPath[$_.FullName] }
    if ($PreviousManifest.ContainsKey($relative)) { $priorManifest = $PreviousManifest[$relative] }

    # If a download failed, retain the last known-good expected hash from the
    # previous manifest. This lets VerifyOnly detect the damaged local file.
    $expectedHash = $hash
    if (-not $priorResult -and $priorManifest -and $priorManifest.SHA256) {
        $expectedHash = $priorManifest.SHA256
    }

    $remoteHash = if ($priorResult -and $priorResult.RemoteSHA256) { $priorResult.RemoteSHA256 } elseif ($priorManifest) { $priorManifest.RemoteSHA256 } else { '' }
    $verification = if ($remoteHash) { $script:Source.ProviderName } elseif ($priorResult) { 'Local' } elseif ($priorManifest -and $priorManifest.Verified) { $priorManifest.Verified } else { 'Unverified' }

    $manifestRows += [PSCustomObject]@{
        File         = $relative
        Size         = $_.Length
        SHA256       = $expectedHash
        ActualSHA256 = $hash
        RemoteSHA256 = $remoteHash
        Verified     = $verification
        LastChecked  = (Get-Date).ToString('o')
    }
}

# Keep the missing bundle's last known row so -VerifyOnly keeps reporting it.
if (-not (Test-Path -LiteralPath $BundlePath -PathType Leaf) -and $PreviousManifest.ContainsKey("$Repo.bundle")) {
    $manifestRows += $PreviousManifest["$Repo.bundle"]
}

$manifestTemp = "$ManifestPath.partial"
$manifestRows | Export-Csv -LiteralPath $manifestTemp -NoTypeInformation -Encoding UTF8
Move-Item -LiteralPath $manifestTemp -Destination $ManifestPath -Force | Out-Null

# -----------------------------------------------------------------------------
# 7. REPORTE Y RESUMEN
# -----------------------------------------------------------------------------
$report = [PSCustomObject]@{
    Repository = $script:Source.FullPath
    Provider = $script:Source.Provider
    Server = $script:Source.Server
    StartedAt = $script:StartedAt.ToString('o')
    FinishedAt = (Get-Date).ToString('o')
    Releases = $AllReleases.Count
    Files = $manifestRows.Count
    Failures = $script:Failures.Count
    Results = $script:Results.ToArray()
    Errors = $script:Failures.ToArray()
}
$reportPath = Join-Path $MetadataDir 'backup-report.json'
$report | ConvertTo-Json -Depth 10 | Set-Content -LiteralPath $reportPath -Encoding UTF8

$totalSize = (Get-ChildItem -LiteralPath $ReleaseDir -File -Recurse | Measure-Object -Property Length -Sum).Sum
Write-Log -Message "Finalizado. Releases: $($AllReleases.Count); archivos: $($manifestRows.Count); tamaño: $([math]::Round($totalSize / 1GB, 2)) GB; errores: $($script:Failures.Count)."
Write-Log -Message "Manifiesto: $ManifestPath"
Write-Log -Message "Reporte: $reportPath"
Write-Log -Message "Log: $script:LogFile"

if ($script:Failures.Count -gt 0) {
    Write-Log -Level WARN -Message 'El backup terminó con errores. Revisá backup-report.json y el log.'
    exit 1
}

Write-Log -Level SUCCESS -Message 'BACKUP COMPLETADO SIN ERRORES.'
exit 0
