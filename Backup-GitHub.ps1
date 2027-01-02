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
    # Archivo .txt con las URLs de -RepositoryList que se procesan en esta ejecución, en ese orden.
    [string]$RepositorySelection,
    # Muestra el último release y el último commit de cada repositorio, y termina. No descarga ni escribe nada.
    [switch]$Preview,
    # Compara lo que está publicado ahora con lo ya descargado. No descarga ni escribe en la carpeta del backup.
    [switch]$Compare,
    # Crea una carpeta nueva DDMMYYYYHHMMSSmmm dentro del destino para esta copia.
    [switch]$Snapshot,
    # Baja varios archivos de releases a la vez. Solo con GitHub; los controles de cada archivo son los mismos.
    [switch]$FastDownload,
    # Cuántos a la vez, con -FastDownload.
    [ValidateRange(2, 16)][int]$ParallelDownloads = 4,
    # Empieza por lo más reciente: el repositorio de la lista con el release o el commit más nuevo
    # y, en cada uno, el release más nuevo. Con -RepositorySelection manda el orden de ese archivo.
    [switch]$NewestFirst,
    # Guarda Git (mirror y bundle) antes de bajar los releases, en lugar de después.
    [switch]$GitFirst,
    [ValidateRange(1, 10)][int]$RetryCount = 5,
    [ValidateRange(1, 60)][int]$RetryDelaySeconds = 3
)

$ErrorActionPreference = 'Stop'
# The progress bar of Invoke-WebRequest slows downloads heavily in Windows
# PowerShell 5.1 and floods redirected output; the log already reports progress.
$ProgressPreference = 'SilentlyContinue'
# Sin esto, un servidor que deja de responder cuelga el backup para siempre.
# TimeoutSec cubre la espera de la respuesta, no la duración de la descarga. El corte
# a mitad del archivo lo detecta Windows PowerShell 5.1 solo (300 s); PowerShell 7.4
# o posterior necesita OperationTimeoutSeconds.
$script:NetworkTimeout = 300
$script:WebLimits = @{ TimeoutSec = $script:NetworkTimeout }
if ((Get-Command Invoke-WebRequest).Parameters.ContainsKey('OperationTimeoutSeconds')) { $script:WebLimits.OperationTimeoutSeconds = $script:NetworkTimeout }
# El límite de GitHub sin token se renueva cada hora: se espera lo que pida el servidor hasta este tope.
$script:MaxServerWait = 3900
$script:StartedAt = Get-Date
$script:Failures = New-Object System.Collections.Generic.List[object]
$script:Results = New-Object System.Collections.Generic.List[object]

function Hide-UrlCredential([string]$Text, [switch]$IsUrl) {
    # Tapa el usuario, la contraseña o el token que vengan dentro de una URL (https://TOKEN@servidor/...).
    # Con -IsUrl el texto es una URL entera: también si le falta el https://.
    if ($IsUrl -and $Text -notmatch '://') { return ($Text -replace '^\s*(?!git@)[^/\s]*@', '(oculto)@') }
    return ($Text -replace '(?i)(://)(?!git@)[^/\s"''<>]*@', '$1(oculto)@')
}

function Write-Log {
    param(
        [Parameter(Mandatory=$true)][string]$Message,
        [ValidateSet('INFO','WARN','ERROR','SUCCESS','DEBUG')][string]$Level = 'INFO'
    )

    $line = "{0} [{1}] {2}" -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $Level, (Hide-UrlCredential $Message)
    if ($script:LogFile) {
        # Un antivirus o un visor puede tener el log tomado un instante: no poder
        # escribir una línea no debe cortar el backup.
        for ($try = 1; $try -le 3; $try++) {
            try { Add-Content -LiteralPath $script:LogFile -Value $line -Encoding UTF8; break }
            catch { if ($try -eq 3) { Write-Host "No se pudo escribir en el log: $($_.Exception.Message)" -ForegroundColor Yellow } else { Start-Sleep -Milliseconds 100 } }
        }
    }

    switch ($Level) {
        'ERROR'   { Write-Host $line -ForegroundColor Red }
        'WARN'    { Write-Host $line -ForegroundColor Yellow }
        'SUCCESS' { Write-Host $line -ForegroundColor Green }
        'DEBUG'   { Write-Host $line -ForegroundColor DarkGray }
        default   { Write-Host $line }
    }
}

function Move-FileAtomic {
    # Move-Item -Force borra el destino y después mueve: un corte en el medio deja
    # sin archivo. Replace lo hace en un solo paso. Algunos NAS no lo admiten: ahí
    # se usa Move-Item, como antes.
    param([Parameter(Mandatory=$true)][string]$Source, [Parameter(Mandatory=$true)][string]$Destination)
    if (Test-Path -LiteralPath $Destination -PathType Leaf) {
        try { [IO.File]::Replace($Source, $Destination, [NullString]::Value); return } catch {}
    }
    Move-Item -LiteralPath $Source -Destination $Destination -Force | Out-Null
}

function Save-JsonFile {
    # Primero a un temporal: un corte no deja el archivo a medio escribir.
    param([Parameter(Mandatory=$true)]$Object, [Parameter(Mandatory=$true)][string]$Path, [int]$Depth = 10)
    ConvertTo-Json -InputObject $Object -Depth $Depth | Set-Content -LiteralPath "$Path.partial" -Encoding UTF8
    Move-FileAtomic -Source "$Path.partial" -Destination $Path
}

function Set-LastItem {
    # En qué está el backup. Queda en run-state.json por si el proceso muere sin aviso.
    param([string]$Item)
    $script:LastItem = $Item
    if (-not $script:RunState) { return }
    $script:RunState.LastItem = $Item
    $script:RunState.UpdatedAt = (Get-Date).ToString('o')
    try { Save-JsonFile -Object $script:RunState -Path $RunStatePath } catch {}
}

function Start-RunState {
    # Cierra el log de una ejecución anterior que murió sin poder hacerlo (corte de
    # luz, taskkill) y deja registrada la actual.
    if (Test-Path -LiteralPath $RunStatePath) {
        try { $previous = Get-Content -LiteralPath $RunStatePath -Raw -Encoding UTF8 | ConvertFrom-Json } catch { $previous = $null }
        if ($previous -and $previous.Status -eq 'RUNNING') {
            Write-Log -Level WARN -Message "La ejecución anterior se cortó sin cerrar. Último ítem: $($previous.LastItem)."
            $oldLog = Join-Path $LogDir ([string]$previous.Log)
            if ($previous.Log -and (Test-Path -LiteralPath $oldLog -PathType Leaf)) {
                try { Add-Content -LiteralPath $oldLog -Encoding UTF8 -Value ("{0} [WARN] FIN. Código: ninguno; motivo: el proceso se cortó sin aviso (línea agregada por la ejecución siguiente); último ítem: {1}; última actividad: {2}." -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $previous.LastItem, ([datetime]$previous.UpdatedAt).ToString('yyyy-MM-dd HH:mm:ss')) } catch {}
            }
        }
    }
    $script:RunState = [PSCustomObject]@{
        Repository = $script:Source.FullPath; Server = $script:Source.Server; Status = 'RUNNING'
        StartedAt = $script:StartedAt.ToString('o'); UpdatedAt = (Get-Date).ToString('o'); FinishedAt = $null
        ExitCode = $null; Reason = $null; LastItem = $null; ProcessId = $PID; Log = (Split-Path -Leaf $script:LogFile)
    }
    Set-LastItem 'inicio'
}

function Exit-Backup {
    param([int]$Code, [string]$Reason)
    $script:ExitCode = $Code
    $script:ExitReason = $Reason
    exit $Code
}

function Write-RunClosure {
    # Última línea del log, pase lo que pase. Se llama desde finally: también con Ctrl+C.
    if (-not $script:LogFile) { return }
    $code = if ($null -ne $script:ExitCode) { $script:ExitCode } else { 'ninguno' }
    $reason = if ($script:ExitReason) { $script:ExitReason } else { 'interrumpido (Ctrl+C o cierre de la consola)' }
    $item = if ($script:LastItem) { $script:LastItem } else { 'ninguno' }
    try { Write-Log -Message ('FIN. Código: {0}; motivo: {1}; último ítem: {2}; duración: {3:hh\:mm\:ss}.' -f $code, $reason, $item, ((Get-Date) - $script:StartedAt)) } catch {}
    if ($script:RunState) {
        $script:RunState.Status = if ($null -eq $script:ExitCode) { 'INTERRUPTED' } elseif ($script:ExitCode -eq 0) { 'COMPLETED' } else { 'FAILED' }
        $script:RunState.FinishedAt = (Get-Date).ToString('o')
        $script:RunState.ExitCode = $script:ExitCode
        $script:RunState.Reason = $reason
        try { Save-JsonFile -Object $script:RunState -Path $RunStatePath } catch {}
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

function Get-ResponseHeader {
    # Windows PowerShell 5.1 y PowerShell 7 exponen los encabezados con tipos distintos.
    param([System.Exception]$Exception, [Parameter(Mandatory=$true)][string]$Name)
    try {
        $headers = $Exception.Response.Headers
        if ($headers -is [System.Collections.Specialized.NameValueCollection]) { return $headers[$Name] }
        $values = $null
        if ($headers -and $headers.TryGetValues($Name, [ref]$values)) { return [string]@($values)[0] }
    } catch {}
    return $null
}

function Get-RetryAfterSeconds {
    # Segundos que pide esperar el servidor, o $null si no lo indica.
    param([System.Exception]$Exception)
    try {
        $value = Get-ResponseHeader -Exception $Exception -Name 'Retry-After'
        if ($value) {
            $seconds = 0
            if ([int]::TryParse([string]$value, [ref]$seconds)) { return [Math]::Max(1, $seconds) }
            $retryDate = [DateTimeOffset]::MinValue
            if ([DateTimeOffset]::TryParse([string]$value, [ref]$retryDate)) {
                return [Math]::Max(1, [int][Math]::Ceiling(($retryDate.LocalDateTime - (Get-Date)).TotalSeconds))
            }
        }
        # GitHub manda X-RateLimit-Reset en todas las respuestas: solo importa si no quedan pedidos.
        $reset = Get-ResponseHeader -Exception $Exception -Name 'X-RateLimit-Reset'
        if ($reset -and (Get-ResponseHeader -Exception $Exception -Name 'X-RateLimit-Remaining') -eq '0') {
            $resetEpoch = [long]0
            if ([long]::TryParse([string]$reset, [ref]$resetEpoch)) {
                $resetAt = [DateTimeOffset]::FromUnixTimeSeconds($resetEpoch).LocalDateTime
                return [Math]::Max(1, [int][Math]::Ceiling(($resetAt - (Get-Date)).TotalSeconds))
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
            $isRateLimit = $status -eq 429
            if ($status -eq 403) {
                # El texto del servidor llega en ErrorDetails. GitHub avisa así su límite temporal, a veces sin encabezados.
                $isRateLimit = ("$($_.Exception.Message) $($_.ErrorDetails.Message)" -match 'rate limit')
                if ((Get-ResponseHeader -Exception $_.Exception -Name 'X-RateLimit-Remaining') -eq '0' -or (Get-ResponseHeader -Exception $_.Exception -Name 'Retry-After')) { $isRateLimit = $true }
            }
            $nonRetryable = ($status -in @(400, 401, 404, 422)) -or ($status -eq 403 -and -not $isRateLimit)
            if ($nonRetryable -or $attempt -ge $script:RetryCount) {
                throw
            }

            $wait = Get-RetryAfterSeconds -Exception $_.Exception
            # Si no dice cuánto, GitHub pide esperar por lo menos un minuto.
            if (-not $wait -and $status -eq 403) { $wait = 60 }
            if ($wait -gt $script:MaxServerWait) {
                throw ("El servidor pide esperar {0} minutos, más que el máximo ({1}). Repetí el backup más tarde: sigue donde quedó. {2}" -f [Math]::Ceiling($wait / 60), [Math]::Ceiling($script:MaxServerWait / 60), $_.Exception.Message)
            }
            if ($wait) { $wait += (Get-Random -Minimum 1 -Maximum 6) }
            else {
                $wait = [Math]::Min(60, $script:RetryDelaySeconds * [Math]::Pow(2, ($attempt - 1)))
                $wait += (Get-Random -Minimum 0 -Maximum 3)
            }

            if ($isRateLimit -and $wait -ge 60) {
                # La ventana lee esta línea para mostrar hasta qué hora espera.
                Write-Log -Level WARN -Message ("LÍMITE DE CONSULTAS: {0} no acepta más por ahora. Espera hasta las {1} y sigue solo. ({2}, intento {3}/{4})" -f $(if ($script:Source.ProviderName) { $script:Source.ProviderName } else { 'el servidor' }), (Get-Date).AddSeconds($wait + 59).ToString('HH\:mm'), $Operation, $attempt, $script:RetryCount)
            }
            else { Write-Log -Level WARN -Message ("{0}: intento {1}/{2} falló{3}. Reintentando en {4}s. {5}" -f $Operation, $attempt, $script:RetryCount, $(if ($status) { " (HTTP $status)" } else { '' }), $wait, $_.Exception.Message) }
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
    # Git corta si pasa ese tiempo sin recibir nada; se respeta lo que ya tenga configurado el usuario.
    if (-not $env:GIT_HTTP_LOW_SPEED_LIMIT) { $env:GIT_HTTP_LOW_SPEED_LIMIT = '1' }
    if (-not $env:GIT_HTTP_LOW_SPEED_TIME) { $env:GIT_HTTP_LOW_SPEED_TIME = [string]$script:NetworkTimeout }
    # Git escribe los nombres de ramas y tags en UTF-8; la consola de Windows usa
    # otra página de códigos. Se cambia solo durante la llamada (sin BOM).
    $previousEncoding = $null
    try { $previousEncoding = [Console]::OutputEncoding; [Console]::OutputEncoding = New-Object System.Text.UTF8Encoding($false) } catch { }
    try {
        $raw = @(& git @Arguments 2>&1)
        $code = $LASTEXITCODE
    }
    finally {
        if ($previousEncoding) { try { [Console]::OutputEncoding = $previousEncoding } catch { } }
        if ($null -eq $previousPrompt) { Remove-Item Env:GIT_TERMINAL_PROMPT -ErrorAction SilentlyContinue } else { $env:GIT_TERMINAL_PROMPT = $previousPrompt }
    }
    return [PSCustomObject]@{
        ExitCode = $code
        Output   = (@($raw | ForEach-Object { [string]$_ }) -join ' ')
        Lines    = @($raw | Where-Object { $_ -isnot [System.Management.Automation.ErrorRecord] } | ForEach-Object { [string]$_ })
    }
}

# -----------------------------------------------------------------------------
# HISTORIA CONSERVADA
# Cuando el servidor reescribe o borra una rama o un tag (force push), la versión
# anterior se guarda en el mismo mirror como refs/respaldo/<tipo>/<nombre>/<oid12>
# y entra en el mismo bundle. "Lo anterior" sale de dos lados: el bundle ya
# guardado y el mirror tal como estaba antes de actualizarlo.
# -----------------------------------------------------------------------------
$script:ArchivePrefix = 'refs/respaldo/'
$script:PendingPrefix = 'refs/respaldo/_pendiente/'
# Se agrega a Server en backup-report.json. Las versiones del script que no saben
# conservar la historia ven "otro servidor" y se niegan a tocar la carpeta.
$script:FormatMark = ' [formato 2: actualizá el script]'
$script:HistoryRewrites = New-Object System.Collections.Generic.List[object]
$script:OtherRefsKept = 0

function Invoke-MirrorGit {
    # Comando de git sobre el mirror. Falla cerrado: cualquier error corta el paso,
    # nunca se confunde con "no había nada". La limpieza automática (gc) queda
    # apagada acá porque puede borrar un commit reemplazado en la misma actualización.
    param([Parameter(Mandatory=$true)][string[]]$Arguments, [string]$Operation = 'Git')
    $result = Invoke-GitCapture -Arguments (@('-C', $MirrorDir, '-c', 'core.longpaths=true', '-c', 'gc.auto=0', '-c', 'maintenance.auto=false') + $Arguments)
    if ($result.ExitCode -ne 0) { throw ("{0}: git terminó con código {1}. {2}" -f $Operation, $result.ExitCode, $result.Output) }
    return $result
}

function Assert-GitVersion {
    # El refspec negativo que protege lo conservado existe desde Git 2.29.
    $version = (Invoke-GitCapture -Arguments @('--version')).Output
    if ($version -notmatch '(\d+)\.(\d+)') { throw "No se pudo leer la versión de Git: $version" }
    if (([int]$Matches[1] -lt 2) -or ([int]$Matches[1] -eq 2 -and [int]$Matches[2] -lt 29)) {
        throw "Hace falta Git 2.29 o posterior y hay '$version'. Actualizalo desde https://git-scm.com. No se tocaron el mirror ni el bundle."
    }
}

function ConvertTo-RefMap {
    # Líneas "oid refname" -> diccionario nombre => oid, que distingue mayúsculas.
    param([string[]]$Lines)
    $map = New-Object 'System.Collections.Generic.Dictionary[string,string]' ([System.StringComparer]::Ordinal)
    foreach ($line in $Lines) {
        $parts = ([string]$line) -split ' ', 2
        if ($parts.Count -eq 2 -and $parts[0] -match '^[0-9a-f]{40,64}$' -and $parts[1].StartsWith('refs/')) { $map[$parts[1]] = $parts[0] }
    }
    return $map
}

function Get-MirrorRefMap {
    $result = Invoke-MirrorGit -Operation 'Lectura de referencias del mirror' -Arguments @('for-each-ref', '--format=%(objectname) %(refname)')
    return (ConvertTo-RefMap -Lines $result.Lines)
}

function Get-ArchiveRefName {
    param([string]$Name, [string]$Oid, [string]$Prefix = $script:ArchivePrefix)
    return $Prefix + $Name.Substring(5) + '/' + $Oid.Substring(0, 12)
}

function Add-MirrorRef {
    # Nueva referencia a un commit que ya está en el mirror. Va de a una y por
    # argumentos: en la práctica son pocas, y "git fetch ." o la entrada estándar
    # traen problemas en carpetas de red y con la codificación de PowerShell 5.1.
    param($Refs, [string]$Operation)
    foreach ($ref in $Refs) { Invoke-MirrorGit -Operation $Operation -Arguments @('update-ref', $ref.Target, $ref.Oid) | Out-Null }
}

function Copy-RefFromBundle {
    # Trae referencias del bundle anterior con otro nombre, junto con sus objetos si
    # el mirror ya no los tiene. Por tandas, para no pasar el límite de la línea de
    # comandos de Windows.
    param($Refs, [string]$Operation)
    $batch = New-Object System.Collections.Generic.List[string]
    $length = 0
    for ($i = 0; $i -le $Refs.Count; $i++) {
        if ($batch.Count -gt 0 -and ($i -eq $Refs.Count -or $length -gt 16000)) {
            Invoke-MirrorGit -Operation $Operation -Arguments (@('fetch', '--quiet', '--no-tags', '--no-write-fetch-head', $BundlePath) + $batch.ToArray()) | Out-Null
            $batch.Clear(); $length = 0
        }
        if ($i -lt $Refs.Count) {
            $spec = '+{0}:{1}' -f $Refs[$i].Source, $Refs[$i].Target
            $batch.Add($spec); $length += $spec.Length + 3
        }
    }
}

function Remove-StaleGitLock {
    # Un corte (Cancelar, apagado) en medio de git puede dejar archivos .lock que
    # traban todas las corridas siguientes. En un disco de esta PC, si no hay ningún
    # git corriendo, son restos. En una carpeta de red puede estar usándolos otra
    # PC: ahí se espera a que tengan 10 minutos (git los usa segundos).
    param([Parameter(Mandatory=$true)][string]$Mirror)
    $onlyThisPc = $false
    try {
        $root = [IO.Path]::GetPathRoot($Mirror)
        $onlyThisPc = -not $root.StartsWith('\\') -and ((New-Object System.IO.DriveInfo $root).DriveType -ne [IO.DriveType]::Network)
    } catch { }
    $abandoned = $onlyThisPc -and -not (Get-Process -Name git -ErrorAction SilentlyContinue)
    $locks = @(Get-ChildItem -LiteralPath $Mirror -File -Force -Recurse -ErrorAction SilentlyContinue | Where-Object { $_.Name -like '*.lock' -or $_.Name -eq 'packed-refs.new' })
    foreach ($lock in $locks) {
        if ($abandoned -or ((Get-Date) - $lock.LastWriteTime).TotalMinutes -gt 10) {
            Remove-Item -LiteralPath $lock.FullName -Force
            Write-Log -Level WARN -Message "Se borró un archivo de bloqueo que quedó de una corrida interrumpida: $($lock.FullName)"
        }
        else {
            Write-Log -Level WARN -Message "Hay un archivo de bloqueo reciente: $($lock.FullName). Si no hay otro backup en curso, esperá 10 minutos o borralo a mano."
        }
    }
}

function Read-PreviousBundle {
    # Referencias del bundle ya guardado. Un bundle que no se puede leer NO es "no
    # había nada": se aparta con otro nombre, no se borra, y cuenta como error.
    if (-not (Test-Path -LiteralPath $BundlePath -PathType Leaf) -and (Test-Path -LiteralPath "$BundlePath.previous" -PathType Leaf)) {
        Move-Item -LiteralPath "$BundlePath.previous" -Destination $BundlePath
    }
    if (-not (Test-Path -LiteralPath $BundlePath -PathType Leaf)) { return (ConvertTo-RefMap -Lines @()) }
    $heads = Invoke-GitCapture -Arguments @('bundle', 'list-heads', $BundlePath)
    if ($heads.ExitCode -eq 0) { return (ConvertTo-RefMap -Lines $heads.Lines) }
    Move-UnreadableBundle -Reason $heads.Output
    return (ConvertTo-RefMap -Lines @())
}

function Move-UnreadableBundle {
    param([string]$Reason)
    $aside = Join-Path $BaseDir ("{0}.ilegible-{1}.bundle" -f $Repo, (Get-Date -Format 'yyyyMMdd-HHmmss'))
    Move-Item -LiteralPath $BundlePath -Destination $aside
    $message = "El bundle anterior no se pudo leer. Quedó apartado en $aside y se genera uno nuevo. $Reason"
    $script:Failures.Add([PSCustomObject]@{ Operation = 'Git Bundle anterior'; File = $aside; Error = $message })
    Write-Log -Level ERROR -Message $message
}

function New-GitMirror {
    # Clona en una carpeta temporal y la renombra al terminar: un corte no deja un
    # mirror a medias. Si hay bundle, arranca de él para recuperar lo conservado.
    # Devuelve $true si el mirror ya quedó actualizado contra el servidor.
    param([bool]$FromBundle)
    $cloning = "$MirrorDir.clonando"
    $clone = {
        param($Origin)
        if (Test-Path -LiteralPath $cloning) { Remove-Item -LiteralPath $cloning -Recurse -Force }
        return (Invoke-GitCapture -Arguments @('-c', 'core.longpaths=true', 'clone', '--quiet', '--mirror', $Origin, $cloning))
    }
    $updated = $false
    if ($FromBundle) {
        Write-Log -Message 'No está el Git mirror: se rearma desde el bundle guardado.'
        $result = & $clone $BundlePath
        if ($result.ExitCode -eq 0) { $result = Invoke-GitCapture -Arguments @('-C', $cloning, 'remote', 'set-url', 'origin', $script:Source.CloneUrl) }
        if ($result.ExitCode -ne 0) { Move-UnreadableBundle -Reason $result.Output; $FromBundle = $false }
    }
    if (-not $FromBundle) {
        Invoke-WithRetry -Operation 'Git Mirror' -Action {
            $result = & $clone $script:Source.CloneUrl
            if ($result.ExitCode -ne 0) { throw "Git terminó con código $($result.ExitCode). $($result.Output)" }
        } | Out-Null
        $updated = $true
    }
    # El antivirus puede retener la carpeta recién creada unos segundos.
    for ($try = 1; ; $try++) {
        try { Move-Item -LiteralPath $cloning -Destination $MirrorDir; break }
        catch { if ($try -ge 5) { throw }; Start-Sleep -Seconds 2 }
    }
    return $updated
}

function Update-GitMirror {
    # Actualiza el mirror sin perder nada de lo que ya estaba respaldado.
    Assert-GitVersion
    if (Test-Path -LiteralPath $MirrorDir) { Remove-StaleGitLock -Mirror $MirrorDir }
    elseif ($PreviousManifest.ContainsKey("$Repo.bundle") -and -not (Test-Path -LiteralPath $BundlePath) -and -not (Test-Path -LiteralPath "$BundlePath.previous")) {
        $message = 'Faltan el Git mirror y el bundle que figuraban en el manifiesto. Se empieza de cero: la historia que se hubiera conservado antes ya no está.'
        $script:Failures.Add([PSCustomObject]@{ Operation = 'Git Mirror'; File = $MirrorDir; Error = $message })
        Write-Log -Level ERROR -Message $message
    }

    $saved = Read-PreviousBundle
    $upToDate = $false
    if (-not (Test-Path -LiteralPath $MirrorDir)) { $upToDate = New-GitMirror -FromBundle ($saved.Count -gt 0) }
    if (-not (Test-Path -LiteralPath $BundlePath -PathType Leaf)) { $saved = ConvertTo-RefMap -Lines @() }

    # Sin este refspec negativo, "remote update --prune" borraría lo conservado.
    $keep = "^$($script:ArchivePrefix)*"
    $refspecs = Invoke-MirrorGit -Operation 'Configuración del mirror' -Arguments @('config', '--get-all', 'remote.origin.fetch')
    if ($refspecs.Lines -cnotcontains $keep) {
        Invoke-MirrorGit -Operation 'Configuración del mirror' -Arguments @('config', '--add', 'remote.origin.fetch', $keep) | Out-Null
    }

    $before = ConvertTo-RefMap -Lines @()
    if (-not $upToDate) {
        if ($saved.Count -eq 0) {
            # Hay mirror pero no bundle (primera corrida cortada, bundle apartado):
            # se guarda lo que hay antes de traer cambios.
            Write-Log -Message 'No hay un bundle anterior: se genera uno con el mirror actual antes de actualizarlo.'
            try {
                & $BundleScript -Repository $script:Source.FullPath -MirrorPath $MirrorDir -BundlePath $BundlePath -ReportPath $BundleReportPath | Out-Null
                $saved = Read-PreviousBundle
            }
            catch { Write-Log -Level WARN -Message "No se pudo generar el bundle previo; se protege cada referencia en el mirror. $($_.Exception.Message)" }
        }
        # Lo que el mirror tiene y el bundle no (por ejemplo, por una corrida
        # cortada) se fija antes de actualizar. Normalmente no hay nada.
        $before = Get-MirrorRefMap
        $pins = New-Object System.Collections.Generic.List[object]
        foreach ($name in @($before.Keys)) {
            if ($name.StartsWith($script:ArchivePrefix)) { continue }
            if ($saved.ContainsKey($name) -and $saved[$name] -ceq $before[$name]) { continue }
            $pin = Get-ArchiveRefName -Name $name -Oid $before[$name] -Prefix $script:PendingPrefix
            if (-not $before.ContainsKey($pin)) { $pins.Add([PSCustomObject]@{ Source = $name; Target = $pin; Oid = $before[$name] }) }
        }
        Add-MirrorRef -Refs $pins -Operation 'Resguardo previo a la actualización'
        foreach ($pin in $pins) { $before[$pin.Target] = $pin.Oid }

        Invoke-WithRetry -Operation 'Git Mirror' -Action {
            Invoke-MirrorGit -Operation 'Actualización del mirror' -Arguments @('remote', 'update', '--prune')
        } | Out-Null
    }
    Save-RewrittenHistory -Saved $saved -Before $before
}

function Save-RewrittenHistory {
    # Compara lo que había (bundle + mirror anterior + pendientes) con lo que quedó
    # y conserva cada rama o tag reescrito o borrado.
    param($Saved, $Before)
    $now = Get-MirrorRefMap

    $old = New-Object System.Collections.Generic.List[object]
    $fromBundle = New-Object System.Collections.Generic.List[object]
    $fromMirror = New-Object System.Collections.Generic.List[object]
    foreach ($origin in @('bundle', 'mirror')) {
        $map = if ($origin -eq 'bundle') { $Saved } else { $Before }
        foreach ($name in @($map.Keys)) {
            if ($name.StartsWith($script:PendingPrefix)) {
                $rest = $name.Substring($script:PendingPrefix.Length)
                $old.Add([PSCustomObject]@{ Name = 'refs/' + $rest.Substring(0, $rest.LastIndexOf('/')); Oid = $map[$name]; Source = $name; Origin = $origin })
            }
            elseif ($name.StartsWith($script:ArchivePrefix)) {
                # Conservado antes que ya no está en el mirror: se repone del bundle.
                if ($origin -eq 'bundle' -and -not $now.ContainsKey($name)) { $fromBundle.Add([PSCustomObject]@{ Source = $name; Target = $name; Oid = $map[$name] }) }
            }
            elseif ($origin -eq 'bundle') {
                $old.Add([PSCustomObject]@{ Name = $name; Oid = $map[$name]; Source = $name; Origin = $origin })
            }
            # Las refs comunes del mirror anterior están en el bundle o tienen pendiente.
        }
    }

    $seen = New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::Ordinal)
    foreach ($item in $old) {
        if (-not $seen.Add("$($item.Name) $($item.Oid)")) { continue }
        $current = if ($now.ContainsKey($item.Name)) { $now[$item.Name] } else { $null }
        if ($current -ceq $item.Oid) { continue }
        # Un avance normal contiene al commit anterior. Los tags no avanzan, y las
        # fusiones de prueba de los PR se rehacen enteras: ahí no hace falta mirar.
        if ($current -and -not $item.Name.StartsWith('refs/tags/') -and $item.Name -notmatch '^refs/pull/\d+/merge$') {
            if ((Invoke-GitCapture -Arguments @('-C', $MirrorDir, 'merge-base', '--is-ancestor', $item.Oid, $current)).ExitCode -eq 0) { continue }
        }
        $kept = Get-ArchiveRefName -Name $item.Name -Oid $item.Oid
        if (-not $now.ContainsKey($kept)) {
            $pair = [PSCustomObject]@{ Source = $item.Source; Target = $kept; Oid = $item.Oid }
            if ($item.Origin -eq 'bundle') { $fromBundle.Add($pair) } else { $fromMirror.Add($pair) }
        }
        if ($item.Name -match '^refs/(heads|tags)/(.+)$') {
            $script:HistoryRewrites.Add([PSCustomObject]@{
                Type = $(if ($Matches[1] -eq 'heads') { 'rama' } else { 'tag' })
                Name = $Matches[2]
                Previous = $item.Oid
                Current = $current
                KeptAs = $kept
            })
        }
        else { $script:OtherRefsKept++ }
    }

    Copy-RefFromBundle -Refs $fromBundle -Operation 'Conservación desde el bundle anterior'
    Add-MirrorRef -Refs $fromMirror -Operation 'Conservación desde el mirror'

    # Comprobar en disco antes de soltar los pendientes. Windows no distingue
    # mayúsculas en nombres de archivo: Feature y feature con el mismo commit
    # pueden quedar con una sola grafía, y eso no pierde nada.
    if (($fromBundle.Count + $fromMirror.Count) -gt 0) {
        $check = New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::OrdinalIgnoreCase)
        $now = Get-MirrorRefMap
        foreach ($name in @($now.Keys)) { [void]$check.Add("$name $($now[$name])") }
        foreach ($pair in @($fromBundle.ToArray()) + @($fromMirror.ToArray())) {
            if (-not $check.Contains("$($pair.Target) $($pair.Oid)")) { throw "No se pudo conservar $($pair.Source) ($($pair.Oid)). El bundle anterior queda intacto." }
        }
    }
    foreach ($name in @($now.Keys | Where-Object { $_.StartsWith($script:PendingPrefix) })) {
        Invoke-MirrorGit -Operation 'Limpieza de pendientes' -Arguments @('update-ref', '-d', $name) | Out-Null
    }
    if (($fromBundle.Count + $fromMirror.Count) -gt 0) {
        # Solo ordena archivos: si falla, no se pierde nada y no corta el backup.
        Invoke-GitCapture -Arguments @('-C', $MirrorDir, 'pack-refs', '--all') | Out-Null
    }
    Write-HistoryNotice
}

function Write-HistoryNotice {
    $total = $script:HistoryRewrites.Count
    if ($script:OtherRefsKept -gt 0) { Write-Log -Message "También se conservó la versión anterior de $($script:OtherRefsKept) referencias que no son ramas ni tags (pull requests y similares)." }
    if ($total -eq 0) { return }

    $historyPath = Join-Path $BaseDir 'HISTORIA-REESCRITA.txt'
    $lines = @()
    if (-not (Test-Path -LiteralPath $historyPath)) {
        $lines += @(
            "Historia reescrita o borrada en el servidor: $($script:Source.FullPath)",
            '',
            'Cada entrada es una rama o un tag que alguien reescribió (force push) o borró.',
            'La versión anterior NO se perdió: está dentro del bundle con el nombre "Conservado como".',
            '',
            'Para recuperarla, en PowerShell (cambiá CONSERVADO por ese nombre):',
            "  git clone `"$BundlePath`" C:\temp\rescate",
            '  git -C C:\temp\rescate fetch origin "CONSERVADO:refs/heads/rescate"',
            '  git -C C:\temp\rescate switch rescate',
            'Si es un tag, en la segunda línea usá refs/tags/rescate y en la tercera: git -C C:\temp\rescate switch --detach rescate',
            ''
        )
    }
    $lines += "=== $(Get-Date -Format 'yyyy-MM-dd HH:mm:ss') ==="
    $shown = 0
    foreach ($item in $script:HistoryRewrites) {
        $what = if ($item.Current) { "se reescribió: estaba en $($item.Previous.Substring(0, 12)) y ahora está en $($item.Current.Substring(0, 12))" } else { "se borró: estaba en $($item.Previous.Substring(0, 12))" }
        $lines += "$($item.Type) $($item.Name) $what"
        $lines += "  Conservado como: $($item.KeptAs)"
        $shown++
        if ($shown -le 20) { Write-Log -Level WARN -Message "En el servidor, $($item.Type) $($item.Name) $what. Se conserva la versión anterior." }
    }
    if ($total -gt 20) { Write-Log -Level WARN -Message "... y $($total - 20) más. La lista completa está en $historyPath" }
    $lines += ''
    Add-Content -LiteralPath $historyPath -Value $lines -Encoding UTF8
}

function Clear-GitLeftover {
    # Restos de una ejecución cortada que solo ocupan lugar. La carpeta ya está
    # reservada para esta ejecución. Los .lock los trata Remove-StaleGitLock, y las
    # copias de versiones anteriores de -VerifyOnly, New-GitBundle.ps1.
    $busy = [bool](Get-Process -Name git -ErrorAction SilentlyContinue)
    $objectsDir = Join-Path $MirrorDir 'objects'
    if (Test-Path -LiteralPath $objectsDir) {
        foreach ($item in @(Get-ChildItem -LiteralPath $objectsDir -Filter 'tmp_*' -File -Recurse -Force -ErrorAction SilentlyContinue)) {
            # Con otro Git abierto en la PC, solo lo que ya tiene más de una hora.
            if ($busy -and $item.LastWriteTime -gt (Get-Date).AddHours(-1)) { continue }
            Remove-Item -LiteralPath $item.FullName -Force
            Write-Log -Level WARN -Message "Se quitó un resto de una ejecución cortada: $($item.FullName)"
        }
    }
    # Copia temporal de la prueba de restauración: ocupa lo mismo que el repositorio.
    foreach ($item in @(Get-ChildItem -LiteralPath $BaseDir -Directory -Force | Where-Object { $_.Name -match '^\.bundle-restore-[0-9a-f]{32}$' })) {
        Remove-Item -LiteralPath $item.FullName -Recurse -Force -ErrorAction SilentlyContinue
        Write-Log -Level WARN -Message "Se quitó una copia temporal de una ejecución cortada: $($item.FullName)"
    }
}

function Test-GitBundleFile {
    # `git bundle verify` must run inside a repository, so use an empty
    # temporary one (a full bundle has no prerequisites). It only checks the
    # header and refs, not the pack data, so the bundle is also restored into
    # a temporary repository and checked with fsck.
    param([Parameter(Mandatory=$true)][string]$Path, [switch]$SkipRestore)
    # La verificación no escribe nada en el backup: los repositorios temporales van
    # a la carpeta temporal del usuario.
    $tempRoot = Join-Path ([IO.Path]::GetTempPath()) ("ghb-verify-" + [guid]::NewGuid().ToString('N'))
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
        if ($SkipRestore) { $steps = $steps[0..1] }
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

function Test-TempSpace {
    # ¿Entra en la carpeta temporal la restauración de prueba del bundle?
    param([Parameter(Mandatory=$true)][string]$Path)
    try {
        $drive = New-Object System.IO.DriveInfo ([IO.Path]::GetPathRoot([IO.Path]::GetTempPath()))
        return ($drive.AvailableFreeSpace -gt ((Get-Item -LiteralPath $Path).Length * 1.2 + 50MB))
    }
    catch { return $true }
}

function Get-VerifyLogDir {
    # Carpeta para los registros de la verificación, siempre fuera del backup: junto
    # a los scripts o, si no se puede escribir ahí, en los datos locales del usuario.
    $inside = $Destination.TrimEnd('\', '/') + [IO.Path]::DirectorySeparatorChar
    $candidates = @((Join-Path $PSScriptRoot 'logs'))
    if ($env:LOCALAPPDATA) { $candidates += Join-Path $env:LOCALAPPDATA 'GitHub-Release-Backup\logs' }
    $candidates += Join-Path ([IO.Path]::GetTempPath()) 'GitHub-Release-Backup-logs'
    foreach ($dir in $candidates) {
        if ($dir.StartsWith($inside, [StringComparison]::OrdinalIgnoreCase)) { continue }
        try {
            New-Item -ItemType Directory -Force -Path $dir -ErrorAction Stop | Out-Null
            $probe = Join-Path $dir ('.prueba-' + [guid]::NewGuid().ToString('N'))
            [IO.File]::WriteAllText($probe, '')
            [IO.File]::Delete($probe)
            return $dir
        }
        catch { }
    }
    return $null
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

function Save-Checkpoint {
    # Una línea por archivo ya validado. El manifiesto se escribe recién al final:
    # sin esto, un corte obliga a bajar de nuevo todo lo que no tiene hash publicado.
    param([Parameter(Mandatory=$true)][string]$Path, [string]$LocalSHA256, [string]$RemoteSHA256)
    $entry = [PSCustomObject]@{
        File = $Path.Substring($BaseDir.Length + 1)
        Size = (Get-Item -LiteralPath $Path).Length
        SHA256 = $LocalSHA256
        RemoteSHA256 = $RemoteSHA256
        Verified = $(if ($RemoteSHA256) { $script:Source.ProviderName } else { 'Local' })
    }
    try { [IO.File]::AppendAllText($CheckpointPath, (ConvertTo-Json -InputObject $entry -Compress) + "`n", (New-Object System.Text.UTF8Encoding($false))) }
    catch { Write-Log -Level WARN -Message "No se pudo anotar el avance: $($_.Exception.Message)" }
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

function Assert-CompleteArchive {
    # El código fuente llega sin tamaño ni hash publicados: se comprueba que el
    # archivo esté entero. Un ZIP cortado pierde el índice, que va al final; un GZIP
    # anota al final el tamaño del contenido.
    param([Parameter(Mandatory=$true)][string]$Path, [Parameter(Mandatory=$true)][string]$Name)
    if ($Name -notmatch '\.(zip|tar\.gz|tgz)$') { return }
    Add-Type -AssemblyName System.IO.Compression
    $stream = [IO.File]::OpenRead($Path)
    try {
        if ($Name -match '\.zip$') {
            $zip = New-Object IO.Compression.ZipArchive($stream, [IO.Compression.ZipArchiveMode]::Read, $true)
            try { if ($zip.Entries.Count -eq 0) { throw 'no contiene archivos.' } } finally { $zip.Dispose() }
            return
        }
        [void]$stream.Seek(-4, [IO.SeekOrigin]::End)
        $tail = New-Object byte[] 4
        [void]$stream.Read($tail, 0, 4)
        $stream.Position = 0
        $gzip = New-Object IO.Compression.GZipStream($stream, [IO.Compression.CompressionMode]::Decompress, $true)
        try {
            $buffer = New-Object byte[] 1048576
            [long]$total = 0
            while (($n = $gzip.Read($buffer, 0, $buffer.Length)) -gt 0) { $total += $n }
        }
        finally { $gzip.Dispose() }
        if (($total % 4294967296) -ne [BitConverter]::ToUInt32($tail, 0)) { throw 'termina antes de tiempo.' }
    }
    catch { throw "El archivo descargado está incompleto o dañado: $($_.Exception.Message)" }
    finally { $stream.Dispose() }
}

function Assert-DownloadedFile {
    # Los controles que tiene que pasar un .partial para ocupar el lugar definitivo.
    param([string]$Partial, [string]$Path, [object]$ExpectedSize, [string]$ExpectedDigest, [bool]$IsArchive)
    if (-not (Test-Path -LiteralPath $Partial -PathType Leaf)) {
        throw "La descarga no generó el archivo esperado."
    }

    $downloaded = Get-Item -LiteralPath $Partial
    if ($downloaded.Length -le 0) {
        throw "La descarga generó un archivo vacío."
    }
    if (($null -ne $ExpectedSize) -and $downloaded.Length -ne [long]$ExpectedSize) {
        throw "Tamaño incorrecto: esperado $([long]$ExpectedSize), recibido $($downloaded.Length)."
    }

    if ($ExpectedDigest) {
        $actual = Get-Sha256 -Path $Partial
        if ($actual -ne $ExpectedDigest.ToLowerInvariant()) {
            throw "SHA256 remoto no coincide. Esperado: $ExpectedDigest; recibido: $actual"
        }
    }
    if ($IsArchive) { Assert-CompleteArchive -Path $Partial -Name $Path }
}

function Complete-Download {
    # Replace the destination only after the temporary download is complete
    # and has passed size/digest validation.
    param([string]$Partial, [string]$Path, [string]$ExpectedDigest)
    Move-FileAtomic -Source $Partial -Destination $Path

    $hash = Get-Sha256 -Path $Path
    $status = if ($ExpectedDigest) { 'DOWNLOADED_VERIFIED' } else { 'DOWNLOADED_HASHED' }
    $message = if ($ExpectedDigest) { "Descarga validada contra SHA256 de $($script:Source.ProviderName)." } else { "Descarga completada; $($script:Source.ProviderName) no publicó digest para este archivo." }
    Write-Log -Level SUCCESS -Message "Descargado: $Path"
    Add-Result -File $Path -Status $status -LocalSHA256 $hash -RemoteSHA256 $ExpectedDigest -Message $message
    Save-Checkpoint -Path $Path -LocalSHA256 $hash -RemoteSHA256 $ExpectedDigest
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
        [switch]$Optional,
        # Código fuente: se comprueba que el ZIP o TAR.GZ esté entero.
        [switch]$IsArchive
    )
    Set-LastItem $Operation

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

            Invoke-WebRequest -Uri $Url -Headers $script:Headers -OutFile $partial -UseBasicParsing @script:WebLimits

            Assert-DownloadedFile -Partial $partial -Path $Path -ExpectedSize $ExpectedSize -ExpectedDigest $ExpectedDigest -IsArchive $IsArchive
        } | Out-Null

        Complete-Download -Partial $partial -Path $Path -ExpectedDigest $ExpectedDigest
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

function Invoke-FastDownload {
    # Descarga rápida (-FastDownload): baja varios archivos a la vez, cada uno a su
    # .partial, y los controla igual que el recorrido normal antes de darles el
    # nombre definitivo. Lo que falla no se reintenta acá: queda para el recorrido
    # normal, de a uno y con sus esperas.
    param([object[]]$Items, [int]$Parallel)

    $queue = New-Object System.Collections.Generic.Queue[object]
    foreach ($item in $Items) {
        $file = $item.Arguments
        # Un archivo que ya está lo revisa el recorrido normal, así no se lee dos veces.
        # Acá solo se baja lo que falta o tiene otro tamaño.
        if (Test-Path -LiteralPath $file.Path -PathType Leaf) {
            if ($null -eq $file.ExpectedSize -or (Get-Item -LiteralPath $file.Path).Length -eq [long]$file.ExpectedSize) { continue }
        }
        $queue.Enqueue($item)
    }
    $total = $queue.Count
    if ($total -lt 2) { return }

    # Windows PowerShell 5.1 permite 2 conexiones por servidor si no se le indica otra cosa.
    try {
        $limit = $Parallel + 1
        if ([Net.ServicePointManager]::DefaultConnectionLimit -lt $limit) { [Net.ServicePointManager]::DefaultConnectionLimit = $limit }
        foreach ($server in @($queue | ForEach-Object { ([Uri]$_.Arguments.Url).GetLeftPart([UriPartial]::Authority) } | Sort-Object -Unique)) {
            $point = [Net.ServicePointManager]::FindServicePoint([Uri]$server)
            if ($point.ConnectionLimit -lt $limit) { $point.ConnectionLimit = $limit }
        }
    }
    catch { Write-Log -Message "No se pudo ampliar el límite de conexiones: $($_.Exception.Message)" }

    $worker = {
        param($Url, $Headers, $OutFile, $Limits)
        $ErrorActionPreference = 'Stop'
        $ProgressPreference = 'SilentlyContinue'
        try {
            Invoke-WebRequest -Uri $Url -Headers $Headers -OutFile $OutFile -UseBasicParsing @Limits
            [PSCustomObject]@{ Exception = $null }
        }
        catch { [PSCustomObject]@{ Exception = $_.Exception } }
    }.ToString()

    Write-Log -Message "Descarga rápida: $total archivos para bajar, hasta $Parallel a la vez."
    Set-LastItem "descarga rápida (0 de $total)"
    $watch = [Diagnostics.Stopwatch]::StartNew()
    $active = New-Object System.Collections.Generic.List[object]
    $ready = 0
    $failuresInARow = 0
    $stop = $false
    $pool = $null
    try {
        $pool = [RunspaceFactory]::CreateRunspacePool(1, $Parallel)
        $pool.Open()
        while ($active.Count -gt 0 -or ($queue.Count -gt 0 -and -not $stop)) {
            # Unos pocos en espera, así no quedan hilos libres mientras se verifica un archivo grande.
            while (-not $stop -and $queue.Count -gt 0 -and $active.Count -lt ($Parallel * 2)) {
                $item = $queue.Dequeue()
                $partial = "$($item.Arguments.Path).partial"
                New-Item -ItemType Directory -Force -Path (Split-Path -Parent $item.Arguments.Path) | Out-Null
                if (Test-Path -LiteralPath $partial) { Remove-Item -LiteralPath $partial -Force }
                $shell = [PowerShell]::Create()
                $shell.RunspacePool = $pool
                [void]$shell.AddScript($worker).AddArgument($item.Arguments.Url).AddArgument($script:Headers.Clone()).AddArgument($partial).AddArgument($script:WebLimits.Clone())
                $active.Add([PSCustomObject]@{ Item = $item; Partial = $partial; Shell = $shell; Handle = $shell.BeginInvoke() })
            }

            $position = 0
            $anyFinished = $false
            while ($position -lt $active.Count) {
                $task = $active[$position]
                if (-not $task.Handle.IsCompleted) { $position++; continue }
                $active.RemoveAt($position)
                $anyFinished = $true
                $file = $task.Item.Arguments
                $problem = $null
                try {
                    $output = @($task.Shell.EndInvoke($task.Handle))
                    if ($output.Count -eq 0) { $problem = New-Object System.Exception 'la descarga no devolvió resultado.' }
                    else { $problem = $output[$output.Count - 1].Exception }
                }
                catch { $problem = $_.Exception }
                $task.Shell.Dispose()

                if (-not $problem) {
                    try {
                        Assert-DownloadedFile -Partial $task.Partial -Path $file.Path -ExpectedSize $file.ExpectedSize -ExpectedDigest $file.ExpectedDigest -IsArchive ([bool]$file.IsArchive)
                        Complete-Download -Partial $task.Partial -Path $file.Path -ExpectedDigest $file.ExpectedDigest
                        $task.Item.Done = $true
                        $failuresInARow = 0
                        $ready++
                        Set-LastItem "descarga rápida ($ready de $total): $($file.Operation)"
                        continue
                    }
                    catch { $problem = $_.Exception }
                }

                Remove-Item -LiteralPath $task.Partial -Force -ErrorAction SilentlyContinue
                Write-Log -Level WARN -Message ("{0}: falló en la descarga rápida, queda para bajar de a uno. {1}" -f $file.Operation, $problem.Message)
                $status = Get-HttpStatusCode -Exception $problem
                if (-not $status -or $status -ge 500) { $failuresInARow++ }
                if (-not $stop -and ($status -eq 429 -or (Get-RetryAfterSeconds -Exception $problem) -or $failuresInARow -ge 4)) {
                    $stop = $true
                    Write-Log -Level WARN -Message 'El servidor limita las descargas o no responde bien: se corta la descarga rápida y se sigue de a uno.'
                }
            }
            if (-not $anyFinished) { Start-Sleep -Milliseconds 50 }
        }
    }
    catch {
        # Nunca deja el backup a medias: lo que falte lo baja el recorrido normal.
        Write-Log -Level WARN -Message "La descarga rápida se interrumpió y se sigue de a uno: $($_.Exception.Message)"
    }
    finally {
        # También pasa por acá si se cancela con Ctrl+C.
        foreach ($task in $active) {
            try { $task.Shell.Stop(); $task.Shell.Dispose() } catch {}
            Remove-Item -LiteralPath $task.Partial -Force -ErrorAction SilentlyContinue
        }
        if ($pool) { $pool.Dispose() }
    }
    Write-Log -Message ("Descarga rápida: {0} de {1} archivos bajados y verificados en {2:0.0} s." -f $ready, $total, $watch.Elapsed.TotalSeconds)
}

function Assert-FreeSpace {
    # Corta antes de empezar si no entra, en lugar de fallar archivo por archivo.
    param([long]$Needed, [Parameter(Mandatory=$true)][string]$For)
    if ($Needed -le 0) { return }
    $free = $null
    try {
        $root = [IO.Path]::GetPathRoot($BaseDir)
        # DriveInfo no admite carpetas de red; este objeto de Windows, sí.
        if ($root -match '^\\\\') { $free = [long](New-Object -ComObject Scripting.FileSystemObject).GetDrive($root).AvailableSpace }
        else { $free = (New-Object IO.DriveInfo($BaseDir)).AvailableFreeSpace }
    } catch {}
    if ($null -eq $free) { Write-Log -Level WARN -Message "No se pudo saber cuánto espacio libre hay en $BaseDir."; return }
    $required = [long]($Needed * 1.05) + 50MB
    if ($free -lt $required) {
        throw ('No hay espacio suficiente para {0}: hacen falta {1:N0} MB (con margen) y hay {2:N0} MB libres.' -f $For, ($required / 1MB), ($free / 1MB))
    }
}

function Get-ReleaseFolderMap {
    # Carpeta de cada release. Dos tags distintos pueden dar el mismo nombre (x/1 y
    # x_1, o v1-RC y v1-rc en Windows): el más antiguo lo conserva y los demás
    # agregan una marca fija calculada del tag, igual en todas las ejecuciones.
    param([object[]]$Releases)
    $map = @{}
    $used = @{}
    foreach ($release in @($Releases | Sort-Object @{ Expression = { $_.SortDate } }, @{ Expression = { [long]$_.Raw.id } }, TagName)) {
        $tag = [string]$release.TagName
        $safeTag = $tag -replace '[\\/:*?"<>|]', '_'
        # En UTC: con la hora local, PowerShell 5.1 y 7 (u otra zona horaria) daban
        # carpetas distintas. Si ya existe la que se usaba antes, se sigue con esa.
        $utc = if ($release.FolderDate -is [datetime]) { $release.FolderDate.ToUniversalTime() } else { [DateTimeOffset]::Parse([string]$release.FolderDate, [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::AssumeUniversal).UtcDateTime }
        $name = '{0}_{1}' -f $utc.ToString('yyyy-MM-dd'), $safeTag
        $localName = '{0}_{1}' -f ([datetime]$release.FolderDate).ToString('yyyy-MM-dd'), $safeTag
        if ($localName -ne $name -and (Test-Path -LiteralPath (Join-Path $ReleaseDir $localName))) { $name = $localName }
        $shared = $false
        if ($used.ContainsKey($name) -and $used[$name] -cne $tag) {
            $sha = [Security.Cryptography.SHA256]::Create()
            try { $mark = [BitConverter]::ToString($sha.ComputeHash([Text.Encoding]::UTF8.GetBytes($tag)), 0, 4).Replace('-', '').ToLowerInvariant() } finally { $sha.Dispose() }
            foreach ($key in @($map.Keys)) { if ($map[$key].Name -eq $name) { $map[$key].Shared = $true } }
            Write-Log -Level WARN -Message "El tag $tag daría la misma carpeta que $($used[$name]): se guarda en ${name}_$mark."
            $name = "${name}_$mark"
        }
        $used[$name] = $tag
        # La clave distingue mayúsculas, a diferencia de una tabla común.
        $map[[BitConverter]::ToString([Text.Encoding]::UTF8.GetBytes($tag))] = [PSCustomObject]@{ Name = $name; Shared = $shared }
    }
    return $map
}

function ConvertTo-RepositoryUrl([string]$Text) {
    # "dueño/repo" es un atajo para GitHub. Una URL con usuario o token se rechaza más
    # adelante: se tapa ya acá para que no quede escrita en el registro ni en el reporte.
    $value = Hide-UrlCredential $Text.Trim() -IsUrl
    if ($value -match '^[A-Za-z0-9-]+/[A-Za-z0-9._-]+$') { return "https://github.com/$value" }
    return $value
}

function Get-RepositoryKey([string]$Url) {
    # Para comparar URLs: sin importar mayúsculas, la barra final ni .git.
    return ($Url.TrimEnd('/').ToLowerInvariant() -replace '\.git$', '')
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
            if ($providerValue -and $providerValue -notin @('Auto', 'GitHub', 'Gitea', 'GitLab', 'Git')) { throw "Plataforma no válida en la lista para $(ConvertTo-RepositoryUrl $url): $providerValue" }
            $serverValue = if ($row.PSObject.Properties['ServerUrl'] -and $row.ServerUrl) { Hide-UrlCredential ([string]$row.ServerUrl).Trim() -IsUrl } else { $null }
            $entries += [PSCustomObject]@{ Repository = (ConvertTo-RepositoryUrl $url); Provider = $providerValue; ServerUrl = $serverValue }
        }
    }
    else {
        foreach ($line in @(Get-Content -LiteralPath $Path -Encoding UTF8)) {
            $value = ([string]$line).Trim()
            if (-not $value -or $value.StartsWith('#')) { continue }
            $entries += [PSCustomObject]@{ Repository = (ConvertTo-RepositoryUrl $value); Provider = $null; ServerUrl = $null }
        }
    }

    # Sin repetidos (misma URL, sin importar mayúsculas ni la barra final).
    $seen = @{}
    $unique = @()
    foreach ($entry in $entries) {
        $key = Get-RepositoryKey $entry.Repository
        if ($seen.ContainsKey($key)) { Write-Log -Level WARN -Message "Repositorio repetido en la lista, se omite: $($entry.Repository)"; continue }
        $seen[$key] = $true
        $unique += $entry
    }
    # Sin coma: el llamador envuelve con @().
    return $unique
}

function New-ListReport {
    # ExitCode queda en null mientras la lista no termina.
    param($ExitCode = $null)
    return [PSCustomObject]@{
        List = $listPath
        Destination = $Destination
        Mode = $(if ($VerifyOnly) { 'VerifyOnly' } elseif ($Compare) { 'Compare' } else { 'Backup' })
        StartedAt = $listStarted.ToString('o')
        FinishedAt = (Get-Date).ToString('o')
        Total = $listResults.Count
        Ok = @($listResults | Where-Object { $_.Status -eq 'OK' }).Count
        Failed = @($listResults | Where-Object { $_.Status -eq 'FAILED' }).Count
        VerifyFailed = @($listResults | Where-Object { $_.Status -eq 'VERIFY_FAILED' }).Count
        Different = @($listResults | Where-Object { $_.Status -eq 'DIFFERENT' }).Count
        HistoryRewritten = @($listResults | Where-Object { $_.HistoryRewrites -gt 0 }).Count
        ExitCode = $ExitCode
        Repositories = @($listResults)
        Planned = @($allEntries | ForEach-Object { $_.Repository })
        NotSelected = @($allEntries | Where-Object { $entries -notcontains $_ } | ForEach-Object { $_.Repository })
    }
}

# -----------------------------------------------------------------------------
# COMPARACIÓN CON EL SERVIDOR (-Compare)
# Todo lo publicado ahora contra lo descargado: cada archivo de cada release, y cada
# rama y tag. Solo lee. Lo que el servidor no informa (el hash del código fuente, por
# ejemplo) se compara contra el manifiesto, y el resumen lo cuenta aparte.
# -----------------------------------------------------------------------------
function Compare-WithServer {
    # Devuelve $true si hay diferencias.
    $count = @{ Published = 0; Identity = 0; Manifest = 0; Changed = 0; Missing = 0; Damaged = 0; Extra = 0 }
    $seen = @{}
    if ($resumed -gt 0) { Write-Log -Level WARN -Message 'El último backup quedó cortado: puede faltar lo que no llegó a bajar.' }

    # Hash local contra el que quedó anotado al descargar. $true si el archivo está sano.
    $isIntact = {
        param($Path, $Relative, $Hash)
        if (-not $PreviousManifest.ContainsKey($Relative) -or $PreviousManifest[$Relative].SHA256 -eq $Hash) { return $true }
        $count.Damaged++
        Write-Log -Level ERROR -Message "DAÑADO: $Relative cambió en tu disco desde que se descargó."
        return $false
    }

    $releases = @(Get-SourceReleases -Source $script:Source)
    if ($script:Source.Provider -ne 'Git') { Write-Log -Message "Releases publicados: $($releases.Count)" }
    $map = Get-ReleaseFolderMap -Releases $releases
    foreach ($release in $releases) {
        $folder = Join-Path $ReleaseDir $map[[BitConverter]::ToString([Text.Encoding]::UTF8.GetBytes([string]$release.TagName))].Name
        $items = @($release.Assets | Where-Object { $_.Url -match '^https?://' } | ForEach-Object { [PSCustomObject]@{ Path = (Join-Path (Join-Path $folder 'assets') $_.Name); Item = $_; IsSource = $false } })
        $items += @($release.Sources | Where-Object { $_.Url -match '^https?://' } | ForEach-Object { [PSCustomObject]@{ Path = (Join-Path $folder $_.FileName); Item = $_; IsSource = $true } })
        if (-not (Test-Path -LiteralPath $folder)) { Write-Log -Level WARN -Message "Release $($release.TagName): está publicado y no está en tu backup." }
        foreach ($entry in $items) {
            $item = $entry.Item
            $relative = $entry.Path.Substring($BaseDir.Length + 1)
            $seen[$relative] = $true
            if (-not (Test-Path -LiteralPath $entry.Path -PathType Leaf)) {
                if ($item.Optional) { Write-Log -Message "No está (es un link opcional, puede no ser un archivo): $relative"; continue }
                $count.Missing++
                Write-Log -Level WARN -Message "FALTA: $relative"
                continue
            }
            $hash = Get-Sha256 -Path $entry.Path
            if (-not $entry.IsSource -and $item.Digest -and $hash -eq $item.Digest) {
                $count.Published++
                Write-Log -Level SUCCESS -Message "IGUAL (SHA256 publicado): $relative"
                continue
            }
            if (-not (& $isIntact $entry.Path $relative $hash)) { continue }
            $row = $PreviousManifest[$relative]
            # Qué dato del servidor hay para comparar. GitLab no informa el tamaño; los
            # backups de versiones viejas no guardaron el identificador.
            $basis = @()
            if (-not $entry.IsSource -and $null -ne $item.Size) { $basis += 'tamaño' }
            if (-not $entry.IsSource -and $row -and $row.AssetId -and $item.Id) { $basis += 'identificador' }
            if ($row -and $basis.Count -eq 0 -and -not $item.Digest) {
                $count.Manifest++
                Write-Log -Level SUCCESS -Message "SIN CAMBIOS desde la descarga (el servidor no informa nada para comparar): $relative"
                continue
            }
            $length = (Get-Item -LiteralPath $entry.Path).Length
            $why = if ($item.Digest) { "el SHA256 publicado ahora es $($item.Digest)" }
                elseif ($null -ne $item.Size -and [long]$item.Size -ne $length) { "en el servidor pesa $($item.Size) bytes y en tu backup, $length" }
                elseif ($basis -contains 'identificador' -and [string]$row.AssetId -ne [string]$item.Id) { 'lo volvieron a subir con el mismo nombre' }
                elseif (-not $row) { 'no figura en tu manifiesto' }
            if ($why) {
                $count.Changed++
                Write-Log -Level WARN -Message "DISTINTO: $relative ($why)"
            }
            else {
                $count.Identity++
                Write-Log -Level SUCCESS -Message "IGUAL ($($basis -join ' e ')): $relative"
            }
        }
    }

    # Lo que figura en el manifiesto y el servidor ya no publica. También se revisa que esté sano.
    foreach ($relative in @($PreviousManifest.Keys | Sort-Object)) {
        if ($seen.ContainsKey($relative)) { continue }
        $path = Join-Path $BaseDir $relative
        $isInfo = (Split-Path -Leaf $relative) -eq 'release-info.json' -or $relative -eq "$Repo.bundle"
        if (-not (Test-Path -LiteralPath $path -PathType Leaf)) {
            $count.Damaged++
            Write-Log -Level ERROR -Message "DAÑADO: $relative figura en tu manifiesto y no está en el disco."
        }
        elseif ((& $isIntact $path $relative (Get-Sha256 -Path $path)) -and -not $isInfo) {
            $count.Extra++
            Write-Log -Level WARN -Message "SOLO EN TU BACKUP (ya no está publicado): $relative"
        }
    }

    $gitText = Compare-GitWithServer -Count $count

    $equal = $count.Published + $count.Identity
    $total = $count.Changed + $count.Missing + $count.Damaged
    Write-Log -Message "Archivos iguales: $equal ($($count.Published) por el SHA256 publicado, $($count.Identity) por tamaño o identificador). Sin datos del servidor, revisados solo contra tu manifiesto: $($count.Manifest). $gitText"
    $extraText = if ($count.Extra) { " Solo en tu backup, porque ya no se publica: $($count.Extra)." } else { '' }
    if ($total -eq 0) { Write-Log -Level SUCCESS -Message "Resultado: tu backup tiene todo lo publicado.$extraText" }
    else { Write-Log -Level $(if ($count.Damaged) { 'ERROR' } else { 'WARN' }) -Message "Resultado: hay diferencias. Distintos: $($count.Changed); faltan: $($count.Missing); dañados: $($count.Damaged).$extraText" }
    return ($total -gt 0)
}

function Compare-GitWithServer {
    # Ramas y tags del servidor contra los del bundle (o del mirror, si no hay bundle).
    param([Parameter(Mandatory=$true)][hashtable]$Count)
    $hasBundle = Test-Path -LiteralPath $BundlePath -PathType Leaf
    $hasMirror = Test-Path -LiteralPath (Join-Path $MirrorDir 'HEAD')
    if ($SkipGitMirror) { return 'Git no se comparó (-SkipGitMirror).' }
    if (-not (Get-Command git -ErrorAction SilentlyContinue)) { Write-Log -Level WARN -Message 'Git no está instalado: no se comparan las ramas ni los tags.'; return 'Git no se comparó.' }
    $remote = Invoke-GitCapture -Arguments @('ls-remote', '--', $script:Source.CloneUrl)
    if ($remote.ExitCode -ne 0) { throw "No se pudieron consultar las ramas y los tags: $($remote.Output)" }
    $server = ConvertTo-RefMap -Lines @($remote.Lines | ForEach-Object { $_ -replace "`t", ' ' } | Where-Object { $_ -notlike '*^{}' })
    if (-not $hasBundle -and -not $hasMirror) {
        if ($server.Count -eq 0) { return 'El repositorio no tiene historia Git.' }
        Write-Log -Level WARN -Message 'Tu backup no incluye Git: se hizo con "Omitir Git mirror y bundle".'
        return 'Tu backup no incluye Git.'
    }
    $local = if ($hasBundle) { Invoke-GitCapture -Arguments @('bundle', 'list-heads', $BundlePath) } else { Invoke-GitCapture -Arguments @('--git-dir', $MirrorDir, 'for-each-ref', '--format=%(objectname) %(refname)') }
    if ($local.ExitCode -ne 0) {
        $Count.Damaged++
        Write-Log -Level ERROR -Message "DAÑADO: no se pueden leer las ramas y los tags de tu backup. $($local.Output)"
        return 'Git no se pudo comparar.'
    }
    $mine = ConvertTo-RefMap -Lines $local.Lines

    $same = 0; $other = 0
    foreach ($name in @(@($server.Keys) + @($mine.Keys) | Sort-Object -Unique -CaseSensitive)) {
        if ($name.StartsWith($script:ArchivePrefix)) { continue }
        $isMain = $name -cmatch '^refs/(heads|tags)/'
        $there = $server.ContainsKey($name); $here = $mine.ContainsKey($name)
        if ($there -and $here -and $server[$name] -ceq $mine[$name]) { if ($isMain) { $same++ }; continue }
        # Las referencias de pull requests cambian todo el tiempo: se informan, no cuentan.
        if (-not $isMain) { $other++; continue }
        $label = ($name -creplace '^refs/heads/', 'rama ') -creplace '^refs/tags/', 'tag '
        if (-not $here) { $Count.Missing++; Write-Log -Level WARN -Message "FALTA: $label" }
        elseif (-not $there) { $Count.Extra++; Write-Log -Level WARN -Message "SOLO EN TU BACKUP (ya no está publicado): $label" }
        else { $Count.Changed++; Write-Log -Level WARN -Message "DISTINTO: $label (en el servidor $($server[$name].Substring(0, 12)), en tu backup $($mine[$name].Substring(0, 12)))" }
    }
    return "Ramas y tags iguales: $same.$(if ($other) { " Pull requests y similares con cambios: $other (no cuentan como diferencia)." })"
}

# -----------------------------------------------------------------------------
# CONSULTA PREVIA (-Preview)
# Para decidir qué bajar: último release, último commit de la rama principal y si
# hay algo que el backup guardado en el destino no tenga. Gasta una consulta de API
# por repositorio (los releases); lo demás sale de git, que no cuenta para el límite.
# -----------------------------------------------------------------------------
function Format-PreviewDate($Value) {
    # PowerShell 7 entrega las fechas de un JSON como DateTime y 5.1, como texto.
    if (-not $Value) { return '' }
    if ($Value -is [datetime]) { return $Value.ToLocalTime().ToString('yyyy-MM-dd HH:mm') }
    return [DateTimeOffset]::Parse([string]$Value, [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::AssumeUniversal).LocalDateTime.ToString('yyyy-MM-dd HH:mm')
}

$script:MissingRepository = 'el repositorio no existe o es privado'
function Get-PreviewProblem([string]$Message) {
    # GitHub responde lo mismo si el repositorio no existe que si es privado.
    if ($Message -match '\b404\b|could not read Username|Authentication failed|repository .* not found') { return $script:MissingRepository }
    # PowerShell 5.1 y 7 agregan este nombre por cada línea vacía que escribe git.
    return (($Message -replace 'System\.Management\.Automation\.RemoteException', '') -replace '\s+', ' ').Trim()
}

function Get-RemoteGitState {
    # Commit de la rama principal, su fecha, y todas las ramas y tags del servidor.
    param([Parameter(Mandatory=$true)]$Source, [string]$Mirror, [Parameter(Mandatory=$true)][string]$ScratchRepo)
    $list = Invoke-GitCapture -Arguments @('ls-remote', '--', $Source.CloneUrl, 'HEAD', 'refs/heads/*', 'refs/tags/*')
    if ($list.ExitCode -ne 0) { throw $list.Output }
    $lines = @($list.Lines | ForEach-Object { $_ -replace "`t", ' ' } | Where-Object { $_ -notlike '*^{}' })
    $head = [string](@($lines | Where-Object { $_ -cmatch '^[0-9a-f]{40,64} HEAD$' } | ForEach-Object { ($_ -split ' ')[0] }) | Select-Object -First 1)
    $date = ''
    if ($head) {
        $show = $null
        if ($Mirror) { $show = Invoke-GitCapture -Arguments @('-C', $Mirror, 'log', '-1', '--format=%cI', $head) }
        if (-not $show -or $show.ExitCode -ne 0) {
            # Baja solo ese commit, sin archivos ni historia.
            if (-not (Test-Path -LiteralPath $ScratchRepo)) { Invoke-GitCapture -Arguments @('init', '--quiet', '--bare', $ScratchRepo) | Out-Null }
            $fetch = Invoke-GitCapture -Arguments @('-C', $ScratchRepo, 'fetch', '--quiet', '--depth=1', '--filter=tree:0', '--no-tags', '--', $Source.CloneUrl, 'HEAD')
            if ($fetch.ExitCode -eq 0) { $show = Invoke-GitCapture -Arguments @('-C', $ScratchRepo, 'log', '-1', '--format=%cI', 'FETCH_HEAD') }
        }
        if ($show -and $show.ExitCode -eq 0) { $date = [string]$show.Lines[0] }
    }
    return [PSCustomObject]@{ CommitDate = $date; Refs = (ConvertTo-RefMap -Lines $lines) }
}

function Get-RepositoryPreview {
    param([Parameter(Mandatory=$true)]$Entry, [Parameter(Mandatory=$true)][string]$ScratchRepo, [Parameter(Mandatory=$true)][hashtable]$Blocked)
    $row = [PSCustomObject]@{ PSTypeName = 'GitHubReleaseBackup.Preview'; Repository = $Entry.Repository; LastRelease = ''; ReleaseDate = ''; LastCommit = ''; Status = 'UNKNOWN'; Detail = ''; Index = 0; Total = 0 }
    $entryProvider = if ($Entry.Provider) { $Entry.Provider } else { $Provider }
    $entryServer = if ($Entry.ServerUrl) { $Entry.ServerUrl } else { $ServerUrl }
    try { $source = Resolve-BackupSource -Repository $Entry.Repository -Provider $entryProvider -ServerUrl $entryServer }
    catch { $row.Status = 'ERROR'; $row.Detail = $_.Exception.Message; return $row }

    $base = Join-Path $Destination $source.Name
    $mirror = Join-Path $Destination "$($source.Name)-git-mirror.git"
    $saved = -not $Snapshot -and (Test-Path -LiteralPath (Join-Path $base 'metadata'))
    $hasMirror = $saved -and (Test-Path -LiteralPath (Join-Path $mirror 'HEAD'))
    $hasGit = [bool](Get-Command git -ErrorAction SilentlyContinue)
    $news = @(); $problems = @(); $answered = $false

    # Último release.
    if ($source.Provider -ne 'Git') {
        try {
            if ($Blocked[$source.Server]) { throw $Blocked[$source.Server] }
            $recent = @(Get-RecentReleases -Source $source)
            $answered = $true
            if ($recent.Count) {
                $row.LastRelease = [string]$recent[-1].TagName
                $row.ReleaseDate = Format-PreviewDate $recent[-1].SortDate
                if ($recent[-1].Raw.prerelease) { $row.LastRelease += ' (preliminar)' }
                $indexPath = Join-Path $base 'releases-index.json'
                if ($saved -and (Test-Path -LiteralPath $indexPath)) {
                    $known = @(Get-Content -LiteralPath $indexPath -Raw -Encoding UTF8 | ConvertFrom-Json | ForEach-Object { $_ })
                    $new = @(); $edited = @()
                    foreach ($release in $recent) {
                        $mine = @($known | Where-Object { $_.tag_name -ceq $release.TagName })
                        if ($mine.Count -eq 0) { $new += $release.TagName }
                        elseif ((Get-ReleaseFingerprint $mine[0]) -cne (Get-ReleaseFingerprint $release.Raw)) { $edited += $release.TagName }
                    }
                    if ($new.Count) { $news += "releases nuevos: $($new -join ', ')" }
                    if ($edited.Count) { $news += "cambiaron los archivos de $($edited -join ', ')" }
                }
            }
            else { $row.LastRelease = '(sin releases)' }
        }
        catch {
            $message = $_.Exception.Message
            $wait = Get-RetryAfterSeconds -Exception $_.Exception
            if ($wait) {
                $message = "$($source.ProviderName) no acepta más consultas hasta las $((Get-Date).AddSeconds($wait).ToString('HH:mm'))"
                $Blocked[$source.Server] = $message
            }
            $problems += Get-PreviewProblem $message
            if ((Get-HttpStatusCode -Exception $_.Exception) -eq 404) { $row.Status = 'ERROR'; $row.Detail = "No se pudo consultar: $($problems[-1])"; return $row }
        }
    }

    # Último commit, ramas y tags.
    try {
        if ($hasGit) {
            $state = Get-RemoteGitState -Source $source -Mirror $(if ($hasMirror) { $mirror }) -ScratchRepo $ScratchRepo
            $row.LastCommit = Format-PreviewDate $state.CommitDate
            if ($hasMirror) {
                $mine = Invoke-GitCapture -Arguments @('-C', $mirror, 'for-each-ref', '--format=%(objectname) %(refname)', 'refs/heads', 'refs/tags')
                $mine = ConvertTo-RefMap -Lines $mine.Lines
                $changed = @(@($mine.Keys) + @($state.Refs.Keys) | Sort-Object -Unique -CaseSensitive | Where-Object { -not $mine.ContainsKey($_) -or -not $state.Refs.ContainsKey($_) -or $mine[$_] -cne $state.Refs[$_] })
                if ($changed.Count -gt 0) { $news += "$($changed.Count) ramas o tags con cambios" }
            }
        }
        else { $row.LastCommit = Format-PreviewDate (Get-LatestCommitDate -Source $source) }
        $answered = $true
    }
    catch {
        $problem = Get-PreviewProblem $_.Exception.Message
        # La API ya contestó por este repositorio: existe y es público.
        if ($answered -and $problem -eq $script:MissingRepository) { $problem = 'Git no pudo leerlo: el servidor pidió iniciar sesión o falló la conexión' }
        $problems += $problem
    }

    $incomplete = $false
    if ($saved) {
        try { $incomplete = (Get-Content -LiteralPath (Join-Path (Join-Path $base 'metadata') 'run-state.json') -Raw -Encoding UTF8 -ErrorAction Stop | ConvertFrom-Json).Status -ne 'COMPLETED' } catch { }
        if (-not (Test-Path -LiteralPath (Join-Path $base 'SHA256-MANIFEST.csv'))) { $incomplete = $true }
    }
    $row.Status = if (-not $answered) { 'ERROR' } elseif (-not $saved) { 'NEW' } elseif ($incomplete) { 'INCOMPLETE' } elseif ($news.Count) { 'CHANGED' } elseif ($problems.Count) { 'UNKNOWN' } else { 'UP_TO_DATE' }
    $summary = switch ($row.Status) {
        'NEW' { if ($Snapshot) { 'Copia nueva' } else { 'Sin backup todavía' } }
        'INCOMPLETE' { 'El último backup quedó incompleto' }
        'CHANGED' { 'Hay novedades' }
        'UP_TO_DATE' { 'Sin novedades' }
        'UNKNOWN' { 'Consulta incompleta' }
        default { 'No se pudo consultar' }
    }
    $extra = @($news) + @($problems | Select-Object -Unique)
    $row.Detail = $summary + $(if ($extra.Count) { ': ' + ($extra -join '; ') } else { '' })
    if ($row.Detail.Length -gt 400) { $row.Detail = $row.Detail.Substring(0, 400) + '…' }
    return $row
}

function Show-RepositoryPreview {
    # Una fila por repositorio, a medida que contesta cada servidor.
    param([Parameter(Mandatory=$true)][object[]]$Entries)
    Update-TypeData -TypeName 'GitHubReleaseBackup.Preview' -DefaultDisplayPropertySet Repository, LastRelease, LastCommit, Detail -Force
    $scratch = Join-Path ([IO.Path]::GetTempPath()) ('ghb-preview-' + [guid]::NewGuid().ToString('N'))
    $blocked = @{}
    $n = 0
    try {
        foreach ($entry in $Entries) {
            $n++
            $row = Get-RepositoryPreview -Entry $entry -ScratchRepo $scratch -Blocked $blocked
            $row.Index = $n; $row.Total = $Entries.Count
            $row
        }
    }
    finally { if (Test-Path -LiteralPath $scratch) { Remove-Item -LiteralPath $scratch -Recurse -Force -ErrorAction SilentlyContinue } }
}

function Backup-GitHistory {
    # Git mirror y bundle, con registro de fallos. Va después de los releases o, con -GitFirst, antes.
    if (-not $SkipGitMirror) {
        if (-not (Get-Command git -ErrorAction SilentlyContinue)) {
            Write-Log -Level WARN -Message 'Git no está instalado. Se omiten el Git Mirror y el Git bundle.'
        }
        else {
            $mirrorUpdated = $false
            Set-LastItem 'Git Mirror'
            Write-Log -Message 'Actualizando Git Mirror.'
            try {
                Clear-GitLeftover
                if (Test-Path -LiteralPath $MirrorDir) {
                    # Un clone cortado deja una carpeta sin esta línea de configuración:
                    # "remote update" termina bien sin traer nada y parece un repo vacío.
                    $refspec = Invoke-GitCapture -Arguments @('--git-dir', $MirrorDir, 'config', '--get', 'remote.origin.fetch')
                    if ($refspec.ExitCode -ne 0) {
                        $setAside = '{0}.incompleto_{1}' -f $MirrorDir, (Get-Date -Format 'yyyyMMdd_HHmmss')
                        Move-Item -LiteralPath $MirrorDir -Destination $setAside
                        Write-Log -Level WARN -Message "El mirror quedó a medio clonar en una ejecución anterior. Se apartó en $setAside y se clona de nuevo."
                    }
                }
                if (Test-Path -LiteralPath $MirrorDir) {
                    # Un mirror con el mismo nombre de carpeta puede ser de otro repositorio.
                    $origin = Invoke-GitCapture -Arguments @('-C', $MirrorDir, 'config', '--get', 'remote.origin.url')
                    $normalize = { param($u) ([string]$u).Trim().TrimEnd('/') -replace '\.git$', '' }
                    if ($origin.ExitCode -eq 0 -and ((& $normalize $origin.Output) -ne (& $normalize $script:Source.CloneUrl))) {
                        throw ("El mirror {0} es de {1}, no de {2}. Usá otra carpeta de destino." -f $MirrorDir, $origin.Output.Trim(), $script:Source.CloneUrl)
                    }
                }
                Update-GitMirror
                Write-Log -Level SUCCESS -Message 'Git Mirror actualizado.'
                $mirrorUpdated = $true
            }
            catch {
                $script:Failures.Add([PSCustomObject]@{ Operation = 'Git Mirror'; File = $MirrorDir; Error = $_.Exception.Message })
                Write-Log -Level ERROR -Message "Git Mirror falló: $($_.Exception.Message)"
            }

            # ---------------------------------------------------------------------
            # GIT BUNDLE (solo con un mirror actualizado en esta ejecución)
            # ---------------------------------------------------------------------
            if ($mirrorUpdated) {
                Set-LastItem 'Git Bundle'
                Write-Log -Message 'Generando Git bundle.'
                try {
                    # El bundle nuevo y su prueba de restauración ocupan, cada uno, lo mismo que el mirror.
                    Assert-FreeSpace -Needed (2 * [long](Get-ChildItem -LiteralPath $MirrorDir -File -Recurse -Force | Measure-Object -Property Length -Sum).Sum) -For 'crear y probar el Git bundle'
                    if (-not (Test-Path -LiteralPath $BundleScript -PathType Leaf)) {
                        throw "No se encontró el generador de bundle: $BundleScript"
                    }

                    & $BundleScript -Repository $script:Source.FullPath -MirrorPath $MirrorDir -BundlePath $BundlePath -ReportPath $BundleReportPath | Out-Null

                    $bundleReport = Get-Content -LiteralPath $BundleReportPath -Raw -Encoding UTF8 | ConvertFrom-Json
                    switch ($bundleReport.Status) {
                        'CREATED_VERIFIED' {
                            Write-Log -Level SUCCESS -Message ("Git bundle creado, verificado y restaurado en prueba: {0} ({1} referencias)." -f $BundlePath, $bundleReport.ReferenceCount)
                            Add-Result -File $BundlePath -Status 'BUNDLE_VERIFIED' -LocalSHA256 $bundleReport.SHA256 -RemoteSHA256 '' -Message 'Git bundle verificado con git bundle verify y restauración de prueba.'
                            # Ya reemplazó al anterior: si se corta antes del manifiesto, que no parezca dañado.
                            Save-Checkpoint -Path $BundlePath -LocalSHA256 $bundleReport.SHA256
                            # La limpieza de git, recién con todo conservado y guardado en el bundle.
                            Invoke-GitCapture -Arguments @('-C', $MirrorDir, '-c', 'gc.autoDetach=false', 'gc', '--auto', '--quiet') | Out-Null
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
}

function Sort-NewestFirst {
    # La lista, empezando por el repositorio con actividad más nueva: la fecha del último
    # release o la del último commit, la que sea posterior. Los que no se pudieron consultar
    # quedan al final, en el orden de la lista.
    param([Parameter(Mandatory=$true)][object[]]$Entries)
    Write-Log -Message 'Consultando la fecha de cada repositorio, para empezar por el más reciente.'
    # Las mismas esperas cortas de -Preview, y después las del backup.
    $timeout = $script:NetworkTimeout; $limits = $script:WebLimits.Clone(); $interactive = $env:GCM_INTERACTIVE
    $items = @()
    try {
        $script:NetworkTimeout = 30
        foreach ($limit in @($script:WebLimits.Keys)) { $script:WebLimits[$limit] = 30 }
        $env:GCM_INTERACTIVE = 'never'
        $items = @(Show-RepositoryPreview -Entries $Entries | ForEach-Object {
            # Fechas como "2026-12-23 21:50": el orden alfabético es el cronológico.
            $date = [string](@($_.ReleaseDate, $_.LastCommit) | Sort-Object | Select-Object -Last 1)
            Write-Log -Level $(if ($date) { 'INFO' } else { 'WARN' }) -Message ("Fecha [{0}/{1}]: {2}  {3}" -f $_.Index, $_.Total, $(if ($date) { $date } else { 'sin fecha, queda al final' }), $(if ($date) { $_.Repository } else { "$($_.Repository) ($($_.Detail))" }))
            [PSCustomObject]@{ Entry = $Entries[$_.Index - 1]; Date = $date; Index = $_.Index }
        })
    }
    catch {
        Write-Log -Level WARN -Message "No se pudieron consultar las fechas, se sigue el orden de la lista: $($_.Exception.Message)"
        return $Entries
    }
    finally { $script:NetworkTimeout = $timeout; $script:WebLimits = $limits; $env:GCM_INTERACTIVE = $interactive }
    return ($items | Sort-Object @{ Expression = { $_.Date }; Descending = $true }, @{ Expression = { $_.Index }; Descending = $false } | ForEach-Object { $_.Entry })
}

# Todo lo que sigue va dentro de este try, para cerrar siempre el log (ver el final).
try {
# -----------------------------------------------------------------------------
# 0. COPIA NUEVA (-Snapshot) Y LISTA DE REPOSITORIOS (-RepositoryList)
# -----------------------------------------------------------------------------
# Absolute, normalized path: git resolves relative paths against its own -C
# directory, and the manifest derives relative names from $BaseDir.
$Destination = [IO.Path]::GetFullPath($ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($Destination))

$ProvidersScript = Join-Path $PSScriptRoot 'BackupProviders.ps1'
if (-not (Test-Path -LiteralPath $ProvidersScript -PathType Leaf)) {
    throw "No se encontró BackupProviders.ps1 junto al script: $ProvidersScript"
}
. $ProvidersScript

# Un usuario o un token en la URL no se acepta, y tampoco puede aparecer en los mensajes.
$Repository = Hide-UrlCredential $Repository -IsUrl
$ServerUrl = Hide-UrlCredential $ServerUrl -IsUrl

if (@($Preview, $VerifyOnly, $Compare | Where-Object { $_ }).Count -gt 1) { throw 'Usá uno solo de estos modos: -Preview, -VerifyOnly o -Compare.' }
# Verificar y comparar no crean ni cambian nada en la carpeta del backup.
$ReadOnlyMode = $VerifyOnly -or $Compare
$ReadOnlyName = if ($Compare) { 'compare' } else { 'verify' }

if ($Preview) {
    # Es una consulta rápida: si un servidor no contesta, no se lo espera cinco minutos.
    $script:NetworkTimeout = 30
    foreach ($limit in @($script:WebLimits.Keys)) { $script:WebLimits[$limit] = 30 }
    # Sin ventanas de inicio de sesión de Git para un repositorio privado o inexistente.
    $env:GCM_INTERACTIVE = 'never'
    $previewEntries = if ($RepositoryList) { @(Read-RepositoryList -Path $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($RepositoryList)) }
        else { @([PSCustomObject]@{ Repository = $(if ($Repository) { ConvertTo-RepositoryUrl $Repository } else { "$Owner/$Repo" }); Provider = $null; ServerUrl = $null }) }
    Show-RepositoryPreview -Entries $previewEntries
    # Con "exit", PowerShell descarta la tabla que todavía no mostró.
    $script:ExitCode = 0
    $global:LASTEXITCODE = 0
    return
}

if ($Snapshot) {
    if ($ReadOnlyMode) {
        throw '-Snapshot no se puede usar con -VerifyOnly ni con -Compare. Para revisar una copia, indicá su carpeta en -Destination.'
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
    $allEntries = @(Read-RepositoryList -Path $listPath)
    if ($allEntries.Count -eq 0) { throw "La lista no tiene repositorios: $listPath" }
    $entries = $allEntries
    if ($RepositorySelection) {
        $selected = @(Read-RepositoryList -Path $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($RepositorySelection) | ForEach-Object { Get-RepositoryKey $_.Repository })
        $entries = @(foreach ($key in $selected) { $allEntries | Where-Object { (Get-RepositoryKey $_.Repository) -eq $key } })
        if ($entries.Count -eq 0) { throw "Ningún repositorio elegido está en la lista: $RepositorySelection" }
    }

    $listStarted = Get-Date
    if ($ReadOnlyMode) {
        $listReportDir = Get-VerifyLogDir
        if (-not $listReportDir) { throw 'No hay ninguna carpeta donde escribir el reporte.' }
    }
    else {
        $listReportDir = Join-Path $Destination 'list-reports'
        New-Item -ItemType Directory -Force -Path $listReportDir | Out-Null
    }
    $stamp = Get-Date -Format 'yyyyMMdd_HHmmss'
    $script:LogFile = Join-Path $listReportDir ("list_{0}_{1}.log" -f $stamp, $(if ($ReadOnlyMode) { $ReadOnlyName } else { 'backup' }))
    Write-Log -Message ("Lista: {0} ({1} repositorios). Destino: {2}" -f $listPath, $entries.Count, $Destination)
    if ($entries.Count -lt $allEntries.Count) { Write-Log -Message "Se procesan $($entries.Count) de los $($allEntries.Count) repositorios de la lista; los demás no se eligieron en esta ejecución." }

    # Avisos antes de empezar. No cambian qué se respalda ni el código de salida.
    $byFolder = @{}
    foreach ($entry in $entries) {
        if ($entry.Repository -notmatch '^https?://[^/?#@]+/[^?#]*[^/?#]') { Write-Log -Level WARN -Message "Esta entrada no es una URL de repositorio y va a fallar: $($entry.Repository)"; continue }
        $folderName = ($entry.Repository.TrimEnd('/') -split '/')[-1] -replace '\.git$', ''
        if ($byFolder.ContainsKey($folderName)) { Write-Log -Level WARN -Message "$($entry.Repository) usa la misma carpeta ($folderName) que $($byFolder[$folderName]): va a fallar. Usá otro destino para uno de los dos." }
        else { $byFolder[$folderName] = $entry.Repository }
    }
    $lastReport = $null
    if (-not $ReadOnlyMode) {
        foreach ($file in @(Get-ChildItem -LiteralPath $listReportDir -Filter 'list_*.json' -File | Sort-Object Name -Descending)) {
            try { $candidate = Get-Content -LiteralPath $file.FullName -Raw -Encoding UTF8 | ConvertFrom-Json } catch { continue }
            if ($candidate.List -eq $listPath -and $candidate.Mode -eq 'Backup') { $lastReport = $candidate; break }
        }
    }
    if ($lastReport) {
        # Los planeados, no solo los procesados: la vez anterior pudo cortarse.
        $before = if ($lastReport.Planned) { @($lastReport.Planned) } else { @($lastReport.Repositories | ForEach-Object { $_.Repository }) }
        $now = @($allEntries | ForEach-Object { $_.Repository })
        foreach ($gone in @($before | Where-Object { $_ -and $_ -notin $now })) { Write-Log -Level WARN -Message "Ya no está en la lista (su backup se conserva, pero no se actualiza): $gone" }
        foreach ($new in @($now | Where-Object { $_ -notin $before })) { Write-Log -Message "Nuevo en la lista: $new" }
        if ($lastReport.PSObject.Properties['ExitCode'] -and $null -eq $lastReport.ExitCode) { Write-Log -Level WARN -Message "La vez anterior la lista se cortó: se habían procesado $(@($lastReport.Repositories).Count) de $(@($before).Count - @($lastReport.NotSelected | Where-Object { $_ }).Count)." }
    }

    if ($NewestFirst -and -not $ReadOnlyMode -and -not $RepositorySelection -and $entries.Count -gt 1) { $entries = @(Sort-NewestFirst -Entries $entries) }

    $listReportPath = Join-Path $listReportDir ("list_{0}{1}.json" -f $stamp, $(if ($ReadOnlyMode) { "_$ReadOnlyName" } else { '' }))
    $listResults = @()
    $i = 0
    foreach ($entry in $entries) {
        $i++
        $script:LastItem = $entry.Repository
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
        if ($Compare) { $childArgs.Compare = $true }
        if ($FastDownload) { $childArgs.FastDownload = $true; $childArgs.ParallelDownloads = $ParallelDownloads }
        if ($NewestFirst) { $childArgs.NewestFirst = $true }
        if ($GitFirst) { $childArgs.GitFirst = $true }

        $entryStarted = Get-Date
        $message = ''
        $global:LASTEXITCODE = $null
        $global:BackupHistoryRewrites = 0
        try {
            # Cada repositorio corre con el mismo script, aislado: si uno falla, sigue el siguiente.
            & $PSCommandPath @childArgs
            $code = if ($null -eq $LASTEXITCODE) { 0 } else { [int]$LASTEXITCODE }
        }
        catch {
            $code = 1
            $message = Hide-UrlCredential $_.Exception.Message
            Write-Log -Level ERROR -Message ("{0}: {1}" -f $entry.Repository, $message)
        }
        $status = switch ($code) { 0 { 'OK' } 2 { if ($Compare) { 'DIFFERENT' } else { 'VERIFY_FAILED' } } default { 'FAILED' } }
        $listResults += [PSCustomObject]@{
            Repository = $entry.Repository
            Provider = $entryProvider
            ExitCode = $code
            Status = $status
            HistoryRewrites = [int]$global:BackupHistoryRewrites
            Message = $message
            StartedAt = $entryStarted.ToString('o')
            FinishedAt = (Get-Date).ToString('o')
        }
        # Después de cada repositorio: si se corta, queda hasta dónde llegó.
        Save-JsonFile -Object (New-ListReport) -Path $listReportPath -Depth 6
    }

    $failed = @($listResults | Where-Object { $_.Status -eq 'FAILED' })
    $verifyFailed = @($listResults | Where-Object { $_.Status -in @('VERIFY_FAILED', 'DIFFERENT') })
    $listExit = if ($failed.Count -gt 0) { 1 } elseif ($verifyFailed.Count -gt 0) { 2 } else { 0 }
    $listReport = New-ListReport -ExitCode $listExit
    Save-JsonFile -Object $listReport -Path $listReportPath -Depth 6

    Write-Log -Message '===== Resumen de la lista ====='
    foreach ($result in $listResults) {
        $level = switch ($result.Status) { 'OK' { 'SUCCESS' } 'DIFFERENT' { 'WARN' } default { 'ERROR' } }
        $note = ''
        if ($result.HistoryRewrites -gt 0) {
            $note = "  <- HISTORIA REESCRITA: $($result.HistoryRewrites) ramas o tags, versión anterior conservada"
            if ($level -eq 'SUCCESS') { $level = 'WARN' }
        }
        Write-Log -Level $level -Message ("{0}  {1} (código {2}){3}" -f $result.Status.PadRight(13), $result.Repository, $result.ExitCode, $note)
    }
    if ($Compare) {
        Write-Log -Level $(if ($listExit) { 'WARN' } else { 'SUCCESS' }) -Message ("Resultado: de {0} repositorios, {1} iguales al servidor, {2} con diferencias{3}." -f $listReport.Total, $listReport.Ok, $listReport.Different, $(if ($listReport.Failed) { " y $($listReport.Failed) que no se pudieron comparar" } else { '' }))
    }
    Write-Log -Message ("Total: {0}; correctos: {1}; con errores: {2}; verificación con errores: {3}. Reporte: {4}" -f $listReport.Total, $listReport.Ok, $listReport.Failed, $listReport.VerifyFailed, $listReportPath)
    Exit-Backup $listExit "lista terminada: $($listReport.Ok) de $($listReport.Total) repositorios correctos"
}

# -----------------------------------------------------------------------------
# 1. IDENTIFICAR REPOSITORIO Y PREPARAR CARPETAS
# -----------------------------------------------------------------------------
# -VerifyOnly trabaja sin red: no consulta la plataforma para detectarla.
$script:Source = Resolve-BackupSource -Repository $Repository -Owner $Owner -Repo $Repo -Provider $Provider -ServerUrl $ServerUrl -Offline:$VerifyOnly -BackupRoot $Destination
$Owner = $script:Source.Namespace
$Repo = $script:Source.Name

if ($script:Source.Provider -eq 'Git' -and -not $ReadOnlyMode) {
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
$CheckpointPath = Join-Path $MetadataDir 'checkpoint.jsonl'
$RunStatePath = Join-Path $MetadataDir 'run-state.json'
$BundlePath = Join-Path $BaseDir "$Repo.bundle"
$BundleReportPath = Join-Path $MetadataDir 'git-bundle-report.json'
$BundleScript = Join-Path $PSScriptRoot 'New-GitBundle.ps1'
$script:RetryCount = $RetryCount
$script:RetryDelaySeconds = $RetryDelaySeconds
$script:Headers = $script:Source.Headers

if ($ReadOnlyMode) {
    $verifyLogDir = Get-VerifyLogDir
    $script:LogFile = if ($verifyLogDir) { Join-Path $verifyLogDir ("{0}_{1}_{2}.log" -f $ReadOnlyName, (Get-Date -Format 'yyyyMMdd_HHmmss'), $Repo) } else { $null }
}
else {
    New-Item -ItemType Directory -Force -Path $ReleaseDir, $LogDir, $MetadataDir | Out-Null
    $script:LogFile = Join-Path $LogDir ("backup_{0}.log" -f (Get-Date -Format 'yyyyMMdd_HHmmss'))
}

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

# El avance de una ejecución cortada es más nuevo que el manifiesto: tiene prioridad.
$resumed = 0
if (Test-Path -LiteralPath $CheckpointPath) {
    foreach ($line in [IO.File]::ReadAllLines($CheckpointPath)) {
        # La última línea puede haber quedado cortada.
        try { $saved = $line | ConvertFrom-Json } catch { continue }
        if ($saved -and $saved.File -and $saved.SHA256) { $PreviousManifest[$saved.File] = $saved; $resumed++ }
    }
    Write-Log -Message "La última ejecución se cortó: hay $resumed archivos ya validados que no llegaron al manifiesto."
}

# -----------------------------------------------------------------------------
# 2. MODO VERIFICACIÓN LOCAL
# -----------------------------------------------------------------------------
if ($VerifyOnly) {
    if (-not (Test-Path -LiteralPath $ManifestPath)) {
        Write-Log -Level ERROR -Message "No existe $ManifestPath. No hay backup que verificar en esa carpeta."
        Exit-Backup 2 'no hay manifiesto para verificar'
    }

    $manifest = if ($resumed -gt 0) { @($PreviousManifest.Values | Sort-Object File) } else { Import-Csv -LiteralPath $ManifestPath }
    $checked = 0
    $bad = 0
    $bundleHashOk = $false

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
            if ($entry.File -eq "$Repo.bundle" -and $entry.SHA256) { $bundleHashOk = $true }
            Write-Log -Level SUCCESS -Message "OK: $($entry.File)"
        }
    }

    if (Test-Path -LiteralPath $BundlePath -PathType Leaf) {
        if (-not (Get-Command git -ErrorAction SilentlyContinue)) {
            $bad++
            Write-Log -Level ERROR -Message 'No se puede verificar el Git bundle: Git no está instalado.'
        }
        else {
            $canRestore = Test-TempSpace -Path $BundlePath
            $bundleCheck = Test-GitBundleFile -Path $BundlePath -SkipRestore:(-not $canRestore)
            if ($bundleCheck.ExitCode -ne 0) {
                $bad++
                Write-Log -Level ERROR -Message ("Git bundle inválido: {0}" -f $bundleCheck.Output)
            }
            elseif ($canRestore) {
                Write-Log -Level SUCCESS -Message "Git bundle: verify, restauración de prueba y fsck correctos ($Repo.bundle)."
            }
            elseif ($bundleHashOk) {
                # Mismo SHA256 que cuando se creó, y en ese momento se restauró en prueba.
                Write-Log -Level WARN -Message "Git bundle: el SHA256 es correcto, pero no se repitió la restauración de prueba porque falta espacio en $([IO.Path]::GetTempPath()). Para hacerla, liberá espacio o cambiá la variable TEMP a otro disco."
            }
            else {
                $bad++
                Write-Log -Level ERROR -Message "Git bundle sin SHA256 en el manifiesto y sin espacio en $([IO.Path]::GetTempPath()) para restaurarlo: no se pudo comprobar."
            }
        }
    }

    Write-Log -Message "Verificación terminada. Revisados: $checked; con errores: $bad."
    if ($script:LogFile) { Write-Log -Message "Log (fuera del backup): $($script:LogFile)" }
    if ($bad -gt 0) { Exit-Backup 2 "la verificación encontró $bad errores" }
    Exit-Backup 0 'verificación correcta'
}

if ($Compare -and -not (Test-Path -LiteralPath $ManifestPath)) {
    Write-Log -Level ERROR -Message "Resultado: no hay un backup para comparar en $BaseDir."
    Exit-Backup 2 'no hay manifiesto para comparar'
}

# Una sola ejecución por carpeta: dos a la vez se borran los .partial entre sí.
# Windows suelta el archivo solo si el proceso muere. Comparar solo lee.
if (-not $Compare) { try {
    $script:RunLock = New-Object IO.FileStream((Join-Path $MetadataDir '.backup.lock'), [IO.FileMode]::OpenOrCreate, [IO.FileAccess]::ReadWrite, [IO.FileShare]::None, 1, [IO.FileOptions]::DeleteOnClose)
}
catch {
    Write-Log -Level ERROR -Message "No se puede usar la carpeta ${BaseDir}: hay otro backup en curso ahí, o no se puede escribir. $($_.Exception.Message)"
    Exit-Backup 1 'la carpeta está en uso por otra ejecución'
} }

# -----------------------------------------------------------------------------
# 2b. LA CARPETA NO DEBE SER DE OTRO REPOSITORIO
# -----------------------------------------------------------------------------
# La carpeta se llama como el repositorio: dos repos con el mismo nombre (de otro
# dueño u otra plataforma) se mezclarían. Los reportes anteriores a esta versión
# no guardan Server, y entonces eran de github.com.
# El reporte se escribe al final; run-state.json, al empezar: cubre una primera
# ejecución cortada y un reporte que no se puede leer.
foreach ($previousReportPath in @((Join-Path $MetadataDir 'backup-report.json'), $RunStatePath)) {
    if (-not (Test-Path -LiteralPath $previousReportPath)) { continue }
    try { $previousReport = Get-Content -LiteralPath $previousReportPath -Raw -Encoding UTF8 | ConvertFrom-Json }
    catch {
        $previousReport = $null
        Write-Log -Level WARN -Message "No se pudo leer $previousReportPath para confirmar de qué repositorio es la carpeta."
    }
    if ($previousReport -and $previousReport.Repository) {
        $previousServer = if ($previousReport.Server) { ([string]$previousReport.Server).Replace($script:FormatMark, '') -replace '://[^/]*@', '://' } else { 'https://github.com' }
        $sameRepo = ([string]$previousReport.Repository -eq $script:Source.FullPath) -and ($previousServer.TrimEnd('/') -eq $script:Source.Server.TrimEnd('/'))
        if (-not $sameRepo) {
            Write-Log -Level ERROR -Message ("La carpeta {0} ya tiene el backup de {1} ({2}). Usá otra carpeta de destino para {3} ({4})." -f $BaseDir, $previousReport.Repository, $previousServer, $script:Source.FullPath, $script:Source.Server)
            Exit-Backup 1 'la carpeta es de otro repositorio'
        }
    }
}

# -----------------------------------------------------------------------------
# 2c. MODO COMPARACIÓN CON EL SERVIDOR
# -----------------------------------------------------------------------------
if ($Compare) {
    try { $difference = Compare-WithServer }
    catch {
        Write-Log -Level ERROR -Message "Resultado: no se pudo comparar. $($_.Exception.Message)"
        Exit-Backup 1 'no se pudo comparar con el servidor'
    }
    if ($script:LogFile) { Write-Log -Message "Log (fuera del backup): $($script:LogFile)" }
    if ($difference) { Exit-Backup 2 'hay diferencias con el servidor' }
    Exit-Backup 0 'el backup tiene todo lo publicado'
}

Start-RunState

# -----------------------------------------------------------------------------
# 3. CONSULTAR RELEASES CON RETRY
# -----------------------------------------------------------------------------
Set-LastItem 'consulta de releases'
try {
    $AllReleases = @(Get-SourceReleases -Source $script:Source)
}
catch {
    Write-Log -Level ERROR -Message "No se pudieron consultar los releases: $($_.Exception.Message)"
    Exit-Backup 1 'no se pudieron consultar los releases'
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
Move-FileAtomic -Source $indexTemp -Destination $indexPath

# Recién acá: si el repositorio no existe, la consulta de arriba ya cortó.
if ($GitFirst) { Backup-GitHistory }

# -----------------------------------------------------------------------------
# 4. DESCARGAR ASSETS Y ARCHIVOS FUENTE
# -----------------------------------------------------------------------------
$folderMap = Get-ReleaseFolderMap -Releases $AllReleases
[long]$pendingBytes = 0
foreach ($release in $AllReleases) {
    $assetsFolder = Join-Path (Join-Path $ReleaseDir $folderMap[[BitConverter]::ToString([Text.Encoding]::UTF8.GetBytes([string]$release.TagName))].Name) 'assets'
    foreach ($asset in @($release.Assets | Where-Object { $_.Size })) {
        $path = Join-Path $assetsFolder $asset.Name
        if (-not (Test-Path -LiteralPath $path -PathType Leaf) -or (Get-Item -LiteralPath $path).Length -ne [long]$asset.Size) { $pendingBytes += [long]$asset.Size }
    }
}
if ($pendingBytes -gt 0) { Write-Log -Message ('Por descargar: {0:N1} MB, sin contar el código fuente ni Git, que no informan su tamaño.' -f ($pendingBytes / 1MB)) }
try { Assert-FreeSpace -Needed $pendingBytes -For 'los archivos de releases' }
catch {
    Write-Log -Level ERROR -Message $_.Exception.Message
    Exit-Backup 1 'no hay espacio suficiente en el disco'
}
$origins = @{}
$plan = New-Object System.Collections.Generic.List[object]
foreach ($release in $AllReleases) {
    $tag = $release.TagName
    $downloads = New-Object System.Collections.Generic.List[object]
    $place = $folderMap[[BitConverter]::ToString([Text.Encoding]::UTF8.GetBytes([string]$tag))]
    $folder = Join-Path $ReleaseDir $place.Name
    # Una versión anterior pudo mezclar dos tags en esta carpeta: si lo último que
    # se guardó era del otro, sus hashes no sirven para dar nada por válido.
    $trustPrevious = $true
    if ($place.Shared) {
        try { $trustPrevious = ((Get-Content -LiteralPath (Join-Path $folder 'release-info.json') -Raw -Encoding UTF8 | ConvertFrom-Json).tag_name -ceq $tag) } catch { $trustPrevious = $false }
    }
    $origin = { param($Id, $Name, $Url) [PSCustomObject]@{ ReleaseTag = $tag; ReleaseId = $release.Raw.id; AssetId = $Id; AssetName = $Name; Url = $Url } }
    $assetsFolder = Join-Path $folder 'assets'

    foreach ($asset in @($release.Assets)) {
        if (-not $asset.Url -or $asset.Url -notmatch '^https?://') {
            Write-Log -Level WARN -Message "Asset sin URL http(s) de descarga, se omite: $tag/$($asset.Name)"
            continue
        }
        $path = Join-Path $assetsFolder $asset.Name
        $origins[$path] = & $origin $asset.Id $asset.PublishedName $asset.Url
        $relative = $path.Substring($BaseDir.Length + 1)
        $previousDigest = if ($trustPrevious -and $PreviousManifest.ContainsKey($relative)) { $PreviousManifest[$relative].SHA256 } else { $null }
        $downloads.Add([PSCustomObject]@{ Done = $false; Arguments = @{ Url = $asset.Url; Path = $path; Operation = "Asset $tag/$($asset.Name)"; ExpectedSize = $asset.Size; ExpectedDigest = $asset.Digest; PreviousDigest = $previousDigest; Optional = [bool]$asset.Optional } })
    }

    foreach ($archive in @($release.Sources)) {
        if (-not $archive.Url -or $archive.Url -notmatch '^https?://') {
            Write-Log -Level WARN -Message "Archivo fuente sin URL http(s), se omite: $tag/$($archive.FileName)"
            continue
        }
        $sourcePath = Join-Path $folder $archive.FileName
        $origins[$sourcePath] = & $origin $null $archive.FileName $archive.Url
        $relativeSource = $sourcePath.Substring($BaseDir.Length + 1)
        $label = 'Source ' + ($archive.FileName -replace '^source-code\.', '').ToUpperInvariant()
        $previousDigest = if ($trustPrevious -and $PreviousManifest.ContainsKey($relativeSource)) { $PreviousManifest[$relativeSource].SHA256 } else { $null }
        $downloads.Add([PSCustomObject]@{ Done = $false; Arguments = @{ Url = $archive.Url; Path = $sourcePath; Operation = "$label $tag"; IsArchive = $true; PreviousDigest = $previousDigest } })
    }
    $releaseInfo = Join-Path $folder 'release-info.json'
    $origins[$releaseInfo] = & $origin $null 'release-info.json' $null
    $plan.Add([PSCustomObject]@{ Release = $release; Folder = $folder; InfoPath = $releaseInfo; Downloads = $downloads })
}

if ($NewestFirst -and $plan.Count -gt 1) {
    $plan.Reverse()
    Write-Log -Message "Se empieza por el release más nuevo: $($plan[0].Release.TagName)"
}

if ($FastDownload) {
    if ($script:Source.Provider -eq 'GitHub') { Invoke-FastDownload -Items @($plan | ForEach-Object { $_.Downloads }) -Parallel $ParallelDownloads }
    else { Write-Log -Message "La descarga rápida se usa solo con GitHub: los archivos de $($script:Source.ProviderName) se bajan de a uno." }
}

$index = 0
foreach ($entry in $plan) {
    $index++
    $release = $entry.Release
    $folder = $entry.Folder
    New-Item -ItemType Directory -Force -Path (Join-Path $folder 'assets') | Out-Null

    Write-Log -Message "Release [$index/$($AllReleases.Count)]: $($release.TagName)"

    foreach ($download in $entry.Downloads) {
        if ($download.Done) { continue }
        $arguments = $download.Arguments
        Invoke-VerifiedDownload @arguments
    }

    $releaseInfo = $entry.InfoPath
    $releaseTemp = "$releaseInfo.partial"
    $release.Raw | ConvertTo-Json -Depth 40 | Set-Content -LiteralPath $releaseTemp -Encoding UTF8
    Move-FileAtomic -Source $releaseTemp -Destination $releaseInfo
    # Se reescribe en cada ejecución: sin registrarlo, el manifiesto conserva el
    # hash viejo y -VerifyOnly lo da por dañado cuando cambia el contador de descargas.
    $infoHash = Get-Sha256 -Path $releaseInfo
    Add-Result -File $releaseInfo -Status 'METADATA_SAVED' -LocalSHA256 $infoHash -RemoteSHA256 '' -Message 'Datos del release guardados.'
    Save-Checkpoint -Path $releaseInfo -LocalSHA256 $infoHash
}

# -----------------------------------------------------------------------------
# 5. GIT MIRROR Y BUNDLE
# -----------------------------------------------------------------------------
if (-not $GitFirst) { Backup-GitHistory }

# -----------------------------------------------------------------------------
# 6. MANIFIESTO SHA256 (solo archivos finales; excluye logs y manifiesto)
# -----------------------------------------------------------------------------
Set-LastItem 'manifiesto SHA256'
Write-Log -Message 'Generando manifiesto SHA256.'
$manifestRows = @()
$resultByPath = @{}
foreach ($result in $script:Results) {
    $resultByPath[$result.File] = $result
}
# Un .partial suelto es un resto de un corte, no un archivo validado.
$filesToManifest = @(Get-ChildItem -LiteralPath $ReleaseDir -File -Recurse | Where-Object { $_.Extension -ne '.partial' -or $resultByPath.ContainsKey($_.FullName) })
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

    # De dónde salió cada archivo. Si el release ya no está publicado, lo que decía el manifiesto anterior.
    $from = if ($origins.ContainsKey($_.FullName)) { $origins[$_.FullName] } else { $priorManifest }

    $manifestRows += [PSCustomObject]@{
        File         = $relative
        Size         = $_.Length
        SHA256       = $expectedHash
        ActualSHA256 = $hash
        RemoteSHA256 = $remoteHash
        Verified     = $verification
        LastChecked  = (Get-Date).ToString('o')
        ReleaseTag   = $from.ReleaseTag
        ReleaseId    = $from.ReleaseId
        AssetId      = $from.AssetId
        AssetName    = $from.AssetName
        Url          = $from.Url
    }
}

# Keep the missing bundle's last known row so -VerifyOnly keeps reporting it.
if (-not (Test-Path -LiteralPath $BundlePath -PathType Leaf) -and $PreviousManifest.ContainsKey("$Repo.bundle")) {
    $manifestRows += $PreviousManifest["$Repo.bundle"]
}

$manifestTemp = "$ManifestPath.partial"
$manifestRows | Export-Csv -LiteralPath $manifestTemp -NoTypeInformation -Encoding UTF8
Move-FileAtomic -Source $manifestTemp -Destination $ManifestPath
# El manifiesto ya incluye todo: el avance no hace más falta.
if (Test-Path -LiteralPath $CheckpointPath) { Remove-Item -LiteralPath $CheckpointPath -Force }

# -----------------------------------------------------------------------------
# 7. REPORTE Y RESUMEN
# -----------------------------------------------------------------------------
$report = [PSCustomObject]@{
    Repository = $script:Source.FullPath
    Provider = $script:Source.Provider
    Server = $script:Source.Server + $script:FormatMark
    StartedAt = $script:StartedAt.ToString('o')
    FinishedAt = (Get-Date).ToString('o')
    Releases = $AllReleases.Count
    Files = $manifestRows.Count
    Failures = $script:Failures.Count
    HistoryRewrites = $script:HistoryRewrites.ToArray()
    OtherRefsKept = $script:OtherRefsKept
    Results = $script:Results.ToArray()
    Errors = $script:Failures.ToArray()
}
$reportPath = Join-Path $MetadataDir 'backup-report.json'
Save-JsonFile -Object $report -Path $reportPath -Depth 10

$totalSize = (Get-ChildItem -LiteralPath $ReleaseDir -File -Recurse | Measure-Object -Property Length -Sum).Sum
Write-Log -Message "Finalizado. Releases: $($AllReleases.Count); archivos: $($manifestRows.Count); tamaño: $([math]::Round($totalSize / 1GB, 2)) GB; errores: $($script:Failures.Count)."
Write-Log -Message "Manifiesto: $ManifestPath"
Write-Log -Message "Reporte: $reportPath"
Write-Log -Message "Log: $script:LogFile"

# La lista de repositorios lee este número al terminar cada uno.
$global:BackupHistoryRewrites = $script:HistoryRewrites.Count
if ($script:HistoryRewrites.Count -gt 0) {
    Write-Log -Level WARN -Message ("HISTORIA REESCRITA EN EL SERVIDOR: {0} ramas o tags. La versión anterior quedó conservada; ver {1}" -f $script:HistoryRewrites.Count, (Join-Path $BaseDir 'HISTORIA-REESCRITA.txt'))
}

if ($script:Failures.Count -gt 0) {
    Write-Log -Level WARN -Message 'El backup terminó con errores. Revisá backup-report.json y el log.'
    Exit-Backup 1 "terminó con $($script:Failures.Count) errores"
}

Write-Log -Level SUCCESS -Message 'BACKUP COMPLETADO SIN ERRORES.'
Exit-Backup 0 'backup completado'
}
catch {
    $script:ExitCode = 1
    $script:ExitReason = "error no previsto: $($_.Exception.Message)"
    throw
}
finally {
    Write-RunClosure
    if ($script:RunLock) { $script:RunLock.Dispose() }
}
