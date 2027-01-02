param(
    # Repositorio real para comparar una descarga de corrido con otra cortada.
    [string]$Repository = 'https://github.com/microsoft/edit',
    [string]$Provider = 'Auto',
    [string]$ServerUrl,
    # Conserva la carpeta temporal aunque salga todo bien.
    [switch]$Keep,
    # Uso interno: el mismo archivo maneja la ventana en otro proceso.
    [switch]$Window,
    [string]$Work
)

# Prueba completa de GitHub Release Backup, para correr con doble clic en PROBAR.cmd.
#
#   1. Sin internet: corte y reanudación de descargas (Test-Reanudacion.ps1), y consultas
#      al servidor: páginas, límite por hora, URLs con un token y el orden de una lista
#      (Test-Consultas.ps1).
#   2. Un repositorio real bajado dos veces: de corrido, y con descarga rápida y cortes.
#      Compara el SHA256 de cada archivo y el contenido de Git. También la consulta
#      previa (último release y último commit).
#      Y la comparación con el servidor, con un archivo dañado y otro borrado a propósito.
#      Por último, compara las dos copias entre sí.
#   3. Force push en un repositorio local: no se tiene que perder nada.
#   4. La ventana real, manejada sola.
#
# Solo escribe en una carpeta temporal propia y en RESULTADO.txt, al lado de
# PROBAR.cmd. No toca la configuración guardada de la ventana ni otros backups.
#
# Código de salida: 0 = todo bien, 1 = algo falló, 3 = sin fallas, con partes omitidas.

$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
$Root = Split-Path -Parent $PSScriptRoot
$LocalUrl = 'http://prueba.local/app.git'
$OldUrl = 'http://prueba.local/vieja.git'
$OnWindows = [Environment]::OSVersion.Platform -eq [PlatformID]::Win32NT

# -----------------------------------------------------------------------------
# Git local que hace de servidor
# -----------------------------------------------------------------------------
function Invoke-Git {
    # Devuelve las líneas de salida; corta si git falla. En 5.1, lo que git escribe
    # por stderr no es un error.
    $ErrorActionPreference = 'Continue'
    $raw = @(& git @args 2>&1)
    if ($LASTEXITCODE -ne 0) { throw ("git {0}: {1}" -f ($args -join ' '), (@($raw | ForEach-Object { [string]$_ }) -join ' ')) }
    return @($raw | Where-Object { $_ -isnot [Management.Automation.ErrorRecord] } | ForEach-Object { [string]$_ })
}

function Use-LocalServer([string]$Dir) {
    # El script pide http://prueba.local/app.git y git lo busca en la carpeta $Dir\srv.git.
    # Va en un .gitconfig temporal: el del usuario no se toca.
    $server = (Join-Path $Dir 'srv.git').Replace('\', '/')
    $oldServer = (Join-Path $Dir 'vieja.git').Replace('\', '/')
    $config = "[user]`n`tname = Prueba`n`temail = prueba@prueba.local`n[init]`n`tdefaultBranch = main`n[core]`n`tautocrlf = false`n[safe]`n`tdirectory = *`n[url `"$server`"]`n`tinsteadOf = $LocalUrl`n[url `"$oldServer`"]`n`tinsteadOf = $OldUrl`n"
    [IO.File]::WriteAllText((Join-Path $Dir '.gitconfig'), $config, (New-Object Text.UTF8Encoding($false)))
    $env:HOME = $Dir
    # Manda sobre HOME si el usuario ya la tenía definida (Git 2.32 o posterior).
    $env:GIT_CONFIG_GLOBAL = Join-Path $Dir '.gitconfig'
}

function New-LocalServer([string]$Dir) {
    New-Item -ItemType Directory -Force -Path $Dir | Out-Null
    Use-LocalServer $Dir
    $repo = Join-Path $Dir 'trabajo'
    Invoke-Git init -q $repo | Out-Null
    Invoke-Git -C $repo symbolic-ref HEAD refs/heads/main | Out-Null
    foreach ($text in 'uno', 'dos', 'tres') {
        [IO.File]::WriteAllText((Join-Path $repo 'archivo.txt'), "version $text")
        Invoke-Git -C $repo add . | Out-Null
        Invoke-Git -C $repo commit -q -m $text | Out-Null
    }
    Invoke-Git -C $repo tag v1 | Out-Null
    # Una rama con ñ: la consola de Windows usa otra codificación que git.
    Invoke-Git -C $repo branch 'año' 'HEAD~1' | Out-Null
    Invoke-Git clone -q --bare $repo (Join-Path $Dir 'srv.git') | Out-Null
    return @(Invoke-Git -C $repo rev-parse HEAD)[0]
}

function Invoke-ForcePush([string]$Dir, [string]$Text) {
    # main vuelve al primer commit y sigue por otro lado, el tag v1 se mueve y la rama año se borra.
    $repo = Join-Path $Dir 'trabajo'
    $server = Join-Path $Dir 'srv.git'
    $first = @(Invoke-Git -C $repo rev-list --max-parents=0 HEAD)[0]
    Invoke-Git -C $repo reset -q --hard $first | Out-Null
    [IO.File]::WriteAllText((Join-Path $repo 'archivo.txt'), "version $Text")
    Invoke-Git -C $repo commit -q -a -m $Text | Out-Null
    Invoke-Git -C $repo tag -f v1 | Out-Null
    Invoke-Git -C $repo push -q --force $server main v1 | Out-Null
    if (@(Invoke-Git -C $server for-each-ref '--format=%(objectname)' refs/heads).Count -gt 1) {
        Invoke-Git -C $repo push -q $server ':refs/heads/año' | Out-Null
    }
}

# -----------------------------------------------------------------------------
# Uso interno: manejar la ventana (proceso aparte)
# -----------------------------------------------------------------------------
if ($Window) {
    $global:WT = @{ Step = 0; Running = $false; Limit = (Get-Date).AddMinutes(6); Out = (Join-Path $Work 'ventana.txt'); Server = (Join-Path $Work 'servidor'); Dest = (Join-Path $Work 'con espacio'); Copy = (Join-Path $Work 'copia'); Order = (Join-Path $Work 'orden') }
    function global:Write-WindowResult([bool]$Ok, [string]$Text) {
        [IO.File]::AppendAllText($global:WT.Out, ("{0}|{1}`n" -f $(if ($Ok) { 'OK' } else { 'FALLA' }), $Text))
    }
    try {
        # Una copia de los scripts: la ventana guarda sus registros al lado, y la
        # configuración va a una carpeta temporal para no pisar la del usuario.
        $copy = Join-Path $Work 'scripts'
        New-Item -ItemType Directory -Force -Path $copy, (Join-Path $Work 'config') | Out-Null
        foreach ($name in 'Backup-GitHub.ps1', 'BackupProviders.ps1', 'New-GitBundle.ps1', 'Compare-Folders.ps1') { Copy-Item -LiteralPath (Join-Path $Root $name) -Destination $copy }
        $source = [IO.File]::ReadAllText((Join-Path $Root 'Backup-GitHub-GUI.ps1'))
        $show = '[void]$form.ShowDialog()'
        if (-not $source.Contains($show)) { throw 'No se encontró dónde se abre la ventana.' }
        $gui = Join-Path $copy 'Backup-GitHub-GUI.ps1'
        [IO.File]::WriteAllText($gui, $source.Replace($show, ". `$global:WindowTest`n$show"), (New-Object Text.UTF8Encoding($true)))
        $env:APPDATA = Join-Path $Work 'config'
        $env:LOCALAPPDATA = $env:APPDATA
        $null = New-LocalServer $global:WT.Server
    }
    catch { Write-WindowResult $false "no se pudo preparar: $($_.Exception.Message)"; exit 1 }

    # Lo que haría una persona: completar los campos, tocar un botón y esperar.
    $global:WindowTick = {
        $t = $global:WT
        try {
            if ((Get-Date) -gt $t.Limit) { throw 'La ventana tardó demasiado.' }
            if ($t.Running -and (Get-Variable btnAccept -ErrorAction SilentlyContinue)) {
                # Está abierta la ventana para elegir qué bajar.
                if (-not $state.Done) { return }
                $item = $listRepos.Items[0]
                if ($t.Step -eq 0) { Write-WindowResult ($listRepos.Items.Count -eq 1 -and $item.Checked -and $item.Tag.LastCommit -and $btnAccept.Enabled) "ventana para elegir, sin backup: $($lblInfo.Text) Último commit: $($item.Tag.LastCommit). $($item.Tag.Detail)" }
                if ($t.Step -eq 2) { Write-WindowResult ($item.Checked -and $item.Tag.Status -eq 'CHANGED') "ventana para elegir, después del force push: $($item.Tag.Detail)" }
                if ($t.Step -eq 3) { Write-WindowResult (-not $item.Checked -and -not $btnAccept.Enabled -and $item.Tag.Status -eq 'UP_TO_DATE') "ventana para elegir, sin cambios: $($item.Tag.Detail), sin marcar"; $btnAll.PerformClick() }
                if ($t.Step -eq 7) {
                    $shown = @($listRepos.Items | ForEach-Object { "$($_.Text.Split('/')[-1]) $($_.Tag.LastCommit)" }) -join ', '
                    Write-WindowResult ($shown -match '^app.git 2\S+ \S+, vieja.git 2020' -and $listRepos.CheckedItems.Count -eq 2 -and $lblInfo.Text -like '*Se empieza por el primero.') "ventana para elegir, empezando por lo más reciente: $shown"
                }
                $btnAccept.PerformClick()
                return
            }
            if ($t.Running -and (Get-Variable boxA -ErrorAction SilentlyContinue)) {
                # Está abierta la ventana para elegir las dos carpetas.
                $boxA.Text = $t.Dest
                $boxB.Text = $t.Copy
                $accept.PerformClick()
                return
            }
            if (-not $btnBackup.Enabled) { return }
            if ($t.Running) {
                $t.Running = $false
                $status = $lblStatus.Text
                $color = $lblStatus.ForeColor.Name
                switch ($t.Step) {
                    0 { Write-WindowResult ($status -eq 'Backup completado sin errores.' -and $color -eq 'ForestGreen') "botón de backup: $status"; Write-WindowResult ($txtLog.Text -match 'se usa solo con GitHub') 'la opción Descarga rápida llega al script, que la aplica solo a GitHub' }
                    1 { Write-WindowResult ($status -like 'Verificación correcta*' -and $color -eq 'ForestGreen') "botón Verificar: $status" }
                    2 { Write-WindowResult ($status -like '*reescribió o borró historia*' -and $color -eq 'DarkOrange') "aviso naranja después de un force push: $status" }
                    3 { Write-WindowResult ($status -eq 'Backup completado sin errores.' -and $color -eq 'ForestGreen') "otra vez, sin cambios en el servidor: $status" }
                    4 { Write-WindowResult ($status -like 'Tu backup tiene todo lo publicado*' -and $color -eq 'ForestGreen') "botón Comparar con el servidor: $status" }
                    5 { Write-WindowResult ($status -like 'Hay diferencias*' -and $color -eq 'DarkOrange') "botón Comparar, después de otro force push: $status" }
                    6 { Write-WindowResult ($status -match '^(MISMO CONTENIDO|IGUALES)' -and $color -eq 'ForestGreen' -and $btnOpenReport.Visible) "botón Comparar carpetas, con una copia: $status" }
                    7 {
                        $done = @([regex]::Matches($txtLog.Text, '===== \[\d/2\] \S+/(\S+) =====') | ForEach-Object { $_.Groups[1].Value }) -join ', '
                        Write-WindowResult ($status -eq 'Backup completado sin errores.' -and $done -eq 'app.git, vieja.git') "se bajó primero lo más reciente: $done"
                    }
                }
                if ($color -eq 'Firebrick') { Write-WindowResult $false ("registro de la ventana:`n" + $txtLog.Text).Replace("`n", ' / ') }
                $t.Step++
            }
            if ($t.Step -eq 0) {
                $txtRepo.Text = $LocalUrl
                $cmbProvider.SelectedIndex = [array]::IndexOf(@($cmbProvider.Items | ForEach-Object { ([string]$_).Substring(0, 5) }), 'Git g')
                $txtDest.Text = $t.Dest
                $off = -not $numParallel.Enabled
                $chkFast.Checked = $true
                $numParallel.Value = 7
                Write-WindowResult ($off -and $numParallel.Enabled) 'la cantidad de archivos a la vez se activa con la descarga rápida'
            }
            if ($t.Step -in @(2, 5)) { Invoke-ForcePush $t.Server "ventana $($t.Step)" }
            if ($t.Step -eq 6) { Copy-Item -LiteralPath $t.Dest -Destination $t.Copy -Recurse }
            if ($t.Step -eq 7) {
                # Otro repositorio, con un commit de 2020, puesto primero en la lista.
                $old = Join-Path $t.Server 'vieja'
                Invoke-Git init -q $old | Out-Null
                Invoke-Git -C $old symbolic-ref HEAD refs/heads/main | Out-Null
                [IO.File]::WriteAllText((Join-Path $old 'archivo.txt'), 'vieja')
                Invoke-Git -C $old add . | Out-Null
                $env:GIT_COMMITTER_DATE = '2020-01-02T12:00:00Z'
                try { Invoke-Git -C $old commit -q -m vieja | Out-Null } finally { $env:GIT_COMMITTER_DATE = $null }
                Invoke-Git clone -q --bare $old "$old.git" | Out-Null
                $txtRepo.Text = "$OldUrl`r`n$LocalUrl"
                $txtDest.Text = $t.Order
                $chkNewest.Checked = $true
            }
            if ($t.Step -ge 8) {
                $global:WindowTimer.Stop()
                Update-WaitStatus 'LÍMITE DE CONSULTAS: GitHub no acepta más por ahora. Espera hasta las 16:42 y sigue solo.'
                $waiting = $lblStatus.Text
                Update-WaitStatus 'Consultando releases, página 1.'
                Write-WindowResult ($waiting -like 'Esperando hasta las 16:42*' -and $lblStatus.Text -eq 'Haciendo backup...') "límite de consultas agotado, en la barra: $waiting"
                $chkSkipMirror.Checked = $true; $off = -not $chkGitFirst.Enabled
                $chkSkipMirror.Checked = $false
                Write-WindowResult ($off -and $chkGitFirst.Enabled) '"Guardar Git antes" se desactiva si Git se omite'
                $txtRepo.Text = 'https://ghp_INVENTADO@github.com/prueba/app'
                Save-CurrentSettings
                Add-LogLine $txtRepo.Text
                $saved = [IO.File]::ReadAllText($SettingsPath)
                Write-WindowResult ((Read-GuiSettings).ParallelDownloads -eq 7) 'la cantidad elegida queda guardada'
                Write-WindowResult (-not $saved.Contains('INVENTADO') -and $saved.Contains('github.com/prueba/app') -and -not $txtLog.Text.Contains('INVENTADO')) 'un token dentro de la URL no queda en la configuración ni en el registro'
                Write-WindowResult ($txtLog.Text -match '(?m)^=== Fin \(código de salida \d\) \d{4}-\d\d-\d\d \d\d:\d\d:\d\d ===') 'el registro de la ventana cierra con fecha y hora'
                Write-WindowResult $true 'FIN'
                $form.Close()
                return
            }
            $t.Running = $true
            switch ($t.Step) { 1 { $btnVerify.PerformClick() } { $_ -in @(4, 5) } { $btnCompare.PerformClick() } 6 { $btnFolders.PerformClick() } default { $btnBackup.PerformClick() } }
        }
        catch {
            $global:WindowTimer.Stop()
            Write-WindowResult $false $_.Exception.Message
            [Environment]::Exit(1)
        }
    }
    $global:WindowTest = {
        $global:WindowTimer = New-Object System.Windows.Forms.Timer
        $global:WindowTimer.Interval = 400
        $global:WindowTimer.Add_Tick($global:WindowTick)
        $global:WindowTimer.Start()
    }
    try { & $gui }
    catch { Write-WindowResult $false "la ventana no abrió: $($_.Exception.Message)"; exit 1 }
    exit 0
}

# -----------------------------------------------------------------------------
# Resultado
# -----------------------------------------------------------------------------
$script:Lines = New-Object Collections.Generic.List[string]
$script:Good = 0; $script:Failed = 0; $script:Skipped = 0
$ResultPath = Join-Path $Root 'RESULTADO.txt'

function Write-Line([string]$Text, [string]$Color) {
    if ($Color) { Write-Host $Text -ForegroundColor $Color } else { Write-Host $Text }
    $script:Lines.Add($Text)
}
function Write-Title([string]$Text) { Write-Line ''; Write-Line "== $Text" 'Cyan' }
function Assert-That([bool]$Condition, [string]$Message) {
    if ($Condition) { $script:Good++; Write-Line "  OK      $Message" 'Green' }
    else { $script:Failed++; Write-Line "  FALLA   $Message" 'Red' }
}
function Write-Note([string]$Message) { Write-Line "  AVISO   $Message" 'Yellow' }
function Write-Skipped([string]$Message) { $script:Skipped++; Write-Line "  OMITIDA $Message" 'Yellow' }

# -----------------------------------------------------------------------------
# Procesos
# -----------------------------------------------------------------------------
function Start-Hidden([string[]]$Arguments, [string]$Extra = '-NonInteractive') {
    $psi = New-Object Diagnostics.ProcessStartInfo
    $psi.FileName = (Get-Process -Id $PID).Path
    $psi.Arguments = "-NoProfile $Extra -ExecutionPolicy Bypass -File " + (($Arguments | ForEach-Object { if ($_ -match '^-[A-Za-z]+$') { $_ } else { '"' + $_ + '"' } }) -join ' ')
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

function Stop-Tree($Process) {
    # Mata también a git, como el botón Cancelar.
    if ($Process.HasExited) { return }
    if ($OnWindows) {
        $ErrorActionPreference = 'Continue'
        & "$env:SystemRoot\System32\taskkill.exe" /PID $Process.Id /T /F 2>&1 | Out-Null
    }
    else { $Process.Kill($true) }
    $Process.WaitForExit()
}

function Wait-Done($Process, [int]$Minutes) {
    # Un punto cada cinco segundos, para que se vea que sigue.
    $limit = (Get-Date).AddMinutes($Minutes)
    $dots = $false
    while (-not $Process.WaitForExit(5000)) {
        Write-Host '.' -NoNewline; $dots = $true
        if ((Get-Date) -gt $limit) { Stop-Tree $Process; if ($dots) { Write-Host '' }; throw "Tardó más de $Minutes minutos." }
    }
    $Process.WaitForExit()
    if ($dots) { Write-Host '' }
}

function Get-Problem($Process) {
    # Las líneas útiles de una corrida que no salió como se esperaba.
    $text = ($Process.OutText.Result + "`n" + $Process.ErrText.Result) -replace ([string][char]27 + '\[[0-9;?]*[A-Za-z]'), ''
    $all = @($text -split "`r?`n" | Where-Object { $_.Trim() })
    $bad = @($all | Where-Object { $_ -match '\[(ERROR|WARN)\]' })
    if ($bad.Count -eq 0) { $bad = @($all | Select-Object -Last 8) }
    return @($bad | Select-Object -Last 15 | ForEach-Object { '          ' + $_ })
}

function Invoke-Backup([string[]]$Arguments, [int]$Minutes = 40) {
    $process = Start-Hidden (@((Join-Path $Root 'Backup-GitHub.ps1')) + $Arguments)
    Wait-Done $process $Minutes
    return $process
}

function Assert-Compare([string[]]$Arguments, [string]$Destination, [int]$Expected, [string[]]$Mentions, [string]$Message) {
    # Comparar con el servidor: código y líneas esperadas, sin tocar la carpeta.
    $before = Get-Snapshot $Destination
    $process = Invoke-Backup ($Arguments + '-Compare')
    $text = $process.OutText.Result -replace ([string][char]27 + '\[[0-9;?]*[A-Za-z]'), ''
    # Sin los acentos ni la ñ: según la consola, pueden llegar con otra codificación.
    $plain = $text -replace '[^\x00-\x7F]+', '?'
    $absent = @($Mentions | Where-Object { -not $plain.Contains(($_ -replace '[^\x00-\x7F]+', '?')) })
    $result = if ($text -match '\] Resultado: (.+)') { $Matches[1].Trim() } else { 'sin resultado' }
    $ok = $process.ExitCode -eq $Expected -and $absent.Count -eq 0
    Assert-That $ok "$Message (código $($process.ExitCode)): $result"
    if (-not $ok) { foreach ($line in @($absent | ForEach-Object { "          no apareció: $_" }) + (Get-Problem $process)) { Write-Line $line } }
    Assert-That (@(Compare-Map $before (Get-Snapshot $Destination)).Count -eq 0) "$Message`: no cambió nada en la carpeta"
}

function Assert-Folders([string]$FolderA, [string]$FolderB, [int]$Expected, [string[]]$Mentions, [string]$Message) {
    # Comparar dos carpetas: código y líneas esperadas, sin tocar ninguna.
    $before = @((Get-Snapshot $FolderA), (Get-Snapshot $FolderB))
    $process = Start-Hidden @((Join-Path $Root 'Compare-Folders.ps1'), '-FolderA', $FolderA, '-FolderB', $FolderB)
    Wait-Done $process 20
    $plain = $process.OutText.Result -replace ([string][char]27 + '\[[0-9;?]*[A-Za-z]'), '' -replace '[^\x00-\x7F]+', '?'
    $absent = @($Mentions | Where-Object { -not $plain.Contains(($_ -replace '[^\x00-\x7F]+', '?')) })
    $result = if ($process.OutText.Result -match '\] RESULTADO: ([^.]+\.)') { $Matches[1] } else { 'sin resultado' }
    $ok = $process.ExitCode -eq $Expected -and $absent.Count -eq 0
    Assert-That $ok "$Message (código $($process.ExitCode)): $result"
    if (-not $ok) { foreach ($line in @($absent | ForEach-Object { "          no apareció: $_" }) + (Get-Problem $process)) { Write-Line $line } }
    Assert-That (@(Compare-Map $before[0] (Get-Snapshot $FolderA)).Count + @(Compare-Map $before[1] (Get-Snapshot $FolderB)).Count -eq 0) "$Message`: no cambió nada en ninguna de las dos"
    if ($plain -match '\] INFORME: .*[\\/](carpetas_[0-9_]+\.html)') { $script:LastReport = $Matches[1] }
}

function Assert-Backup([string[]]$Arguments, [string]$Message) {
    $process = Invoke-Backup $Arguments
    Assert-That ($process.ExitCode -eq 0) "$Message (código $($process.ExitCode))"
    if ($process.ExitCode -ne 0) { foreach ($line in (Get-Problem $process)) { Write-Line $line } }
    return
}

# -----------------------------------------------------------------------------
# Comparaciones
# -----------------------------------------------------------------------------
function Get-BackupDir([string]$Destination) {
    return (Get-ChildItem -LiteralPath $Destination -Directory | Where-Object { $_.Name -notlike '*-git-mirror.git*' -and $_.Name -ne 'list-reports' } | Select-Object -First 1).FullName
}

function Get-FileHashes([string]$Destination) {
    # SHA256 calculado acá, sin mirar el manifiesto. release-info.json queda afuera:
    # guarda el contador de descargas, que cambia solo.
    $map = @{}
    $base = Get-BackupDir $Destination
    if (-not $base) { return $map }
    $releases = Join-Path $base 'releases'
    foreach ($file in @(Get-ChildItem -LiteralPath $releases -File -Recurse -ErrorAction SilentlyContinue)) {
        if ($file.Name -eq 'release-info.json' -or $file.Extension -eq '.partial') { continue }
        $map[$file.FullName.Substring($releases.Length + 1)] = (Get-FileHash -LiteralPath $file.FullName -Algorithm SHA256).Hash
    }
    return $map
}

function Get-Snapshot([string]$Path) {
    # Los datos se piden archivo por archivo: las fechas del listado de una carpeta
    # pueden estar atrasadas en NTFS y cambiar solas. La fecha de una carpeta
    # cambia si adentro se crea o se borra algo, aunque sea por un momento.
    $map = @{}
    foreach ($item in @(Get-ChildItem -LiteralPath $Path -Recurse -Force)) {
        $value = 'fecha ' + [IO.File]::GetLastWriteTimeUtc($item.FullName).ToString('HH:mm:ss.fffffff')
        if (-not $item.PSIsContainer) { $value += ', tamaño {0}, SHA256 {1}' -f (New-Object IO.FileInfo $item.FullName).Length, (Get-FileHash -LiteralPath $item.FullName -Algorithm SHA256).Hash.Substring(0, 12) }
        $map[$item.FullName.Substring($Path.Length + 1)] = $value
    }
    $map['(la carpeta misma)'] = 'fecha ' + [IO.File]::GetLastWriteTimeUtc($Path).ToString('HH:mm:ss.fffffff')
    return $map
}

function Compare-Map($Before, $After) {
    foreach ($key in @(@($Before.Keys) + @($After.Keys) | Sort-Object -Unique)) {
        if (-not $After.ContainsKey($key)) { "desapareció $key" }
        elseif (-not $Before.ContainsKey($key)) { "apareció $key" }
        elseif ($Before[$key] -cne $After[$key]) { "cambió $key (antes: $($Before[$key]); después: $($After[$key]))" }
    }
}

function Assert-VerifyOnly([string[]]$Arguments, [string]$Destination, [string]$Message) {
    # Verificar tiene que dar bien y no cambiar nada en la carpeta del backup.
    $before = Get-Snapshot $Destination
    Assert-Backup ($Arguments + '-VerifyOnly') $Message
    $changed = @(Compare-Map $before (Get-Snapshot $Destination))
    Assert-That ($changed.Count -eq 0) "$Message`: no cambió nada en la carpeta del backup ($($before.Count) elementos)"
    foreach ($line in ($changed | Select-Object -First 15)) { Write-Line "          $line" }
}

function Get-BundleContent([string]$Destination, [string]$Name) {
    # Restaura el bundle en un repositorio vacío y devuelve sus referencias y objetos.
    $bundle = @(Get-ChildItem -LiteralPath (Get-BackupDir $Destination) -Filter '*.bundle' -File)
    if ($bundle.Count -ne 1) { throw "Se esperaba un bundle en $Destination y hay $($bundle.Count)." }
    $restored = Join-Path $script:WorkDir $Name
    Invoke-Git clone -q --mirror $bundle[0].FullName $restored | Out-Null
    Invoke-Git -C $restored fsck --full | Out-Null
    $refs = @{}
    foreach ($line in (Invoke-Git -C $restored for-each-ref '--format=%(objectname) %(refname)')) { $oid, $ref = $line -split ' ', 2; $refs[$ref] = $oid }
    return [PSCustomObject]@{
        Path = $restored
        Refs = $refs
        Objects = @(Invoke-Git -C $restored cat-file --batch-all-objects '--batch-check=%(objectname)' | Sort-Object)
    }
}

# -----------------------------------------------------------------------------
# 2. Repositorio real
# -----------------------------------------------------------------------------
function Test-GitHubBudget {
    # Sin cuenta, GitHub permite 60 consultas por hora. Gastan las listas de releases, no
    # los archivos ni el código fuente: 8 listas completas y 2 consultas previas, más un margen.
    if ($Repository -notmatch '^https://github\.com/([^/]+/[^/]+?)(\.git)?/?$') { return $true }
    $name = $Matches[1]
    try {
        $releases = @(Invoke-RestMethod -Uri "https://api.github.com/repos/$name/releases?per_page=100" -TimeoutSec 60 | ForEach-Object { $_ })
        $limit = (Invoke-RestMethod -Uri 'https://api.github.com/rate_limit' -TimeoutSec 60).resources.core
    }
    catch { Write-Skipped "no se pudo consultar GitHub: $($_.Exception.Message)"; return $false }
    $needed = 9 * [int][Math]::Max(1, [Math]::Ceiling($releases.Count / 100)) + 3
    $script:Budget = [PSCustomObject]@{ Needed = $needed; Remaining = [int]$limit.remaining; Reset = [string]$limit.reset }
    Write-Line "  $name tiene $($releases.Count) releases. Hacen falta unas $needed consultas a GitHub y te quedan $($limit.remaining)."
    if ($limit.remaining -ge $needed) { return $true }
    $reset = ([datetime]'1970-01-01').AddSeconds([double]$limit.reset).ToLocalTime().ToString('HH:mm')
    Write-Skipped "GitHub limita las consultas por hora y no alcanzan. Volvé a abrir PROBAR.cmd después de las $reset."
    return $false
}

function Test-GitHubUse {
    # Cuántas consultas gastó la prueba de verdad. Si la hora se renovó en el medio, no se puede saber.
    if (-not $script:Budget) { return }
    try { $limit = (Invoke-RestMethod -Uri 'https://api.github.com/rate_limit' -TimeoutSec 60).resources.core } catch { return }
    if ([string]$limit.reset -ne $script:Budget.Reset) { return }
    $used = $script:Budget.Remaining - [int]$limit.remaining
    if ($used -le $script:Budget.Needed) { Assert-That $true "la prueba gastó $used consultas a GitHub, de las $($script:Budget.Needed) calculadas" }
    else { Write-Note "se gastaron $used consultas a GitHub y se calculaban $($script:Budget.Needed). Puede ser otro programa usando GitHub sin cuenta, o reintentos." }
}

function Get-Preview([string[]]$Urls, [string]$Destination, [hashtable]$Options) {
    # La consulta previa, con una lista. Devuelve una fila por repositorio.
    $file = Join-Path $script:WorkDir 'consulta.txt'
    [IO.File]::WriteAllLines($file, $Urls)
    return @(& (Join-Path $Root 'Backup-GitHub.ps1') -RepositoryList $file -Destination $Destination -Preview @Options)
}

function Test-CutBackup([string]$Destination, [string[]]$Arguments, $Reference) {
    # Corta el mismo backup en cuatro puntos y comprueba que nunca quede un archivo
    # definitivo incompleto. Si la conexión es muy rápida, algún punto puede no llegar.
    $total = $Reference.Count
    $points = @(
        @{ Name = 'al empezar las descargas'; Files = 1 },
        @{ Name = 'por el medio de las descargas'; Files = [int]($total * 0.4) },
        @{ Name = 'durante el Git mirror'; Pattern = '*.clonando' },
        @{ Name = 'durante el Git bundle'; Pattern = '*.bundle.partial*' }
    )
    $cuts = 0; $half = 0; $wrong = @(); $parallel = $false
    foreach ($point in $points) {
        $process = Start-Hidden (@((Join-Path $Root 'Backup-GitHub.ps1')) + $Arguments)
        $reached = $false
        $limit = (Get-Date).AddMinutes(20)
        while (-not $process.HasExited -and (Get-Date) -lt $limit) {
            try {
                if (-not (Test-Path -LiteralPath $Destination)) { }
                elseif ($point.Pattern) {
                    if (@(Get-ChildItem -LiteralPath $Destination -Filter $point.Pattern -Force).Count + @(Get-ChildItem -LiteralPath (Get-BackupDir $Destination) -Filter $point.Pattern -Force).Count -gt 0) { $reached = $true }
                }
                else {
                    $files = [IO.Directory]::GetFiles($Destination, '*', [IO.SearchOption]::AllDirectories)
                    $inReleases = @($files | Where-Object { $_ -match '[\\/]releases[\\/]' -and $_ -notlike '*release-info.json*' })
                    $partial = @($inReleases | Where-Object { $_ -like '*.partial' })
                    if ($partial.Count -gt 0 -and ($inReleases.Count - $partial.Count) -ge $point.Files) { $reached = $true }
                }
            }
            catch { }
            if ($reached) { break }
            Start-Sleep -Milliseconds 10
        }
        if (-not $reached) { if (-not $process.HasExited) { Stop-Tree $process }; continue }
        # Durante las descargas no hay procesos hijos: matar solo a PowerShell es inmediato.
        if ($point.Pattern) { Stop-Tree $process } else { try { $process.Kill() } catch { }; $process.WaitForExit() }
        $cuts++
        if (-not $point.Pattern -and $process.OutText.Result.Contains('hasta 6 a la vez')) { $parallel = $true }
        $left = @(Get-ChildItem -LiteralPath (Join-Path (Get-BackupDir $Destination) 'releases') -Recurse -File -Filter '*.partial' -ErrorAction SilentlyContinue)
        $detail = ''
        if (-not $point.Pattern -and $left.Count -gt 0) { $half++; $detail = ", con $($left.Count) archivos sin terminar" }
        $now = Get-FileHashes $Destination
        $wrong += @($now.Keys | Where-Object { $Reference[$_] -ne $now[$_] -and $_ -notmatch 'source-code\.' })
        Write-Line "  corte $cuts $($point.Name)$detail. Ya había $($now.Count) de $total archivos."
        # Dos ejecuciones en el mismo segundo compartirían el nombre del log.
        Start-Sleep -Milliseconds 1100
    }
    if ($Repository -like 'https://github.com/*') { Assert-That $parallel 'la descarga rápida bajó varios archivos a la vez, hasta los 6 que se le pidieron' }
    Assert-That ($cuts -ge 3) "se pudo cortar en $cuts puntos ($half en plena descarga)"
    Assert-That ($wrong.Count -eq 0) "después de cada corte, ningún archivo definitivo quedó incompleto$(if ($wrong.Count) { ': ' + ($wrong -join ', ') })"
}

function Test-RealRepository {
    if (-not (Test-GitHubBudget)) { return }
    $common = @('-Repository', $Repository, '-RetryDelaySeconds', '2')
    if ($Provider -ne 'Auto') { $common += @('-Provider', $Provider) }
    if ($ServerUrl) { $common += @('-ServerUrl', $ServerUrl) }
    $one = Join-Path $script:WorkDir 'continua'
    $two = Join-Path $script:WorkDir 'cortada'

    Write-Line '  Descarga de corrido...'
    Assert-Backup ($common + @('-Destination', $one)) 'descarga de corrido'
    $options = @{ Provider = $Provider }
    if ($ServerUrl) { $options.ServerUrl = $ServerUrl }
    $before = Get-Snapshot $one
    $rows = @(Get-Preview @($Repository, ($Repository.TrimEnd('/') -replace '[^/]+$', 'no-existe-prueba-ghb')) $one $options)
    $newest = @(Get-Content -LiteralPath (Join-Path (Get-BackupDir $one) 'releases-index.json') -Raw -Encoding UTF8 | ConvertFrom-Json | ForEach-Object { $_ })[-1]
    Assert-That ($rows.Count -eq 2 -and $rows[0].LastRelease -like "$($newest.tag_name)*" -and $rows[0].LastCommit -and $rows[0].Status -eq 'UP_TO_DATE') "consulta previa: último release $($rows[0].LastRelease) ($($rows[0].ReleaseDate)), último commit $($rows[0].LastCommit). $($rows[0].Detail)"
    Assert-That ($rows[1].Status -eq 'ERROR') "consulta previa de un repositorio que no existe: $($rows[1].Detail)"
    Assert-That (@(Compare-Map $before (Get-Snapshot $one)).Count -eq 0) 'la consulta previa no cambió nada en la carpeta del backup'
    $a = Get-FileHashes $one
    if ($a.Count -eq 0) { Assert-That $false 'la descarga de corrido trajo archivos'; return }

    Write-Line '  El mismo backup con descarga rápida, cortado varias veces...'
    $fast = $common + @('-Destination', $two, '-FastDownload', '-ParallelDownloads', '6')
    Test-CutBackup $two $fast $a
    Assert-Backup $fast 'la descarga cortada se completa al repetirla'
    $b = Get-FileHashes $two

    $missing = @($a.Keys | Where-Object { -not $b.ContainsKey($_) }) + @($b.Keys | Where-Object { -not $a.ContainsKey($_) })
    $different = @($a.Keys | Where-Object { $b.ContainsKey($_) -and $a[$_] -ne $b[$_] })
    $source = @($different | Where-Object { $_ -match 'source-code\.[a-z.]+$' })
    $different = @($different | Where-Object { $source -notcontains $_ })
    Assert-That ($missing.Count -eq 0 -and $different.Count -eq 0) "MISMO HASH de corrido y con descarga rápida cortada: $($a.Count - $missing.Count - $different.Count - $source.Count) de $($a.Count) archivos$(if ($missing.Count + $different.Count) { '. Distintos o faltantes: ' + (($missing + $different) -join ', ') })"
    if ($source.Count) { Write-Note "el servidor generó distinto el código fuente de: $($source -join ', '). No es un daño: lo arma en el momento." }

    foreach ($item in @(@('de corrido', $one, $a), @('cortada', $two, $b))) {
        $rows = @{}; $published = 0
        Import-Csv -LiteralPath (Join-Path (Get-BackupDir $item[1]) 'SHA256-MANIFEST.csv') | ForEach-Object { $rows[$_.File] = $_ }
        $bad = @()
        foreach ($key in $item[2].Keys) {
            $row = $rows['releases' + [IO.Path]::DirectorySeparatorChar + $key]
            if (-not $row -or $row.SHA256 -ne $item[2][$key]) { $bad += $key }
            elseif ($row.RemoteSHA256) { if ($row.RemoteSHA256 -eq $item[2][$key]) { $published++ } else { $bad += $key } }
        }
        Assert-That ($bad.Count -eq 0) "$($item[0]): el manifiesto coincide con los archivos; $published coinciden además con el SHA256 que publica el servidor$(if ($bad.Count) { '. Mal: ' + ($bad -join ', ') })"
    }

    $gitOne = Get-BundleContent $one 'rest-continua'
    $gitTwo = Get-BundleContent $two 'rest-cortada'
    $names = @(@($gitOne.Refs.Keys) + @($gitTwo.Refs.Keys) | Sort-Object -Unique | Where-Object { $gitOne.Refs[$_] -cne $gitTwo.Refs[$_] })
    if ($names.Count -eq 0) {
        Assert-That (($gitOne.Objects -join ' ') -ceq ($gitTwo.Objects -join ' ')) "Git restaurado de los dos bundles: iguales $($gitOne.Refs.Count) referencias y $($gitOne.Objects.Count) objetos"
    }
    else {
        # Alguien pudo empujar cambios entre las dos descargas: vale lo que dice el servidor ahora.
        $live = @{}
        foreach ($line in (Invoke-Git ls-remote $Repository)) { $oid, $ref = $line -split "`t", 2; $live[$ref] = $oid }
        $lost = @($names | Where-Object { $_ -notlike 'refs/respaldo/*' -and $live[$_] -cne $gitTwo.Refs[$_] })
        Assert-That ($lost.Count -eq 0) "Git restaurado de los dos bundles: cambiaron $($names.Count) referencias en el servidor durante la prueba y la segunda copia las tiene$(if ($lost.Count) { '. Faltan: ' + (($lost | Select-Object -First 5) -join ', ') })"
    }

    foreach ($item in @(@('de corrido', $one), @('cortada', $two))) {
        Assert-VerifyOnly ($common + @('-Destination', $item[1])) $item[1] "Verificar, $($item[0])"
    }

    if ($names.Count -eq 0) { Assert-Folders $one $two 0 @('MISMO CONTENIDO') 'Comparar carpetas, las dos copias' }

    # Comparar con el servidor: primero tal cual, y después con un archivo dañado y otro borrado a propósito.
    Assert-Compare ($common + @('-Destination', $one)) $one 0 @('tu backup tiene todo lo publicado') 'Comparar con el servidor'
    $assets = @($a.Keys | Where-Object { $_ -match '[\\/]assets[\\/]' } | Sort-Object)
    $releases = Join-Path (Get-BackupDir $one) 'releases'
    $bytes = [IO.File]::ReadAllBytes((Join-Path $releases $assets[0]))
    $bytes[0] = $bytes[0] -bxor 1
    [IO.File]::WriteAllBytes((Join-Path $releases $assets[0]), $bytes)
    Remove-Item -LiteralPath (Join-Path $releases $assets[-1]) -Force
    Assert-Compare ($common + @('-Destination', $one)) $one 2 @("DAÑADO: $(Join-Path 'releases' $assets[0])", "FALTA: $(Join-Path 'releases' $assets[-1])", 'faltan: 1; dañados: 1') 'Comparar, con un archivo dañado y otro borrado a propósito'
    Assert-Folders $one $two 2 @('CAMBIARON RELEASES. 1 de ', 'Cambió la copia de A', '1 solo en B') 'Comparar carpetas, con ese daño en una'
    if ($script:LastReport) { Write-Line "  Ese informe quedó para que lo mires: logs\$($script:LastReport)" }
    Test-GitHubUse
}

# -----------------------------------------------------------------------------
# 3. Force push
# -----------------------------------------------------------------------------
function Test-ForcePush {
    $dir = Join-Path $script:WorkDir 'forcepush'
    $old = New-LocalServer $dir
    $oldBranch = @(Invoke-Git -C (Join-Path $dir 'trabajo') rev-parse 'HEAD~1')[0]
    $destination = Join-Path $dir 'con espacio'
    $backup = @('-Repository', $LocalUrl, '-Provider', 'Git', '-Destination', $destination, '-RetryCount', '1')
    Assert-Backup $backup 'primer backup'
    $same = @(Get-Preview $LocalUrl $destination @{ Provider = 'Git' })[0]
    $oldCopy = Join-Path $dir 'copia vieja'
    Copy-Item -LiteralPath $destination -Destination $oldCopy -Recurse
    Invoke-ForcePush $dir 'reescrita'
    $changed = @(Get-Preview $LocalUrl $destination @{ Provider = 'Git' })[0]
    Assert-That ($same.Status -eq 'UP_TO_DATE' -and $changed.Status -eq 'CHANGED') "consulta previa, antes del force push: $($same.Detail). Después: $($changed.Detail)"
    Assert-Compare $backup $destination 2 @('DISTINTO: rama main', 'DISTINTO: tag v1', 'SOLO EN TU BACKUP (ya no está publicado): rama año') 'Comparar después del force push, antes de actualizar'
    Assert-Backup $backup 'backup después de reescribir main, mover un tag y borrar la rama año'
    Assert-Compare $backup $destination 0 @() 'Comparar después de actualizar'
    Assert-Folders $oldCopy $destination 2 @('B conserva 3 versiones anteriores') 'Comparar carpetas, una copia vieja contra la actualizada'

    $base = Get-BackupDir $destination
    $notePath = Join-Path $base 'HISTORIA-REESCRITA.txt'
    $note = if (Test-Path -LiteralPath $notePath) { [IO.File]::ReadAllText($notePath) } else { '' }
    Assert-That ($note.Contains($old.Substring(0, 12)) -and $note.Contains('rama año')) 'HISTORIA-REESCRITA.txt nombra lo que se reescribió, con la ñ bien escrita'
    $git = Get-BundleContent $destination 'rest-forcepush'
    $kept = @("refs/respaldo/heads/main/$($old.Substring(0, 12))", "refs/respaldo/tags/v1/$($old.Substring(0, 12))")
    $keptBranch = @($git.Refs.Keys | Where-Object { $_ -like "refs/respaldo/heads/*/$($oldBranch.Substring(0, 12))" })
    Assert-That (@($kept | Where-Object { $git.Refs[$_] -ceq $old }).Count -eq 2 -and $keptBranch.Count -eq 1) 'el bundle conserva la versión anterior de main, del tag y de la rama borrada'

    # Recuperar como dice el .txt.
    $rescue = Join-Path $dir 'rescate'
    $bundle = @(Get-ChildItem -LiteralPath $base -Filter '*.bundle' -File)[0].FullName
    Invoke-Git clone -q $bundle $rescue | Out-Null
    Invoke-Git -C $rescue fetch -q origin "$($kept[0]):refs/heads/rescate" | Out-Null
    Invoke-Git -C $rescue checkout -q rescate | Out-Null
    Assert-That ([IO.File]::ReadAllText((Join-Path $rescue 'archivo.txt')) -eq 'version tres') 'el archivo de la versión perdida se recupera siguiendo esas instrucciones'

    Assert-Backup $backup 'otro backup sin cambios'
    $again = Get-BundleContent $destination 'rest-forcepush2'
    Assert-That ($again.Refs[$kept[0]] -ceq $old -and $again.Refs.Count -eq $git.Refs.Count) 'lo conservado sigue estando después de otro backup'
    Assert-VerifyOnly $backup $destination 'Verificar'
}

# -----------------------------------------------------------------------------
# 4. Ventana
# -----------------------------------------------------------------------------
function Test-Window {
    if (-not $OnWindows) { Write-Skipped 'la ventana solo se puede probar en Windows.'; return }
    Write-Line '  Se va a abrir la ventana y se va a manejar sola. No la toques: se cierra al terminar.'
    $dir = Join-Path $script:WorkDir 'ventana'
    New-Item -ItemType Directory -Path $dir | Out-Null
    $process = Start-Hidden @($PSCommandPath, '-Window', '-Work', $dir) '-STA'
    try { Wait-Done $process 8 } catch { Assert-That $false "la ventana: $($_.Exception.Message)" }
    $file = Join-Path $dir 'ventana.txt'
    $done = $false
    if (Test-Path -LiteralPath $file) {
        foreach ($line in [IO.File]::ReadAllLines($file)) {
            $state, $text = $line -split '\|', 2
            if ($text -eq 'FIN') { $done = $true } else { Assert-That ($state -eq 'OK') $text }
        }
    }
    if (-not $done) {
        Assert-That $false 'la prueba de la ventana llegó al final'
        foreach ($line in (Get-Problem $process)) { Write-Line $line }
    }
}

# -----------------------------------------------------------------------------
# Prueba
# -----------------------------------------------------------------------------
function Invoke-Part([string]$Title, [scriptblock]$Action) {
    # Que una parte falle no impide probar las demás.
    Write-Title $Title
    try { & $Action }
    catch { Assert-That $false "se cortó: $($_.Exception.Message) ($($_.InvocationInfo.ScriptLineNumber))" }
}

[Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
$started = Get-Date
$savedHome = $env:HOME
$savedConfig = $env:GIT_CONFIG_GLOBAL
$script:WorkDir = Join-Path ([IO.Path]::GetTempPath()) ('ghb-prueba-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
New-Item -ItemType Directory -Path $script:WorkDir | Out-Null
$hasGit = [bool](Get-Command git -ErrorAction SilentlyContinue)

Write-Line "Prueba de GitHub Release Backup, $($started.ToString('yyyy-MM-dd HH:mm:ss'))"
Write-Line "Sistema: $([Environment]::OSVersion.VersionString); PowerShell $($PSVersionTable.PSVersion); $(if ($hasGit) { @(Invoke-Git --version)[0] } else { 'Git NO está instalado' })"
foreach ($name in 'Backup-GitHub.ps1', 'Backup-GitHub-GUI.ps1', 'BackupProviders.ps1', 'New-GitBundle.ps1', 'Compare-Folders.ps1') {
    Write-Line ('  {0,-24} {1}' -f $name, (Get-FileHash -LiteralPath (Join-Path $Root $name) -Algorithm SHA256).Hash.Substring(0, 16).ToLowerInvariant())
}
Write-Line 'Tarda unos minutos. No hace falta tocar nada.'

try {
    Invoke-Part '1 de 4. Corte, reanudación y consultas, sin internet' {
        foreach ($name in 'Test-Reanudacion.ps1', 'Test-Consultas.ps1') {
            $output = @(& (Join-Path $PSScriptRoot $name) 6>&1 | ForEach-Object { [string]$_ })
            foreach ($line in $output) {
                if ($line -match '^\s*(OK|FALLA)\s+(.+)$') { Assert-That ($Matches[1] -eq 'OK') $Matches[2] }
            }
            Assert-That (@($output | Where-Object { $_ -match 'RESULTADO: TODO BIEN' }).Count -eq 1) "$name llegó al final"
        }
    }
    if (-not $hasGit) {
        Write-Title '2, 3 y 4 de 4'
        Write-Skipped 'falta Git para Windows (https://git-scm.com).'
    }
    else {
        Invoke-Part "2 de 4. Repositorio real: $Repository" { Test-RealRepository }
        Invoke-Part '3 de 4. Force push: no se pierde nada' { Test-ForcePush }
        $env:HOME = $savedHome; $env:GIT_CONFIG_GLOBAL = $savedConfig
        Invoke-Part '4 de 4. La ventana' { Test-Window }
    }
}
finally {
    $env:HOME = $savedHome; $env:GIT_CONFIG_GLOBAL = $savedConfig
    Write-Line ''
    $minutes = [Math]::Round(((Get-Date) - $started).TotalMinutes, 1)
    $code = if ($script:Failed) { 1 } elseif ($script:Skipped) { 3 } else { 0 }
    if ($code -eq 1) { Write-Line "RESULTADO: FALLARON $($script:Failed) comprobaciones ($($script:Good) bien, partes omitidas: $($script:Skipped)). $minutes minutos." 'Red' }
    elseif ($code -eq 3) { Write-Line "RESULTADO: SIN FALLAS en $($script:Good) comprobaciones, pero quedaron partes sin probar: $($script:Skipped) (ver OMITIDA). $minutes minutos." 'Yellow' }
    else { Write-Line "RESULTADO: TODO BIEN. $($script:Good) comprobaciones. $minutes minutos." 'Green' }
    if ($Keep -or $code -eq 1) { Write-Line "Se conserva la carpeta de la prueba: $($script:WorkDir)" }
    else {
        # También las que dejaron pruebas anteriores con fallas.
        Get-ChildItem -LiteralPath ([IO.Path]::GetTempPath()) -Directory -Filter 'ghb-prueba-*' | Where-Object { $_.Name -match '^ghb-prueba-[0-9a-f]{8}$' } |
            ForEach-Object { Remove-Item -LiteralPath $_.FullName -Recurse -Force -ErrorAction SilentlyContinue }
    }
    $text = ($script:Lines -join "`r`n") + "`r`n"
    if ($env:USERPROFILE) { $text = $text.Replace($env:USERPROFILE, '%USERPROFILE%') }
    try { [IO.File]::WriteAllText($ResultPath, $text, (New-Object Text.UTF8Encoding($true))); Write-Host "`nQuedó guardado en $ResultPath" }
    catch { Write-Host "`nNo se pudo guardar $ResultPath : $($_.Exception.Message)" -ForegroundColor Yellow }
}
exit $code
