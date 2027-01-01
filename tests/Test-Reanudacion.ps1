param(
    # Script a probar. Por defecto, el de la carpeta de arriba.
    [string]$ScriptPath = (Join-Path (Split-Path -Parent $PSScriptRoot) 'Backup-GitHub.ps1'),
    # Conserva la carpeta temporal de la prueba.
    [switch]$Keep,
    # Uso interno: el mismo archivo hace de servidor en otro proceso.
    [switch]$Serve,
    [int]$Port,
    [string]$Work
)

# Prueba de corte y reanudación de Backup-GitHub.ps1, sin internet.
#
# Levanta en 127.0.0.1 un servidor con la API de Gitea, que no publica hashes: el
# caso más exigente para reanudar. Mata el proceso de backup tres veces, en puntos
# distintos (como un corte de luz o el botón Cancelar), y después lo deja terminar.
# Solo escribe en una carpeta temporal propia. No prueba la parte de Git.
#
# Código de salida: 0 = todo bien, 1 = algo falló.

$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'

$Releases = @(
    @{ Tag = 'v1'; Date = '2026-01-01T12:00:00Z'; Assets = @('uno.bin', 'dos.bin', 'tres.bin') },
    @{ Tag = 'v2'; Date = '2026-01-02T12:00:00Z'; Assets = @('cuatro.bin') },
    @{ Tag = 'v3'; Date = '2026-01-03T12:00:00Z'; Assets = @('cinco.bin', 'seis.bin') }
)
# La primera vez que se piden, se mandan a medias y quedan colgados: ahí se corta.
$CutPoints = @('/dl/v1/dos.bin', '/archive/v2.zip', '/dl/v3/seis.bin')

function Get-Body([string]$Path) {
    # Contenido fijo para cada ruta: el servidor y la prueba calculan lo mismo.
    $seed = [Text.Encoding]::UTF8.GetBytes($Path)
    $data = New-Object byte[] 60000
    for ($i = 0; $i -lt $data.Length; $i++) { $data[$i] = ($seed[$i % $seed.Length] + $i) -band 0xFF }
    if ($Path -notmatch '\.(zip|tar\.gz)$') { return , $data }
    Add-Type -AssemblyName System.IO.Compression
    $memory = New-Object IO.MemoryStream
    if ($Path -match '\.zip$') {
        $zip = New-Object IO.Compression.ZipArchive($memory, [IO.Compression.ZipArchiveMode]::Create, $true)
        $entry = $zip.CreateEntry('codigo/archivo.bin')
        $entry.LastWriteTime = [DateTimeOffset]'2026-01-01T00:00:00Z'
        $stream = $entry.Open(); $stream.Write($data, 0, $data.Length); $stream.Dispose(); $zip.Dispose()
    }
    else {
        $gzip = New-Object IO.Compression.GZipStream($memory, [IO.Compression.CompressionMode]::Compress, $true)
        $gzip.Write($data, 0, $data.Length); $gzip.Dispose()
    }
    return , $memory.ToArray()
}

# -----------------------------------------------------------------------------
# Servidor (otro proceso)
# -----------------------------------------------------------------------------
if ($Serve) {
    $base = "http://127.0.0.1:$Port/prueba/app"
    $id = 0
    $json = ConvertTo-Json -Depth 6 -InputObject @($Releases | ForEach-Object {
        $tag = $_.Tag; $id++
        [PSCustomObject]@{
            id = $id; tag_name = $tag; name = $tag; published_at = $_.Date; created_at = $_.Date
            zipball_url = "$base/archive/$tag.zip"; tarball_url = "$base/archive/$tag.tar.gz"
            assets = @($_.Assets | ForEach-Object { [PSCustomObject]@{ id = ($id * 100); name = $_; size = 60000; browser_download_url = "$base/dl/$tag/$_" } })
        }
    })
    $stalled = @{}
    $listener = New-Object Net.Sockets.TcpListener([Net.IPAddress]::Loopback, $Port)
    $listener.Start()
    while ($true) {
        $client = $listener.AcceptTcpClient()
        try {
            $stream = $client.GetStream()
            $reader = New-Object IO.StreamReader($stream, [Text.Encoding]::ASCII)
            $target = ([string]$reader.ReadLine() -split ' ')[1]
            while ($reader.ReadLine()) { }
            if (-not $target) { continue }
            $path = ($target -split '\?')[0] -replace '^/prueba/app', ''
            [IO.File]::AppendAllText((Join-Path $Work 'pedidos.txt'), "$path`n")
            $body = if ($path -like '/api/*') { [Text.Encoding]::UTF8.GetBytes($(if ($target -match '[?&]page=1(&|$)') { $json } else { '[]' })) } else { Get-Body $path }
            $head = [Text.Encoding]::ASCII.GetBytes("HTTP/1.1 200 OK`r`nContent-Type: application/json`r`nContent-Length: $($body.Length)`r`nConnection: close`r`n`r`n")
            $stream.Write($head, 0, $head.Length)
            if ($path -in $CutPoints -and -not $stalled[$path]) {
                $stalled[$path] = $true
                $stream.Write($body, 0, [int]($body.Length / 2)); $stream.Flush()
                [IO.File]::AppendAllText((Join-Path $Work 'colgados.txt'), "$path`n")
                # Espera a que el cliente desaparezca.
                $limit = (Get-Date).AddSeconds(60)
                while ((Get-Date) -lt $limit -and -not ($client.Client.Poll(100000, [Net.Sockets.SelectMode]::SelectRead) -and $client.Client.Available -eq 0)) { }
            }
            else { $stream.Write($body, 0, $body.Length); $stream.Flush() }
        }
        catch { }
        finally { $client.Close() }
    }
}

# -----------------------------------------------------------------------------
# Prueba
# -----------------------------------------------------------------------------
$script:Failed = 0
function Assert-That([bool]$Condition, [string]$Message) {
    if ($Condition) { Write-Host "  OK     $Message" -ForegroundColor Green }
    else { $script:Failed++; Write-Host "  FALLA  $Message" -ForegroundColor Red }
}

function Start-Hidden([string[]]$Arguments) {
    $psi = New-Object Diagnostics.ProcessStartInfo
    $psi.FileName = (Get-Process -Id $PID).Path
    $psi.Arguments = '-NoProfile -NonInteractive -ExecutionPolicy Bypass -File ' + (($Arguments | ForEach-Object { if ($_ -match '^-[A-Za-z]+$') { $_ } else { '"' + $_ + '"' } }) -join ' ')
    $psi.UseShellExecute = $false
    $psi.CreateNoWindow = $true
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $process = [Diagnostics.Process]::Start($psi)
    # Se lee la salida para que el proceso no se trabe al llenarla.
    $process | Add-Member -NotePropertyName OutText -NotePropertyValue $process.StandardOutput.ReadToEndAsync()
    $process | Add-Member -NotePropertyName ErrText -NotePropertyValue $process.StandardError.ReadToEndAsync()
    return $process
}

function Invoke-Backup([string[]]$Extra = @()) {
    $process = Start-Hidden ($backupArgs + $Extra)
    if (-not $process.WaitForExit(120000)) { $process.Kill(); throw 'El backup tardó más de dos minutos.' }
    $process.WaitForExit()
    return $process
}

function Get-Lines([string]$Name) {
    $file = Join-Path $Work $Name
    if (-not (Test-Path -LiteralPath $file)) { return @() }
    return @([IO.File]::ReadAllLines($file) | Where-Object { $_ })
}

function Get-Hash256([byte[]]$Bytes) {
    $sha = [Security.Cryptography.SHA256]::Create()
    try { return [BitConverter]::ToString($sha.ComputeHash($Bytes)).Replace('-', '').ToLowerInvariant() } finally { $sha.Dispose() }
}

function Get-WrongFile {
    # Archivos con nombre definitivo que no tienen el contenido que corresponde.
    foreach ($relative in $expected.Keys) {
        $file = Join-Path $releasesDir $relative
        if ((Test-Path -LiteralPath $file) -and (Get-Hash256 ([IO.File]::ReadAllBytes($file))) -ne $expected[$relative]) { $relative }
    }
}

if (-not (Test-Path -LiteralPath $ScriptPath -PathType Leaf)) { throw "No se encontró el script a probar: $ScriptPath" }
$ScriptPath = (Resolve-Path -LiteralPath $ScriptPath).ProviderPath
$Work = Join-Path ([IO.Path]::GetTempPath()) ('ghb-test-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
New-Item -ItemType Directory -Path $Work | Out-Null
$destination = Join-Path $Work 'con espacio'
$releasesDir = Join-Path (Join-Path $destination 'app') 'releases'
$probe = New-Object Net.Sockets.TcpListener([Net.IPAddress]::Loopback, 0)
$probe.Start(); $Port = $probe.LocalEndpoint.Port; $probe.Stop()

$sep = [IO.Path]::DirectorySeparatorChar
$expected = @{}
foreach ($release in $Releases) {
    $folder = '{0}_{1}' -f $release.Date.Substring(0, 10), $release.Tag
    foreach ($asset in $release.Assets) { $expected["$folder${sep}assets$sep$asset"] = Get-Hash256 (Get-Body "/dl/$($release.Tag)/$asset") }
    foreach ($kind in 'zip', 'tar.gz') { $expected["$folder${sep}source-code.$kind"] = Get-Hash256 (Get-Body "/archive/$($release.Tag).$kind") }
}

Write-Host "Script:  $ScriptPath"
Write-Host "Prueba:  $Work"
$server = $null
try {
    $server = Start-Hidden @($PSCommandPath, '-Serve', '-Port', "$Port", '-Work', $Work)
    $limit = (Get-Date).AddSeconds(30)
    while ($true) {
        try { $test = New-Object Net.Sockets.TcpClient('127.0.0.1', $Port); $test.Close(); break }
        catch { if ((Get-Date) -gt $limit -or $server.HasExited) { throw 'El servidor de prueba no arrancó.' }; Start-Sleep -Milliseconds 200 }
    }
    $backupArgs = @($ScriptPath, '-Repository', "http://127.0.0.1:$Port/prueba/app", '-Provider', 'Gitea', '-ServerUrl', "http://127.0.0.1:$Port", '-Destination', $destination, '-SkipGitMirror', '-RetryDelaySeconds', '1')

    $number = 0
    foreach ($point in $CutPoints) {
        $number++
        Write-Host "`nCorte $number, a mitad de $point"
        $process = Start-Hidden $backupArgs
        $limit = (Get-Date).AddSeconds(60)
        while ($point -notin (Get-Lines 'colgados.txt')) {
            if ($process.HasExited) { throw "El backup terminó antes del corte (código $($process.ExitCode)). $($process.OutText.Result) $($process.ErrText.Result)" }
            if ((Get-Date) -gt $limit) { throw 'El backup no llegó al punto de corte.' }
            Start-Sleep -Milliseconds 50
        }
        Start-Sleep -Milliseconds 300
        $process.Kill(); $process.WaitForExit()
        Assert-That (@(Get-WrongFile).Count -eq 0) 'ningún archivo definitivo quedó incompleto'
        # Dos ejecuciones en el mismo segundo compartirían el nombre del log.
        Start-Sleep -Milliseconds 1100
    }

    Write-Host "`nReanudación"
    $process = Invoke-Backup
    Assert-That ($process.ExitCode -eq 0) "termina sin errores (código $($process.ExitCode))"
    $missing = @($expected.Keys | Where-Object { -not (Test-Path -LiteralPath (Join-Path $releasesDir $_)) })
    Assert-That ($missing.Count -eq 0 -and @(Get-WrongFile).Count -eq 0) "están los $($expected.Count) archivos, con el contenido correcto"
    Assert-That (@(Get-ChildItem -LiteralPath $destination -Recurse -File -Force | Where-Object { $_.Name -like '*.partial' }).Count -eq 0) 'no quedan descargas a medias'

    $repeated = @(Get-Lines 'pedidos.txt' | Where-Object { $_ -notlike '/api/*' } | Group-Object | Where-Object { $_.Count -gt $(if ($_.Name -in $CutPoints) { 2 } else { 1 }) })
    Assert-That ($repeated.Count -eq 0) "no se bajó de nuevo nada ya validado$(if ($repeated.Count) { ': ' + (($repeated | ForEach-Object { '{0} ({1} veces)' -f $_.Name, $_.Count }) -join ', ') })"

    $manifestPath = Join-Path (Join-Path $destination 'app') 'SHA256-MANIFEST.csv'
    $manifest = @{}
    if (Test-Path -LiteralPath $manifestPath) { Import-Csv -LiteralPath $manifestPath | ForEach-Object { $manifest[$_.File] = $_.SHA256 } }
    $bad = @($expected.Keys | Where-Object { $manifest["releases$sep$_"] -ne $expected[$_] })
    Assert-That ($bad.Count -eq 0) 'el manifiesto tiene el hash correcto de cada archivo'

    $logs = @(Get-ChildItem -LiteralPath (Join-Path (Join-Path $destination 'app') 'logs') -Filter 'backup_*.log' | Sort-Object Name)
    $open = @($logs | Where-Object { @(Get-Content -LiteralPath $_.FullName -Encoding UTF8)[-1] -notmatch '^\d{4}-\d\d-\d\d \d\d:\d\d:\d\d \[\w+\] FIN\. Código: .+; motivo: .+; último ítem: .+' })
    Assert-That ($logs.Count -eq 4 -and $open.Count -eq 0) "los $($logs.Count) logs terminan con fecha, código, motivo y último ítem$(if ($open.Count) { " (sin cerrar: $($open.Count))" })"

    Write-Host "`nDespués de reanudar"
    $before = @(Get-Lines 'pedidos.txt' | Where-Object { $_ -notlike '/api/*' }).Count
    $process = Invoke-Backup
    $after = @(Get-Lines 'pedidos.txt' | Where-Object { $_ -notlike '/api/*' }).Count
    Assert-That ($process.ExitCode -eq 0 -and $after -eq $before) "otra corrida no baja nada (código $($process.ExitCode), descargas: $($after - $before))"
    $process = Invoke-Backup @('-VerifyOnly')
    Assert-That ($process.ExitCode -eq 0) "-VerifyOnly da todo bien (código $($process.ExitCode))"
}
catch {
    $script:Failed++
    Write-Host "  FALLA  $($_.Exception.Message)" -ForegroundColor Red
}
finally {
    if ($server -and -not $server.HasExited) { $server.Kill() }
    if ($Keep) { Write-Host "`nSe conserva $Work" }
    else { Remove-Item -LiteralPath $Work -Recurse -Force -ErrorAction SilentlyContinue }
}

if ($script:Failed -gt 0) { Write-Host "`nRESULTADO: $($script:Failed) comprobaciones fallaron." -ForegroundColor Red; exit 1 }
Write-Host "`nRESULTADO: TODO BIEN." -ForegroundColor Green
exit 0
