param(
    # Carpeta con los scripts a probar. Por defecto, la de arriba.
    [string]$ScriptDir = (Split-Path -Parent $PSScriptRoot),
    # Conserva la carpeta temporal de la prueba.
    [switch]$Keep,
    # Uso interno: el mismo archivo hace de servidor en otro proceso.
    [switch]$Serve,
    [int]$Port,
    [string]$Work
)

# Prueba sin internet de las consultas al servidor, con una API simulada en 127.0.0.1:
#
#   - Páginas de releases de GitHub: que no falte ninguno y que no se pidan páginas de
#     más, porque GitHub permite 60 consultas por hora sin cuenta.
#   - Límite de consultas agotado: cuánto espera y qué avisa.
#   - Un token dentro de una URL (https://TOKEN@servidor/...): que no quede escrito en
#     ningún lado. El de la prueba es inventado.
#   - Empezar por lo más reciente (-NewestFirst): en qué orden se baja, y que el backup
#     quede igual que en el orden normal. Lo mismo con Git antes que los releases (-GitFirst).
#
# Usa las funciones reales de los scripts. Solo escribe en una carpeta temporal propia.
#
# Código de salida: 0 = todo bien, 1 = algo falló.

$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
$Token = 'ghp_INVENTADO0123456789abcdefghijklmnop'

# -----------------------------------------------------------------------------
# Servidor (otro proceso). La ruta dice el caso: /completo/250/releases?page=2
# -----------------------------------------------------------------------------
if ($Serve) {
    $note = 'Corrección de ñandú, "comillas" y 日本 🎉. ' * 600
    $failed = @{}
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
            [IO.File]::AppendAllText((Join-Path $Work 'pedidos.txt'), "$target`n")
            $status = '200 OK'; $extra = ''; $body = '[]'
            if ($target -match '^/(\w+)/(\d+)/releases.*[?&]page=(\d+)') {
                $case = $Matches[1]; $total = [int]$Matches[2]; $page = [int]$Matches[3]
                # Con "incompleto", GitHub devuelve menos de 100 aunque haya otra página.
                $size = if ($case -eq 'incompleto') { 97 } else { 100 }
                $first = ($page - 1) * $size + 1
                $last = [Math]::Min($total, $page * $size)
                if ($first -le $last) {
                    $body = ConvertTo-Json -Compress -Depth 5 -InputObject @($first..$last | ForEach-Object {
                        [PSCustomObject]@{ id = $_; tag_name = "v$_"; name = "Versión $_"; draft = $false; published_at = '2026-01-02T03:04:05Z'; body = $(if ($case -eq 'grande') { $note } else { 'ñ' }); assets = @([PSCustomObject]@{ id = $_; name = 'año.zip'; size = 5; digest = $null }) }
                    })
                }
                if ($last -lt $total -and $case -ne 'sinlink') { $extra = "Link: <http://127.0.0.1:$Port/x?page=$($page + 1)>; rel=`"next`", <http://127.0.0.1:$Port/x?page=9>; rel=`"last`"`r`n" }
                if ($case -in @('agotado', 'temporal') -and -not $failed[$case]) {
                    $failed[$case] = $true
                    $status = '403 Forbidden'
                    $body = if ($case -eq 'agotado') { '{"message":"API limit"}' } else { '{"message":"You have exceeded a secondary rate limit."}' }
                    $extra = if ($case -eq 'agotado') { "X-RateLimit-Remaining: 0`r`nX-RateLimit-Reset: $([DateTimeOffset]::UtcNow.ToUnixTimeSeconds() + 1500)`r`n" } else { '' }
                }
                if ($case -eq 'prohibido') { $status = '403 Forbidden'; $body = '{"message":"Forbidden"}' }
            }
            # Una lista con fechas desordenadas. El número final es el del release más nuevo.
            if ($target -match '^/api/v1/repos/orden/(\w+)/releases\?limit=(10|50&page=1)$') {
                $name = $Matches[1]
                $dates = switch ($name) { 'viejo' { '2023-01-01', '2024-01-01' } 'nuevo' { '2022-01-01', '2026-12-01' } 'medio' { '2025-06-01', '2026-02-01' } default { @() } }
                $n = 0
                $body = ConvertTo-Json -Compress -Depth 5 -InputObject @($dates | ForEach-Object { $n++; [PSCustomObject]@{ id = $n; tag_name = "v$n"; name = "v$n"; draft = $false; prerelease = $false; created_at = "${_}T10:00:00Z"; published_at = "${_}T10:00:00Z"; zipball_url = $null; tarball_url = $null; assets = @([PSCustomObject]@{ id = $n; name = 'datos.bin'; size = 5; browser_download_url = "http://127.0.0.1:$Port/archivo/$name/v$n" }) } })
            }
            if ($target -like '/archivo/*') { $body = $target.Substring($target.Length - 5) }
            $bytes = [Text.Encoding]::UTF8.GetBytes($body)
            $head = [Text.Encoding]::ASCII.GetBytes("HTTP/1.1 $status`r`nContent-Type: application/json; charset=utf-8`r`n${extra}Content-Length: $($bytes.Length)`r`nConnection: close`r`n`r`n")
            $stream.Write($head, 0, $head.Length); $stream.Write($bytes, 0, $bytes.Length); $stream.Flush()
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
    $process | Add-Member -NotePropertyName OutText -NotePropertyValue $process.StandardOutput.ReadToEndAsync()
    $process | Add-Member -NotePropertyName ErrText -NotePropertyValue $process.StandardError.ReadToEndAsync()
    return $process
}

function Get-RequestCount { return @([IO.File]::ReadAllLines((Join-Path $Work 'pedidos.txt')) | Where-Object { $_ -match '/releases' }).Count }

function Get-TestReleases([string]$Case, [int]$Total) {
    # Devuelve los releases y cuántas consultas costaron.
    $source = [PSCustomObject]@{ Provider = 'GitHub'; ProviderName = 'GitHub'; ApiBase = "http://127.0.0.1:$Port/$Case/$Total"; Headers = @{ 'User-Agent' = 'prueba' } }
    $script:Source = $source
    $script:LogLines = @(); $script:Slept = @()
    $before = Get-RequestCount
    $found = Get-PagedResults -Source $source -UrlForPage { param($p) "$($Source.ApiBase)/releases?per_page=100&page=$p" }
    return [PSCustomObject]@{ Items = @($found); Requests = (Get-RequestCount) - $before }
}

$Work = Join-Path ([IO.Path]::GetTempPath()) ('ghb-consultas-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
New-Item -ItemType Directory -Path $Work | Out-Null
$probe = New-Object Net.Sockets.TcpListener([Net.IPAddress]::Loopback, 0)
$probe.Start(); $Port = $probe.LocalEndpoint.Port; $probe.Stop()
$server = $null
try {
    [IO.File]::WriteAllText((Join-Path $Work 'pedidos.txt'), '')
    $server = Start-Hidden @($PSCommandPath, '-Serve', '-Port', $Port, '-Work', $Work)
    $limit = (Get-Date).AddSeconds(30)
    while ($true) {
        try { $client = New-Object Net.Sockets.TcpClient('127.0.0.1', $Port); $client.Close(); break }
        catch { if ((Get-Date) -gt $limit -or $server.HasExited) { throw 'No arrancó el servidor de la prueba.' }; Start-Sleep -Milliseconds 200 }
    }

    # Las funciones reales, sin ejecutar el resto del script.
    foreach ($name in 'Backup-GitHub.ps1', 'BackupProviders.ps1') {
        $tree = [Management.Automation.Language.Parser]::ParseFile((Join-Path $ScriptDir $name), [ref]$null, [ref]$null)
        foreach ($function in $tree.EndBlock.Statements | Where-Object { $_ -is [Management.Automation.Language.FunctionDefinitionAst] }) { . ([scriptblock]::Create($function.Extent.Text)) }
    }
    $script:RetryCount = 3; $script:RetryDelaySeconds = 1; $script:MaxServerWait = 3900; $script:WebLimits = @{ TimeoutSec = 60 }
    # Se anota lo que escribiría y lo que esperaría, sin esperar.
    function Write-Log { param([string]$Message, [string]$Level = 'INFO') $script:LogLines += (Hide-UrlCredential $Message) }
    function Start-Sleep { param($Seconds, $Milliseconds) $script:Slept += [int]$Seconds }

    foreach ($case in @(@('completo', 0, 1), @('completo', 6, 1), @('completo', 100, 2), @('completo', 250, 3), @('incompleto', 250, 3), @('sinlink', 250, 3))) {
        $r = Get-TestReleases $case[0] $case[1]
        $ids = @($r.Items | ForEach-Object { $_.id } | Sort-Object -Unique)
        $detail = switch ($case[0]) { 'incompleto' { ' con páginas incompletas' } 'sinlink' { ' sin el aviso de otra página' } default { '' } }
        Assert-That ($r.Items.Count -eq $case[1] -and $ids.Count -eq $case[1] -and $r.Requests -le $case[-1]) "$($case[1]) releases$($detail): llegaron $($r.Items.Count) con $($r.Requests) consultas"
    }

    # Lo que se guarda en releases-index.json tiene que ser lo mismo que con el método anterior.
    $r = Get-TestReleases 'grande' 100
    $web = Invoke-RestMethod -Uri "http://127.0.0.1:$Port/grande/100/releases?per_page=100&page=1" -TimeoutSec 60 | ForEach-Object { $_ }
    $new = ConvertTo-Json -InputObject @($r.Items) -Depth 20
    $old = ConvertTo-Json -InputObject @($web) -Depth 20
    Assert-That ($r.Items.Count -eq 100 -and $new -ceq $old -and $r.Items[0].body.Contains('ñandú')) ("una respuesta de {0:0.0} MB se lee igual que antes, con acentos" -f ($new.Length / 1MB))

    $r = Get-TestReleases 'agotado' 6
    Assert-That ($r.Items.Count -eq 6 -and $script:Slept.Count -eq 1 -and $script:Slept[0] -ge 1490 -and $script:Slept[0] -le 1510) "límite agotado: espera lo que falta ($($script:Slept -join ', ') s) y sigue"
    Assert-That (@($script:LogLines | Where-Object { $_ -match 'DE CONSULTAS: GitHub .* hasta las \d\d:\d\d y sigue solo' }).Count -eq 1) 'límite agotado: avisa hasta qué hora espera'
    $r = Get-TestReleases 'temporal' 6
    Assert-That ($r.Items.Count -eq 6 -and $script:Slept.Count -eq 1 -and $script:Slept[0] -ge 60) "límite temporal de GitHub, sin decir cuánto: espera un minuto y sigue"
    $message = ''
    try { Get-TestReleases 'prohibido' 6 | Out-Null } catch { $message = $_.Exception.Message }
    Assert-That ($message -match '403' -and $script:Slept.Count -eq 0) 'un 403 que no es por el límite corta enseguida'
    Remove-Item Function:\Start-Sleep

    # Un token en la URL: por lista TXT, por CSV, como único repositorio y en -ServerUrl.
    $address = "127.0.0.1:$Port"
    $inputs = Join-Path $Work 'entrada'; New-Item -ItemType Directory -Path $inputs | Out-Null
    $plain = Join-Path $inputs 'lista.txt'; $sheet = Join-Path $inputs 'lista.csv'
    [IO.File]::WriteAllLines($plain, [string[]]@("http://$Token@$address/a/uno", "http://usuario:$Token@$address/a/dos", "$Token@$address/a/tres"))
    [IO.File]::WriteAllLines($sheet, [string[]]@('Repository,Provider,ServerUrl', "http://$address/a/cuatro,Gitea,http://$Token@$address", "http://$Token@$address/a/cinco,Gitea,"))
    $main = Join-Path $ScriptDir 'Backup-GitHub.ps1'
    $output = ''; $codes = @()
    $common = @('-RetryCount', '1', '-SkipGitMirror')
    $runs = @(
        (@($main, '-RepositoryList', $plain, '-Provider', 'Gitea', '-Destination', (Join-Path $Work 'salida1')) + $common),
        (@($main, '-RepositoryList', $plain, '-Provider', 'Gitea', '-Destination', (Join-Path $Work 'salida1')) + $common),
        (@($main, '-RepositoryList', $sheet, '-Destination', (Join-Path $Work 'salida2')) + $common),
        (@($main, '-RepositoryList', $plain, '-Destination', (Join-Path $Work 'salida3'), '-Preview')),
        (@($main, '-Repository', "http://$Token@$address/a/seis", '-Provider', 'Gitea', '-Destination', (Join-Path $Work 'salida4')) + $common),
        (@($main, '-Owner', 'a', '-Repo', 'siete', '-Provider', 'Gitea', '-ServerUrl', "http://$Token@$address", '-Destination', (Join-Path $Work 'salida5')) + $common)
    )
    foreach ($run in $runs) {
        $process = Start-Hidden $run
        if (-not $process.WaitForExit(120000)) { $process.Kill(); throw 'El backup tardó más de dos minutos.' }
        $process.WaitForExit()
        $codes += $process.ExitCode
        $output += $process.OutText.Result + $process.ErrText.Result
    }
    $written = @(Get-ChildItem -LiteralPath $Work -Recurse -File | Where-Object { $_.FullName -notlike "$inputs*" -and [IO.File]::ReadAllText($_.FullName).Contains($Token) })
    Assert-That (($codes -join ',') -eq '1,1,1,0,1,1') "una URL con un token adentro se rechaza (códigos $($codes -join ', '))"
    Assert-That ($written.Count -eq 0 -and -not $output.Contains($Token)) "el token no queda en los registros, los reportes ni la pantalla$(if ($written.Count) { ': ' + (@($written | ForEach-Object { $_.Name }) -join ', ') })"
    Assert-That ($output.Contains('(oculto)@')) 'en su lugar dice (oculto)'

    # El orden de una lista, mirando en qué orden le llegan los pedidos al servidor.
    $mixed = Join-Path $inputs 'orden.txt'; $choice = Join-Path $inputs 'eleccion.txt'
    [IO.File]::WriteAllLines($mixed, [string[]]@('vacio', 'viejo', 'medio', 'nuevo' | ForEach-Object { "http://$address/orden/$_" }))
    [IO.File]::WriteAllLines($choice, [string[]]@('medio', 'nuevo' | ForEach-Object { "http://$address/orden/$_" }))
    $common = @($main, '-RepositoryList', $mixed, '-Provider', 'Gitea', '-RetryCount', '1', '-SkipGitMirror')
    $orders = @(
        @('en el orden de la lista', 'viejo/v1 viejo/v2 medio/v1 medio/v2 nuevo/v1 nuevo/v2', 0, @()),
        @('empezando por lo más reciente', 'nuevo/v2 nuevo/v1 medio/v2 medio/v1 viejo/v2 viejo/v1', 4, @('-NewestFirst')),
        @('con los elegidos, en el orden elegido y sin consultar de nuevo', 'medio/v2 medio/v1 nuevo/v2 nuevo/v1', 0, @('-NewestFirst', '-RepositorySelection', $choice))
    )
    $trees = @()
    foreach ($order in $orders) {
        $skip = @([IO.File]::ReadAllLines((Join-Path $Work 'pedidos.txt'))).Count
        $target = Join-Path $Work "orden$($trees.Count)"
        $process = Start-Hidden ($common + @('-Destination', $target) + $order[3])
        if (-not $process.WaitForExit(120000)) { $process.Kill(); throw 'El backup tardó más de dos minutos.' }
        $process.WaitForExit()
        $asked = @([IO.File]::ReadAllLines((Join-Path $Work 'pedidos.txt')) | Select-Object -Skip $skip)
        $files = @($asked | Where-Object { $_ -like '/archivo/*' } | ForEach-Object { $_.Substring(9) }) -join ' '
        $dates = @($asked | Where-Object { $_ -like '*limit=10' }).Count
        Assert-That ($process.ExitCode -eq 0 -and $files -eq $order[1] -and $dates -eq $order[2]) "$($order[0]) (código $($process.ExitCode)): $files"
        $trees += ,@(Get-ChildItem -LiteralPath $target -Recurse -File | Where-Object { $_.Name -in @('datos.bin', 'release-info.json', 'releases-index.json') } | ForEach-Object { $_.FullName.Substring($target.Length) + ' ' + (Get-FileHash -LiteralPath $_.FullName).Hash } | Sort-Object)
    }
    Assert-That ($trees[0].Count -eq 16 -and ($trees[0] -join '|') -ceq ($trees[1] -join '|')) "el orden no cambia el resultado: $($trees[0].Count) archivos iguales"

    if (Get-Command git -ErrorAction SilentlyContinue) {
        # Un repositorio Git en la carpeta de la prueba hace de servidor; la configuración es temporal.
        $repo = Join-Path $inputs 'medio'; $savedConfig = $env:GIT_CONFIG_GLOBAL
        try {
            [IO.File]::WriteAllText("$repo.config", "[user]`n`tname = Prueba`n`temail = prueba@prueba.local`n[safe]`n`tdirectory = *`n[url `"$($repo.Replace('\', '/'))`"]`n`tinsteadOf = http://$address/orden/medio.git`n", (New-Object Text.UTF8Encoding($false)))
            $env:GIT_CONFIG_GLOBAL = "$repo.config"
            $ErrorActionPreference = 'Continue'
            & git init -q $repo 2>&1 | Out-Null
            & git -C $repo commit -q --allow-empty -m uno 2>&1 | Out-Null
            $ErrorActionPreference = 'Stop'
            $seen = @(); $trees = @(); $codes = @()
            foreach ($extra in @(@(), @('-GitFirst'))) {
                $target = Join-Path $Work "git$($seen.Count)"
                $common = @($main, '-Repository', "http://$address/orden/medio", '-Provider', 'Gitea', '-RetryCount', '1', '-Destination', $target)
                foreach ($mode in @(@($extra), @('-VerifyOnly'))) {
                    $process = Start-Hidden ($common + $mode)
                    if (-not $process.WaitForExit(120000)) { $process.Kill(); throw 'El backup tardó más de dos minutos.' }
                    $process.WaitForExit()
                    $codes += $process.ExitCode
                    if ($mode -notcontains '-VerifyOnly') { $seen += $(if ($process.OutText.Result.IndexOf('Git bundle creado') -lt 0) { 'sin Git' } elseif ($process.OutText.Result.IndexOf('Git bundle creado') -lt $process.OutText.Result.IndexOf('Release [1/2]')) { 'Git, releases' } else { 'releases, Git' }) }
                }
                # El bundle puede empaquetarse distinto cada vez: se compara lo demás.
                $trees += (@(Import-Csv -LiteralPath (Join-Path $target 'medio\SHA256-MANIFEST.csv') | ForEach-Object { $_.File + ' ' + $(if ($_.File -notlike '*.bundle') { $_.SHA256 }) } | Sort-Object) -join '|')
            }
            Assert-That (($seen -join ' / ') -eq 'releases, Git / Git, releases' -and ($codes -join ',') -eq '0,0,0,0') "Git después o antes de los releases, según la opción (códigos $($codes -join ', ')): $($seen -join ' / ')"
            Assert-That ($trees[0] -eq $trees[1] -and $trees[0] -like '*medio.bundle*') 'con Git primero, el manifiesto tiene lo mismo'
        }
        finally { $env:GIT_CONFIG_GLOBAL = $savedConfig; $ErrorActionPreference = 'Stop' }
    }
}
catch { Assert-That $false "se cortó: $($_.Exception.Message) ($($_.InvocationInfo.ScriptLineNumber))" }
finally {
    if ($server -and -not $server.HasExited) { $server.Kill(); $server.WaitForExit() }
    if ($Keep -or $script:Failed) { Write-Host "Carpeta de la prueba: $Work" }
    else { Remove-Item -LiteralPath $Work -Recurse -Force -ErrorAction SilentlyContinue }
}

Write-Host ''
if ($script:Failed) { Write-Host "RESULTADO: FALLARON $($script:Failed) comprobaciones." -ForegroundColor Red; exit 1 }
Write-Host 'RESULTADO: TODO BIEN.' -ForegroundColor Green
exit 0
