[CmdletBinding()]
param()

# Interfaz gráfica para Backup-GitHub.ps1 y Compare-Folders.ps1 (Windows PowerShell 5.1 o PowerShell 7+ en Windows).
# Ejecuta cada script en un proceso aparte y muestra su salida en vivo, así la
# ventana no se congela y los scripts siguen siendo los mismos.

$ErrorActionPreference = 'Stop'

if ([Environment]::OSVersion.Platform -ne [PlatformID]::Win32NT) {
    throw 'La interfaz gráfica requiere Windows.'
}

# Los diálogos de Windows Forms (por ejemplo, elegir carpeta) necesitan un hilo STA.
if ([Threading.Thread]::CurrentThread.GetApartmentState() -ne [Threading.ApartmentState]::STA) {
    $hostPath = (Get-Process -Id $PID).Path
    Start-Process -FilePath $hostPath -WindowStyle Hidden -ArgumentList @(
        '-NoProfile', '-STA', '-ExecutionPolicy', 'Bypass', '-File', ('"{0}"' -f $PSCommandPath)
    )
    return
}

$BackupScript = Join-Path $PSScriptRoot 'Backup-GitHub.ps1'
$CompareScript = Join-Path $PSScriptRoot 'Compare-Folders.ps1'
$SettingsDir = Join-Path $env:APPDATA 'GitHub-Release-Backup'
$SettingsPath = Join-Path $SettingsDir 'gui-settings.json'
$script:LogFilePath = $null

# -----------------------------------------------------------------------------
# Funciones sin interfaz (armado de comandos, lectura de salida, configuración)
# -----------------------------------------------------------------------------
# Usuario, contraseña o token dentro de una URL (https://TOKEN@servidor/...) o delante de ella.
$script:UrlCredential = '(?im)(^[ \t]*|://)(?!git@)[^/\s"''<>]*@'

function ConvertTo-PSLiteral {
    param([Parameter(Mandatory = $true)][AllowEmptyString()][string]$Value)
    return "'" + ($Value -replace "'", "''") + "'"
}

function Resolve-RepositoryInput {
    # Acepta la URL de un repositorio (GitHub, GitLab, Codeberg, Gitea/Forgejo)
    # o "dueño/repo" para GitHub. La validación completa la hace Backup-GitHub.ps1;
    # acá solo se arma la URL y el nombre de la carpeta del backup.
    param([string]$Text, [string]$Provider = 'Auto')
    $value = ([string]$Text).Trim()
    if ($value -match '^([A-Za-z0-9-]+)/([A-Za-z0-9._-]+)$') {
        $value = "https://github.com/$($Matches[1])/$($Matches[2])"
    }
    if ($value -notmatch '^(https?)://([^/?#]+)(/[^?#]*)?') { return $null }
    $hostName = $Matches[2].ToLowerInvariant() -replace '^www\.', ''
    $path = [string]$Matches[3]
    $hasProjectSeparator = $path -match '/-/'
    $path = ($path -split '/-/')[0]
    $segments = @($path.Trim('/') -split '/' | Where-Object { $_ })
    # Un repositorio Git genérico puede estar en la raíz del servidor (https://host/repo.git).
    $knownHost = $hostName -in @('github.com', 'gitlab.com', 'codeberg.org', 'gitea.com')
    $minSegments = if ($Provider -eq 'Git' -or ($Provider -eq 'Auto' -and -not $knownHost)) { 1 } else { 2 }
    if ($segments.Count -lt $minSegments) { return $null }
    $segments[$segments.Count - 1] = $segments[$segments.Count - 1] -replace '\.git$', ''

    # GitLab admite grupos/subgrupos: el proyecto es el último segmento.
    # El modo Git genérico también usa el último segmento como nombre.
    $gitLabStyle = ($Provider -in @('GitLab', 'Git')) -or ($segments.Count -eq 1) -or ($hostName -eq 'gitlab.com') -or $hasProjectSeparator -or
        (($Provider -eq 'Auto') -and ($hostName -notin @('github.com', 'codeberg.org', 'gitea.com')) -and $segments.Count -gt 2)
    if ($gitLabStyle) {
        $owner = if ($segments.Count -gt 1) { ($segments[0..($segments.Count - 2)]) -join '/' } else { '' }
        $repo = $segments[$segments.Count - 1]
    }
    else {
        $owner = $segments[0]
        $repo = $segments[1]
    }
    if ($repo -notmatch '^[A-Za-z0-9._-]+$' -or $repo -in @('.', '..')) { return $null }
    return [PSCustomObject]@{
        Owner = $owner
        Repo  = $repo
        Url   = $value
    }
}

function New-BackupCommand {
    # Arma el comando que corre el proceso hijo. La salida se fuerza a UTF-8 y
    # el código de salida del script se propaga; si el script lanza una
    # excepción (por ejemplo, un parámetro inválido) el proceso termina con 1.
    param(
        [Parameter(Mandatory = $true)][string]$ScriptPath,
        [Parameter(Mandatory = $true)][hashtable]$Parameters,
        [string[]]$Switches = @()
    )
    $parts = @()
    foreach ($name in ($Parameters.Keys | Sort-Object)) {
        $parts += ('-{0} {1}' -f $name, (ConvertTo-PSLiteral -Value ([string]$Parameters[$name])))
    }
    foreach ($switchName in $Switches) {
        $parts += "-$switchName"
    }

    $command = @"
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
`$OutputEncoding = [System.Text.Encoding]::UTF8
`$ProgressPreference = 'SilentlyContinue'
try {
    # *>&1 sends every stream (Write-Host, warnings, errors) to stdout as plain
    # text. Otherwise Windows PowerShell 5.1 serializes them to stderr as CLIXML
    # (including one record per download progress update).
    & $(ConvertTo-PSLiteral -Value $ScriptPath) $($parts -join ' ') *>&1 | ForEach-Object {
        if (`$_ -is [System.Management.Automation.ErrorRecord]) { '[ERROR] ' + `$_.Exception.Message }
        elseif (`$_.PSObject.TypeNames -contains 'GitHubReleaseBackup.Preview') { '[PREVIEW] ' + (ConvertTo-Json -InputObject `$_ -Compress) }
        else { [string]`$_ }
    }
    if (`$null -eq `$LASTEXITCODE) { exit 0 }
    exit `$LASTEXITCODE
}
catch {
    Write-Output ('[ERROR] ' + `$_.Exception.Message)
    exit 1
}
"@
    return $command
}

function Start-BackupProcess {
    param([Parameter(Mandatory = $true)][string]$Command)

    $encoded = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($Command))
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = (Get-Process -Id $PID).Path
    $psi.Arguments = "-NoProfile -NonInteractive -ExecutionPolicy Bypass -InputFormat Text -OutputFormat Text -EncodedCommand $encoded"
    $psi.UseShellExecute = $false
    $psi.CreateNoWindow = $true
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $psi.StandardOutputEncoding = New-Object System.Text.UTF8Encoding($false)
    $psi.StandardErrorEncoding = New-Object System.Text.UTF8Encoding($false)

    $process = [System.Diagnostics.Process]::Start($psi)
    return [PSCustomObject]@{
        Process = $process
        Streams = @(
            [PSCustomObject]@{ Reader = $process.StandardOutput; Task = $null; Done = $false; IsError = $false; ClixmlNoticeShown = $false },
            [PSCustomObject]@{ Reader = $process.StandardError;  Task = $null; Done = $false; IsError = $true;  ClixmlNoticeShown = $false }
        )
    }
}

function Read-AvailableLines {
    # Devuelve las líneas ya disponibles sin bloquear. Se llama desde un timer
    # del hilo de la interfaz, así no hacen falta eventos en otros hilos.
    param([Parameter(Mandatory = $true)]$Run)
    $lines = New-Object System.Collections.Generic.List[object]
    foreach ($stream in $Run.Streams) {
        while (-not $stream.Done) {
            if ($null -eq $stream.Task) {
                $stream.Task = $stream.Reader.ReadLineAsync()
            }
            if (-not $stream.Task.IsCompleted) { break }
            $line = $stream.Task.Result
            $stream.Task = $null
            if ($null -eq $line) {
                $stream.Done = $true
            }
            else {
                # Quita códigos de color ANSI ([char]27 funciona también en 5.1, que no conoce `e).
                $clean = $line -replace ([string][char]27 + '\[[0-9;?]*[A-Za-z]'), ''
                # Safety net: never show serialized PowerShell streams (CLIXML).
                if ($stream.IsError -and ($clean -like '#< CLIXML*' -or $clean -like '<Objs *')) {
                    if (-not $stream.ClixmlNoticeShown) {
                        $stream.ClixmlNoticeShown = $true
                        $lines.Add([PSCustomObject]@{ Text = '(se omitió salida interna de PowerShell en formato CLIXML)'; IsError = $true })
                    }
                    continue
                }
                if ($clean.Length -gt 2000) { $clean = $clean.Substring(0, 2000) + ' …(línea recortada)' }
                $lines.Add([PSCustomObject]@{ Text = $clean; IsError = $stream.IsError })
            }
        }
    }
    $finished = (@($Run.Streams | Where-Object { -not $_.Done }).Count -eq 0) -and $Run.Process.HasExited
    return [PSCustomObject]@{ Lines = $lines.ToArray(); Finished = $finished }
}

function New-GuiLogPath {
    # Cada ejecución se guarda en un .log junto a los scripts (carpeta logs).
    # Si esa carpeta no admite escritura, se usa %LOCALAPPDATA%.
    param([string]$Mode, [string]$RepoName)
    $fileName = 'gui_{0}_{1}_{2}.log' -f (Get-Date -Format 'yyyyMMdd_HHmmss'), $Mode.ToLowerInvariant(), ($RepoName -replace '[^A-Za-z0-9._-]', '_')
    foreach ($dir in @((Join-Path $PSScriptRoot 'logs'), (Join-Path $env:LOCALAPPDATA 'GitHub-Release-Backup\logs'))) {
        try {
            New-Item -ItemType Directory -Force -Path $dir | Out-Null
            $path = Join-Path $dir $fileName
            [IO.File]::WriteAllText($path, '', (New-Object System.Text.UTF8Encoding($true)))
            return $path
        }
        catch { }
    }
    return $null
}

function Get-DefaultDestination {
    if (Test-Path -LiteralPath 'D:\') { return 'D:\GitHub-Backups' }
    return (Join-Path $env:USERPROFILE 'GitHub-Backups')
}

function Read-GuiSettings {
    $defaults = [PSCustomObject]@{
        Repository        = ''
        Destination       = (Get-DefaultDestination)
        SkipGitMirror     = $false
        Provider          = 'Auto'
        RepositoryList    = ''
        Snapshot          = $false
        Preview           = $true
        FastDownload      = $false
        ParallelDownloads = 4
        NewestFirst       = $false
        GitFirst          = $false
        RetryCount        = 5
        RetryDelaySeconds = 3
        CompareFolderA    = ''
        CompareFolderB    = ''
    }
    try {
        if (Test-Path -LiteralPath $SettingsPath) {
            $saved = Get-Content -LiteralPath $SettingsPath -Raw -Encoding UTF8 | ConvertFrom-Json
            foreach ($name in 'Repository', 'Destination', 'SkipGitMirror', 'RetryCount', 'RetryDelaySeconds', 'Provider', 'RepositoryList', 'Snapshot', 'Preview', 'FastDownload', 'ParallelDownloads', 'NewestFirst', 'GitFirst', 'CompareFolderA', 'CompareFolderB') {
                if ($null -ne $saved.$name -and [string]$saved.$name -ne '') { $defaults.$name = $saved.$name }
            }
        }
    }
    catch { }
    return $defaults
}

function Save-GuiSettings {
    param([Parameter(Mandatory = $true)]$Settings)
    try {
        New-Item -ItemType Directory -Force -Path $SettingsDir | Out-Null
        $Settings | ConvertTo-Json | Set-Content -LiteralPath $SettingsPath -Encoding UTF8
    }
    catch { }
}

# -----------------------------------------------------------------------------
# Interfaz
# -----------------------------------------------------------------------------
Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing
[System.Windows.Forms.Application]::EnableVisualStyles()

if (-not (Test-Path -LiteralPath $BackupScript -PathType Leaf)) {
    [System.Windows.Forms.MessageBox]::Show(
        "No se encontró Backup-GitHub.ps1 en:`n$PSScriptRoot`n`nDejá Backup-GitHub-GUI.ps1 en la misma carpeta que el script de backup.",
        'GitHub Release Backup', 'OK', 'Error') | Out-Null
    return
}

$settings = Read-GuiSettings
$script:CurrentRun = $null
$script:CurrentMode = $null
$script:CompareFolders = @([string]$settings.CompareFolderA, [string]$settings.CompareFolderB)
$script:CompareReport = $null

$form = New-Object System.Windows.Forms.Form
$form.Text = 'GitHub Release Backup'
$form.StartPosition = 'CenterScreen'
$form.Font = New-Object System.Drawing.Font('Segoe UI', 9)
$form.AutoScaleMode = [System.Windows.Forms.AutoScaleMode]::Font
$form.ClientSize = New-Object System.Drawing.Size(800, 600)
$form.MinimumSize = New-Object System.Drawing.Size(640, 480)

$layout = New-Object System.Windows.Forms.TableLayoutPanel
$layout.Dock = 'Fill'
$layout.Padding = New-Object System.Windows.Forms.Padding(10)
$layout.ColumnCount = 3
$layout.RowCount = 8
[void]$layout.ColumnStyles.Add((New-Object System.Windows.Forms.ColumnStyle('AutoSize')))
[void]$layout.ColumnStyles.Add((New-Object System.Windows.Forms.ColumnStyle('Percent', 100)))
[void]$layout.ColumnStyles.Add((New-Object System.Windows.Forms.ColumnStyle('AutoSize')))
for ($i = 0; $i -lt 6; $i++) { [void]$layout.RowStyles.Add((New-Object System.Windows.Forms.RowStyle('AutoSize'))) }
[void]$layout.RowStyles.Add((New-Object System.Windows.Forms.RowStyle('Percent', 100)))
[void]$layout.RowStyles.Add((New-Object System.Windows.Forms.RowStyle('AutoSize')))
$form.Controls.Add($layout)

function New-Label([string]$Text) {
    $label = New-Object System.Windows.Forms.Label
    $label.Text = $Text
    $label.AutoSize = $true
    $label.Anchor = 'Left'
    $label.Margin = New-Object System.Windows.Forms.Padding(3, 8, 6, 3)
    return $label
}

# Fila 0: repositorio
$lblRepo = New-Label 'Repositorios:'
$lblRepo.Anchor = 'Left, Top'
$layout.Controls.Add($lblRepo, 0, 0)
$txtRepo = New-Object System.Windows.Forms.TextBox
# Varias líneas: se puede pegar una lista de URLs, una por línea.
$txtRepo.Multiline = $true
$txtRepo.AcceptsReturn = $true
$txtRepo.ScrollBars = 'Vertical'
$txtRepo.WordWrap = $false
$txtRepo.Height = 80
# Anclado a los costados (no Dock Fill) para que la fila tome la altura del campo.
$txtRepo.Anchor = 'Left, Right'
$txtRepo.Margin = New-Object System.Windows.Forms.Padding(3, 5, 3, 3)
$txtRepo.Text = [string]$settings.Repository
$layout.Controls.Add($txtRepo, 1, 0)
$layout.SetColumnSpan($txtRepo, 2)

$lblRepoHint = New-Object System.Windows.Forms.Label
$lblRepoHint.Text = 'Una URL por línea (GitHub, GitLab, Codeberg, Gitea/Forgejo) o dueño/repo para GitHub; podés pegar varias. Si elegís un archivo de lista (.txt o .csv), se usa el archivo.'
$lblRepoHint.AutoSize = $true
$lblRepoHint.ForeColor = [System.Drawing.SystemColors]::GrayText
$layout.Controls.Add($lblRepoHint, 1, 1)
$layout.SetColumnSpan($lblRepoHint, 2)

# Fila 2: lista de repositorios (opcional; reemplaza al repositorio único)
$layout.Controls.Add((New-Label 'Lista de repositorios:'), 0, 2)
$txtList = New-Object System.Windows.Forms.TextBox
$txtList.Dock = 'Fill'
$txtList.Margin = New-Object System.Windows.Forms.Padding(3, 5, 3, 3)
$txtList.Text = [string]$settings.RepositoryList
$layout.Controls.Add($txtList, 1, 2)
$listButtons = New-Object System.Windows.Forms.FlowLayoutPanel
$listButtons.AutoSize = $true
$listButtons.WrapContents = $false
$listButtons.Margin = New-Object System.Windows.Forms.Padding(0)
$btnList = New-Object System.Windows.Forms.Button
$btnList.Text = 'Elegir...'
$btnList.AutoSize = $true
$btnListClear = New-Object System.Windows.Forms.Button
$btnListClear.Text = 'Quitar'
$btnListClear.AutoSize = $true
$listButtons.Controls.AddRange(@($btnList, $btnListClear))
$layout.Controls.Add($listButtons, 2, 2)

# Fila 3: destino
$layout.Controls.Add((New-Label 'Carpeta de destino:'), 0, 3)
$txtDest = New-Object System.Windows.Forms.TextBox
$txtDest.Dock = 'Fill'
$txtDest.Margin = New-Object System.Windows.Forms.Padding(3, 5, 3, 3)
$txtDest.Text = [string]$settings.Destination
$layout.Controls.Add($txtDest, 1, 3)
$btnBrowse = New-Object System.Windows.Forms.Button
$btnBrowse.Text = 'Elegir...'
$btnBrowse.AutoSize = $true
$layout.Controls.Add($btnBrowse, 2, 3)

# Fila 4: opciones
$options = New-Object System.Windows.Forms.FlowLayoutPanel
$options.AutoSize = $true
$options.WrapContents = $true
$options.Dock = 'Fill'
$chkSkipMirror = New-Object System.Windows.Forms.CheckBox
$chkSkipMirror.Text = 'Omitir Git mirror y bundle'
$chkSkipMirror.AutoSize = $true
$chkSkipMirror.Checked = [bool]$settings.SkipGitMirror
$chkSkipMirror.Margin = New-Object System.Windows.Forms.Padding(3, 6, 18, 3)
$chkSnapshot = New-Object System.Windows.Forms.CheckBox
$chkSnapshot.Text = 'Copia nueva en carpeta con fecha y hora'
$chkSnapshot.AutoSize = $true
$chkSnapshot.Checked = [bool]$settings.Snapshot
$chkSnapshot.Margin = New-Object System.Windows.Forms.Padding(3, 6, 18, 3)
$chkPreview = New-Object System.Windows.Forms.CheckBox
$chkPreview.Text = 'Elegir qué bajar antes de empezar'
$chkPreview.AutoSize = $true
$chkPreview.Checked = [bool]$settings.Preview
$chkPreview.Margin = New-Object System.Windows.Forms.Padding(3, 6, 18, 3)
$chkFast = New-Object System.Windows.Forms.CheckBox
$chkFast.Text = 'Descarga rápida (solo GitHub). Archivos a la vez:'
$chkFast.AutoSize = $true
$chkFast.Checked = [bool]$settings.FastDownload
$chkFast.Margin = New-Object System.Windows.Forms.Padding(3, 6, 3, 3)
$numParallel = New-Object System.Windows.Forms.NumericUpDown
$numParallel.Minimum = 2; $numParallel.Maximum = 16; $numParallel.Width = 50
$numParallel.Value = [Math]::Min(16, [Math]::Max(2, [int]$settings.ParallelDownloads))
$numParallel.Enabled = $chkFast.Checked
$chkFast.Add_CheckedChanged({ $numParallel.Enabled = $chkFast.Checked })
# Los dos juntos: si no entran en la fila, bajan los dos.
$fastGroup = New-Object System.Windows.Forms.FlowLayoutPanel
$fastGroup.AutoSize = $true
$fastGroup.WrapContents = $false
$fastGroup.Margin = New-Object System.Windows.Forms.Padding(0, 0, 18, 0)
$fastGroup.Controls.AddRange(@($chkFast, $numParallel))
$chkNewest = New-Object System.Windows.Forms.CheckBox
$chkNewest.Text = 'Empezar por lo más reciente (repositorios y releases)'
$chkNewest.AutoSize = $true
$chkNewest.Checked = [bool]$settings.NewestFirst
$chkNewest.Margin = New-Object System.Windows.Forms.Padding(3, 6, 18, 3)
$chkGitFirst = New-Object System.Windows.Forms.CheckBox
$chkGitFirst.Text = 'Guardar Git antes que los releases'
$chkGitFirst.AutoSize = $true
$chkGitFirst.Checked = [bool]$settings.GitFirst
$chkGitFirst.Enabled = -not $chkSkipMirror.Checked
$chkGitFirst.Margin = New-Object System.Windows.Forms.Padding(3, 6, 18, 3)
# Si Git se omite, no hay nada que adelantar.
$chkSkipMirror.Add_CheckedChanged({ $chkGitFirst.Enabled = -not $chkSkipMirror.Checked })
$lblRetry = New-Label 'Reintentos:'
$numRetry = New-Object System.Windows.Forms.NumericUpDown
$numRetry.Minimum = 1; $numRetry.Maximum = 10; $numRetry.Width = 55
$numRetry.Value = [Math]::Min(10, [Math]::Max(1, [int]$settings.RetryCount))
$lblDelay = New-Label 'Espera inicial (s):'
$lblDelay.Margin = New-Object System.Windows.Forms.Padding(18, 8, 6, 3)
$numDelay = New-Object System.Windows.Forms.NumericUpDown
$numDelay.Minimum = 1; $numDelay.Maximum = 60; $numDelay.Width = 55
$numDelay.Value = [Math]::Min(60, [Math]::Max(1, [int]$settings.RetryDelaySeconds))
$lblProvider = New-Label 'Plataforma:'
$cmbProvider = New-Object System.Windows.Forms.ComboBox
$cmbProvider.DropDownStyle = 'DropDownList'
$cmbProvider.Width = 240
$script:ProviderOptions = @(
    [PSCustomObject]@{ Text = 'Automática (por la URL)'; Value = 'Auto' },
    [PSCustomObject]@{ Text = 'GitHub'; Value = 'GitHub' },
    [PSCustomObject]@{ Text = 'Gitea / Forgejo / Codeberg'; Value = 'Gitea' },
    [PSCustomObject]@{ Text = 'GitLab'; Value = 'GitLab' },
    [PSCustomObject]@{ Text = 'Git genérico (solo mirror y bundle)'; Value = 'Git' }
)
foreach ($option in $script:ProviderOptions) { [void]$cmbProvider.Items.Add($option.Text) }
$savedProvider = [array]::IndexOf(@($script:ProviderOptions | ForEach-Object { $_.Value }), [string]$settings.Provider)
$cmbProvider.SelectedIndex = [Math]::Max(0, $savedProvider)
$lblRetry.Margin = New-Object System.Windows.Forms.Padding(18, 8, 6, 3)
$options.Controls.AddRange(@($lblProvider, $cmbProvider, $chkPreview, $chkNewest, $chkGitFirst, $chkSkipMirror, $chkSnapshot, $fastGroup, $lblRetry, $numRetry, $lblDelay, $numDelay))
$layout.Controls.Add($options, 1, 4)
$layout.SetColumnSpan($options, 2)

# Fila 5: botones
$buttons = New-Object System.Windows.Forms.FlowLayoutPanel
$buttons.AutoSize = $true
$buttons.Dock = 'Fill'
$btnBackup = New-Object System.Windows.Forms.Button
$btnBackup.Text = 'Hacer backup'
$btnBackup.AutoSize = $true
$btnVerify = New-Object System.Windows.Forms.Button
$btnVerify.Text = 'Verificar backup'
$btnVerify.AutoSize = $true
$btnCompare = New-Object System.Windows.Forms.Button
$btnCompare.Text = 'Comparar con el servidor'
$btnCompare.AutoSize = $true
$btnFolders = New-Object System.Windows.Forms.Button
$btnFolders.Text = 'Comparar carpetas...'
$btnFolders.AutoSize = $true
$btnCancel = New-Object System.Windows.Forms.Button
$btnCancel.Text = 'Cancelar'
$btnCancel.AutoSize = $true
$btnCancel.Enabled = $false
$btnOpen = New-Object System.Windows.Forms.Button
$btnOpen.Text = 'Abrir carpeta'
$btnOpen.AutoSize = $true
$btnOpenLog = New-Object System.Windows.Forms.Button
$btnOpenLog.Text = 'Abrir registro (.log)'
$btnOpenLog.AutoSize = $true
$btnOpenLog.Enabled = $false
# Aparece cuando hay un informe de una comparación de carpetas para abrir.
$btnOpenReport = New-Object System.Windows.Forms.Button
$btnOpenReport.Text = 'Abrir informe'
$btnOpenReport.AutoSize = $true
$btnOpenReport.Visible = $false
$buttons.Controls.AddRange(@($btnBackup, $btnVerify, $btnCompare, $btnFolders, $btnCancel, $btnOpen, $btnOpenLog, $btnOpenReport))
$layout.Controls.Add($buttons, 0, 5)
$layout.SetColumnSpan($buttons, 3)

# Fila 6: registro
$txtLog = New-Object System.Windows.Forms.TextBox
$txtLog.Multiline = $true
$txtLog.ReadOnly = $true
$txtLog.ScrollBars = 'Both'
$txtLog.WordWrap = $false
$txtLog.Dock = 'Fill'
$txtLog.Font = New-Object System.Drawing.Font('Consolas', 9)
$txtLog.BackColor = [System.Drawing.SystemColors]::Window
$layout.Controls.Add($txtLog, 0, 6)
$layout.SetColumnSpan($txtLog, 3)

# Fila 7: estado
$lblStatus = New-Object System.Windows.Forms.Label
$lblStatus.AutoSize = $true
$lblStatus.Text = 'Listo.'
$lblStatus.Margin = New-Object System.Windows.Forms.Padding(3, 6, 3, 3)
$layout.Controls.Add($lblStatus, 0, 7)
$layout.SetColumnSpan($lblStatus, 3)

$form.AcceptButton = $btnBackup

$timer = New-Object System.Windows.Forms.Timer
$timer.Interval = 200

function Add-LogLine([string]$Text) {
    $Text = $Text -replace '(?i)(://)(?!git@)[^/\s"''<>]*@', '$1(oculto)@'
    $txtLog.AppendText($Text + [Environment]::NewLine)
    if ($script:LogFilePath) {
        try { [IO.File]::AppendAllText($script:LogFilePath, $Text + [Environment]::NewLine, (New-Object System.Text.UTF8Encoding($false))) }
        catch { $script:LogFilePath = $null }
    }
}

function Set-Status([string]$Text, [System.Drawing.Color]$Color) {
    $lblStatus.Text = $Text
    $lblStatus.ForeColor = $Color
}

function Update-WaitStatus([string]$Line) {
    # Mientras el script espera por el límite del servidor, la ventana dice hasta qué hora;
    # con la línea siguiente ya volvió a trabajar.
    if ($Line -match 'L.MITE DE CONSULTAS: .* hasta las (\d\d:\d\d)') {
        $script:WaitingLimit = $true
        Set-Status "Esperando hasta las $($Matches[1]) por el límite de consultas. Después sigue solo." ([System.Drawing.Color]::DarkOrange)
    }
    elseif ($script:WaitingLimit) {
        $script:WaitingLimit = $false
        Set-Status $script:RunStatus ([System.Drawing.SystemColors]::ControlText)
    }
}

function Set-Running([bool]$Running) {
    foreach ($control in @($txtRepo, $txtList, $btnList, $btnListClear, $txtDest, $btnBrowse, $cmbProvider, $chkPreview, $chkNewest, $chkSkipMirror, $chkSnapshot, $chkFast, $numRetry, $numDelay, $btnBackup, $btnVerify, $btnCompare, $btnFolders)) {
        $control.Enabled = -not $Running
    }
    $chkGitFirst.Enabled = -not $Running -and -not $chkSkipMirror.Checked
    $numParallel.Enabled = -not $Running -and $chkFast.Checked
    $btnCancel.Enabled = $Running
    # Mientras corre, la ventana no se puede cerrar (ver FormClosing) y el título lo indica.
    $script:IsRunning = $Running
    $form.Text = if ($Running) { 'GitHub Release Backup — en curso (no cierres la ventana)' } else { 'GitHub Release Backup' }
}

function Get-SelectedProvider {
    return $script:ProviderOptions[[Math]::Max(0, $cmbProvider.SelectedIndex)].Value
}

function Get-PastedRepositories {
    # Líneas del campo Repositorios, sin vacías ni comentarios (#).
    return @(([string]$txtRepo.Text) -split "`r?`n" | ForEach-Object { $_.Trim() } | Where-Object { $_ -and -not $_.StartsWith('#') })
}

function New-PastedListFile {
    # Guarda la lista pegada como .txt para pasarla al script con -RepositoryList.
    param([string[]]$Urls, [string]$Name = 'lista-pegada')
    $dir = Join-Path $SettingsDir 'listas-pegadas'
    New-Item -ItemType Directory -Force -Path $dir | Out-Null
    $path = Join-Path $dir ('{0}_{1}.txt' -f $Name, (Get-Date -Format 'yyyyMMdd_HHmmss'))
    [IO.File]::WriteAllLines($path, $Urls, (New-Object System.Text.UTF8Encoding($false)))
    return $path
}

function Get-ValidatedInput {
    $listPath = $txtList.Text.Trim()
    $repoInfo = $null
    $pastedCount = 0
    $pasted = @(Get-PastedRepositories)
    if (-not $listPath -and @($pasted | Where-Object { $_ -match $script:UrlCredential }).Count -gt 0) {
        [System.Windows.Forms.MessageBox]::Show("La URL trae un usuario o un token antes del @. Sacalo y probá de nuevo: no hace falta para repositorios públicos, y así no queda guardado en los registros.", 'GitHub Release Backup', 'OK', 'Warning') | Out-Null
        $txtRepo.Focus() | Out-Null
        return $null
    }
    if (-not $listPath -and $pasted.Count -gt 1) {
        # Varias URLs pegadas: se validan todas antes de empezar.
        $invalid = @($pasted | Where-Object { -not (Resolve-RepositoryInput -Text $_ -Provider (Get-SelectedProvider)) })
        if ($invalid.Count -gt 0) {
            [System.Windows.Forms.MessageBox]::Show(("Estas líneas no son URLs de repositorio válidas:`n`n{0}" -f (($invalid | Select-Object -First 10) -join "`n")), 'GitHub Release Backup', 'OK', 'Warning') | Out-Null
            $txtRepo.Focus() | Out-Null
            return $null
        }
        try { $listPath = New-PastedListFile -Urls $pasted }
        catch {
            [System.Windows.Forms.MessageBox]::Show("No se pudo guardar la lista pegada: $($_.Exception.Message)", 'GitHub Release Backup', 'OK', 'Error') | Out-Null
            return $null
        }
        $pastedCount = $pasted.Count
    }
    elseif ($listPath) {
        if (-not (Test-Path -LiteralPath $listPath -PathType Leaf)) {
            [System.Windows.Forms.MessageBox]::Show("No se encontró la lista de repositorios:`n$listPath", 'GitHub Release Backup', 'OK', 'Warning') | Out-Null
            return $null
        }
        $listPath = [IO.Path]::GetFullPath($listPath)
    }
    else {
        $firstLine = if ($pasted.Count -gt 0) { $pasted[0] } else { '' }
        $repoInfo = Resolve-RepositoryInput -Text $firstLine -Provider (Get-SelectedProvider)
    }
    if (-not $listPath -and -not $repoInfo) {
        [System.Windows.Forms.MessageBox]::Show('Ingresá la URL del repositorio (por ejemplo https://github.com/dueño/repo, https://gitlab.com/grupo/proyecto o https://codeberg.org/dueño/repo) o dueño/repo para GitHub.', 'GitHub Release Backup', 'OK', 'Warning') | Out-Null
        $txtRepo.Focus() | Out-Null
        return $null
    }
    $destination = $txtDest.Text.Trim()
    if (-not $destination) {
        [System.Windows.Forms.MessageBox]::Show('Elegí una carpeta de destino.', 'GitHub Release Backup', 'OK', 'Warning') | Out-Null
        $txtDest.Focus() | Out-Null
        return $null
    }
    try { $destination = [IO.Path]::GetFullPath($destination) }
    catch {
        [System.Windows.Forms.MessageBox]::Show("La carpeta de destino no es válida:`n$destination", 'GitHub Release Backup', 'OK', 'Warning') | Out-Null
        return $null
    }
    return [PSCustomObject]@{ Repo = $repoInfo; List = $listPath; PastedCount = $pastedCount; Destination = $destination }
}

function Show-PreviewDialog {
    # Lista el último release y el último commit de cada repositorio para elegir qué
    # bajar. Devuelve $null si se cancela, o los repositorios marcados.
    param([Parameter(Mandatory = $true)][hashtable]$Parameters, [string[]]$Switches = @())

    $dialog = New-Object System.Windows.Forms.Form
    $dialog.Name = 'PreviewDialog'
    $dialog.Text = 'Elegir qué bajar'
    $dialog.StartPosition = 'CenterParent'
    $dialog.Font = $form.Font
    $dialog.AutoScaleMode = [System.Windows.Forms.AutoScaleMode]::Font
    $dialog.ClientSize = New-Object System.Drawing.Size(940, 420)
    $dialog.MinimumSize = New-Object System.Drawing.Size(640, 300)
    $dialog.MinimizeBox = $false
    $dialog.ShowInTaskbar = $false

    $grid = New-Object System.Windows.Forms.TableLayoutPanel
    $grid.Dock = 'Fill'
    $grid.Padding = New-Object System.Windows.Forms.Padding(10)
    $grid.ColumnCount = 1
    $grid.RowCount = 3
    [void]$grid.ColumnStyles.Add((New-Object System.Windows.Forms.ColumnStyle('Percent', 100)))
    [void]$grid.RowStyles.Add((New-Object System.Windows.Forms.RowStyle('AutoSize')))
    [void]$grid.RowStyles.Add((New-Object System.Windows.Forms.RowStyle('Percent', 100)))
    [void]$grid.RowStyles.Add((New-Object System.Windows.Forms.RowStyle('AutoSize')))
    $dialog.Controls.Add($grid)

    $lblInfo = New-Object System.Windows.Forms.Label
    $lblInfo.AutoSize = $true
    $lblInfo.Margin = New-Object System.Windows.Forms.Padding(3, 3, 3, 8)
    $lblInfo.Text = 'Consultando los repositorios...'
    $grid.Controls.Add($lblInfo, 0, 0)

    $listRepos = New-Object System.Windows.Forms.ListView
    $listRepos.View = 'Details'
    $listRepos.CheckBoxes = $true
    $listRepos.FullRowSelect = $true
    $listRepos.ShowItemToolTips = $true
    $listRepos.HeaderStyle = 'Nonclickable'
    $listRepos.Dock = 'Fill'
    # El ancho de las columnas no se ajusta solo a la escala de la pantalla.
    $graphics = $form.CreateGraphics(); $scale = $graphics.DpiX / 96; $graphics.Dispose()
    foreach ($column in @(@('Repositorio', 300), @('Último release', 130), @('Publicado', 115), @('Último commit', 115), @('Estado', 250))) { [void]$listRepos.Columns.Add($column[0], [int]($column[1] * $scale)) }
    $grid.Controls.Add($listRepos, 0, 1)

    $bar = New-Object System.Windows.Forms.FlowLayoutPanel
    $bar.AutoSize = $true
    $bar.Dock = 'Fill'
    $makeButton = { param($Text) $button = New-Object System.Windows.Forms.Button; $button.Text = $Text; $button.AutoSize = $true; $button }
    $btnAccept = & $makeButton 'Bajar los marcados'
    $btnAccept.Enabled = $false
    $btnAccept.DialogResult = [System.Windows.Forms.DialogResult]::OK
    $btnNo = & $makeButton 'Cancelar'
    $btnNo.DialogResult = [System.Windows.Forms.DialogResult]::Cancel
    $btnAll = & $makeButton 'Marcar todos'
    $btnAll.Margin = New-Object System.Windows.Forms.Padding(30, 3, 3, 3)
    $btnNews = & $makeButton 'Solo con novedades'
    $btnNone = & $makeButton 'Ninguno'
    $bar.Controls.AddRange(@($btnAccept, $btnNo, $btnAll, $btnNews, $btnNone))
    $grid.Controls.Add($bar, 0, 2)
    $dialog.AcceptButton = $btnAccept
    $dialog.CancelButton = $btnNo

    $state = @{ Run = $null; Done = $false; Failure = ''; Total = 0 }
    # "Sin novedades" arranca sin marcar; lo que no se pudo consultar del todo, marcado.
    $wanted = { param($Row) $Row.Status -notin @('UP_TO_DATE', 'ERROR') }
    $refresh = {
        $checked = $listRepos.CheckedItems.Count
        $btnAccept.Text = if ($state.Done -and $listRepos.Items.Count -eq 0) { 'Bajar igual' } else { "Bajar los marcados ($checked)" }
        $btnAccept.Enabled = $state.Done -and ($checked -gt 0 -or $listRepos.Items.Count -eq 0)
    }
    # Fechas como "2026-12-23 21:50": el orden alfabético es el cronológico.
    $newest = { param($Row) [string](@($Row.ReleaseDate, $Row.LastCommit) | Sort-Object | Select-Object -Last 1) }
    $finish = {
        $state.Done = $true
        $ordered = $chkNewest.Checked -and $listRepos.Items.Count -gt 1
        if ($ordered) {
            # Del más reciente al más antiguo: así se ve en qué orden se va a bajar.
            $rows = @($listRepos.Items | ForEach-Object { [PSCustomObject]@{ Item = $_; Checked = $_.Checked; Date = (& $newest $_.Tag); Index = [int]$_.Tag.Index } } | Sort-Object @{ Expression = { $_.Date }; Descending = $true }, @{ Expression = { $_.Index }; Descending = $false })
            $listRepos.Items.Clear()
            foreach ($entry in $rows) { [void]$listRepos.Items.Add($entry.Item); $entry.Item.Checked = $entry.Checked }
        }
        $count = $listRepos.Items.Count
        $news = @($listRepos.Items | Where-Object { & $wanted $_.Tag }).Count
        $lblInfo.Text = if ($count -eq 0) { "No se pudo consultar: $($state.Failure)" }
            elseif ($count -lt $state.Total) { "Se consultaron $count de $($state.Total); los demás no aparecen. $($state.Failure)" }
            else { "Repositorios: $count. Con algo para bajar: $news. Marcá los que quieras bajar ahora.$(if ($ordered) { ' Se empieza por el primero.' })" }
        & $refresh
    }
    $listRepos.Add_ItemChecked({ & $refresh })
    $btnAll.Add_Click({ foreach ($item in $listRepos.Items) { $item.Checked = $true } })
    $btnNone.Add_Click({ foreach ($item in $listRepos.Items) { $item.Checked = $false } })
    $btnNews.Add_Click({ foreach ($item in $listRepos.Items) { $item.Checked = [bool](& $wanted $item.Tag) } })

    $previewTimer = New-Object System.Windows.Forms.Timer
    $previewTimer.Interval = 200
    $previewTimer.Add_Tick({
        try {
            $result = Read-AvailableLines -Run $state.Run
            foreach ($line in $result.Lines) {
                if ($line.Text -like '`[PREVIEW`] *') {
                    $row = $line.Text.Substring(10) | ConvertFrom-Json
                    $item = $listRepos.Items.Add([string]$row.Repository)
                    foreach ($text in @($row.LastRelease, $row.ReleaseDate, $row.LastCommit, $row.Detail)) { [void]$item.SubItems.Add([string]$text) }
                    $item.Tag = $row
                    $item.ToolTipText = [string]$row.Detail
                    if ($row.Status -eq 'UP_TO_DATE') { $item.ForeColor = [System.Drawing.SystemColors]::GrayText }
                    elseif ($row.Status -in @('ERROR', 'UNKNOWN')) { $item.ForeColor = [System.Drawing.Color]::Firebrick }
                    $item.Checked = [bool](& $wanted $row)
                    $state.Total = [int]$row.Total
                    $lblInfo.Text = "Consultando los repositorios: $($row.Index) de $($row.Total)..."
                }
                elseif ($line.Text -match '\[ERROR\] (.+)$') { $state.Failure = $Matches[1] }
            }
            if ($result.Finished) { $previewTimer.Stop(); & $finish }
        }
        catch { $previewTimer.Stop(); $state.Failure = $_.Exception.Message; & $finish }
    })

    try {
        $query = @{}
        foreach ($name in 'Repository', 'RepositoryList', 'Destination', 'Provider') { if ($Parameters.ContainsKey($name)) { $query[$name] = $Parameters[$name] } }
        $state.Run = Start-BackupProcess -Command (New-BackupCommand -ScriptPath $BackupScript -Parameters $query -Switches (@('Preview') + @($Switches | Where-Object { $_ -eq 'Snapshot' })))
        $previewTimer.Start()
        if ($dialog.ShowDialog($form) -ne [System.Windows.Forms.DialogResult]::OK) { return $null }
        $chosen = @($listRepos.Items | Where-Object { $_.Checked } | ForEach-Object { [string]$_.Tag.Repository })
        return [PSCustomObject]@{ Repositories = $chosen; All = ($chosen.Count -eq $listRepos.Items.Count -and ($listRepos.Items.Count -eq 0 -or $listRepos.Items.Count -eq $state.Total)) }
    }
    finally {
        $previewTimer.Stop()
        $previewTimer.Dispose()
        if ($state.Run) { Stop-ProcessTree $state.Run.Process; $state.Run.Process.Dispose() }
        $dialog.Dispose()
    }
}

function Save-CurrentSettings {
    param([string]$Destination = $txtDest.Text.Trim())
    Save-GuiSettings ([PSCustomObject]@{
        Repository        = ($txtRepo.Text.Trim() -replace $script:UrlCredential, '$1')
        Destination       = $Destination
        SkipGitMirror     = $chkSkipMirror.Checked
        Provider          = (Get-SelectedProvider)
        RepositoryList    = $txtList.Text.Trim()
        Snapshot          = $chkSnapshot.Checked
        Preview           = $chkPreview.Checked
        FastDownload      = $chkFast.Checked
        ParallelDownloads = [int]$numParallel.Value
        NewestFirst       = $chkNewest.Checked
        GitFirst          = $chkGitFirst.Checked
        RetryCount        = [int]$numRetry.Value
        RetryDelaySeconds = [int]$numDelay.Value
        CompareFolderA    = $script:CompareFolders[0]
        CompareFolderB    = $script:CompareFolders[1]
    })
}

function Start-ScriptProcess {
    # Lanza un script en otro proceso y muestra su salida en la ventana.
    param(
        [Parameter(Mandatory = $true)][string]$Mode,
        [Parameter(Mandatory = $true)][string]$ScriptPath,
        [Parameter(Mandatory = $true)][hashtable]$Parameters,
        [string[]]$Switches = @(),
        [Parameter(Mandatory = $true)][string]$FileLabel,
        [Parameter(Mandatory = $true)][string]$Header,
        [Parameter(Mandatory = $true)][string]$StatusText
    )
    $script:CompareResult = $null
    $btnOpenReport.Visible = $false
    $txtLog.Clear()
    $script:LogFilePath = New-GuiLogPath -Mode $Mode -RepoName $FileLabel
    $btnOpenLog.Enabled = [bool]$script:LogFilePath
    Add-LogLine $Header

    try {
        $command = New-BackupCommand -ScriptPath $ScriptPath -Parameters $Parameters -Switches $Switches
        $script:CurrentRun = Start-BackupProcess -Command $command
    }
    catch {
        Add-LogLine "[ERROR] No se pudo iniciar el proceso: $($_.Exception.Message)"
        Add-LogFileHint
        Set-Status 'No se pudo iniciar.' ([System.Drawing.Color]::Firebrick)
        return
    }

    $script:CurrentMode = $Mode
    $script:RunStatus = $StatusText
    $script:WaitingLimit = $false
    Set-Running $true
    Set-Status $StatusText ([System.Drawing.SystemColors]::ControlText)
    $timer.Start()
}

function Start-Run([string]$Mode) {
    $inputValues = Get-ValidatedInput
    if (-not $inputValues) { return }

    Save-CurrentSettings -Destination $inputValues.Destination

    $parameters = @{ Destination = $inputValues.Destination }
    if ($inputValues.List) { $parameters.RepositoryList = $inputValues.List } else { $parameters.Repository = $inputValues.Repo.Url }
    $selectedProvider = Get-SelectedProvider
    if ($selectedProvider -ne 'Auto') { $parameters.Provider = $selectedProvider }
    $switches = @()
    if ($Mode -eq 'Compare') {
        $switches += 'Compare'
    }
    elseif ($Mode -eq 'Verify') {
        $switches += 'VerifyOnly'
    }
    else {
        $parameters.RetryCount = [int]$numRetry.Value
        $parameters.RetryDelaySeconds = [int]$numDelay.Value
        if ($chkSkipMirror.Checked) { $switches += 'SkipGitMirror' }
        if ($chkSnapshot.Checked) { $switches += 'Snapshot' }
        if ($chkFast.Checked) { $switches += 'FastDownload'; $parameters.ParallelDownloads = [int]$numParallel.Value }
        if ($chkNewest.Checked) { $switches += 'NewestFirst' }
        if ($chkGitFirst.Checked -and -not $chkSkipMirror.Checked) { $switches += 'GitFirst' }
        if ($chkPreview.Checked) {
            $choice = Show-PreviewDialog -Parameters $parameters -Switches $switches
            if (-not $choice) { Set-Status 'No se empezó el backup.' ([System.Drawing.SystemColors]::ControlText); return }
            # Los repositorios van en el orden de la ventana: con las fechas ya consultadas, no se consultan de nuevo.
            if ($inputValues.List -and (-not $choice.All -or ($chkNewest.Checked -and $choice.Repositories.Count -gt 0))) { $parameters.RepositorySelection = New-PastedListFile -Urls $choice.Repositories -Name 'seleccion' }
        }
    }
    $script:LastBackupFolder = $null
    $script:LastRunRoot = $null
    $script:HistoryRewritten = $false
    $script:LastRunWasList = [bool]$inputValues.List
    $runLabel = if ($inputValues.PastedCount -gt 0) { '{0} repositorios pegados' -f $inputValues.PastedCount } elseif ($inputValues.List) { 'lista ' + [IO.Path]::GetFileName($inputValues.List) } else { '{0}/{1}' -f $inputValues.Repo.Owner, $inputValues.Repo.Repo }
    $runFileLabel = if ($inputValues.PastedCount -gt 0) { 'lista_pegada' } elseif ($inputValues.List) { 'lista_' + [IO.Path]::GetFileNameWithoutExtension($inputValues.List) } else { '{0}_{1}' -f $inputValues.Repo.Owner, $inputValues.Repo.Repo }

    $title = switch ($Mode) { 'Verify' { 'Verificando' } 'Compare' { 'Comparando con el servidor' } default { 'Backup de' } }
    $statusText = switch ($Mode) { 'Verify' { 'Verificando backup...' } 'Compare' { 'Comparando con el servidor...' } default { 'Haciendo backup...' } }
    Start-ScriptProcess -Mode $Mode -ScriptPath $BackupScript -Parameters $parameters -Switches $switches -FileLabel $runFileLabel -Header ("=== {0} {1} en {2} ===" -f $title, $runLabel, $inputValues.Destination) -StatusText $statusText
}

function Test-FolderPair {
    # Devuelve el problema para mostrar, o $null si se pueden comparar.
    param([string]$FolderA, [string]$FolderB)
    foreach ($entry in @(@('A', $FolderA), @('B', $FolderB))) {
        if (-not $entry[1]) { return "Elegí la carpeta $($entry[0])." }
        if (-not (Test-Path -LiteralPath $entry[1] -PathType Container)) { return "No se encontró la carpeta $($entry[0]):`n$($entry[1])" }
    }
    $full = @(@($FolderA, $FolderB) | ForEach-Object { [IO.Path]::GetFullPath($_).TrimEnd('\', '/') + [IO.Path]::DirectorySeparatorChar })
    if ($full[0] -eq $full[1]) { return 'Elegiste la misma carpeta dos veces.' }
    if ($full[0].StartsWith($full[1], [StringComparison]::OrdinalIgnoreCase) -or $full[1].StartsWith($full[0], [StringComparison]::OrdinalIgnoreCase)) {
        return 'Una carpeta está dentro de la otra. Elegí dos carpetas separadas.'
    }
    return $null
}

function Select-CompareFolder {
    param([Parameter(Mandatory = $true)]$TextBox, [Parameter(Mandatory = $true)]$Owner, [string]$Description)
    $picker = New-Object System.Windows.Forms.FolderBrowserDialog
    $picker.Description = $Description
    $picker.ShowNewFolderButton = $false
    foreach ($start in @($TextBox.Text.Trim(), $txtDest.Text.Trim())) {
        if ($start -and (Test-Path -LiteralPath $start -PathType Container)) { $picker.SelectedPath = $start; break }
    }
    if ($picker.ShowDialog($Owner) -eq [System.Windows.Forms.DialogResult]::OK) { $TextBox.Text = $picker.SelectedPath }
    $picker.Dispose()
}

function Show-FoldersDialog {
    # Pide las dos carpetas. Devuelve $null si se cancela.
    $dialog = New-Object System.Windows.Forms.Form
    $dialog.Name = 'FoldersDialog'
    $dialog.Text = 'Comparar carpetas'
    $dialog.StartPosition = 'CenterParent'
    $dialog.FormBorderStyle = 'FixedDialog'
    $dialog.MaximizeBox = $false
    $dialog.MinimizeBox = $false
    $dialog.ShowInTaskbar = $false
    $dialog.Font = $form.Font
    $dialog.AutoScaleMode = [System.Windows.Forms.AutoScaleMode]::Font
    $dialog.ClientSize = New-Object System.Drawing.Size(640, 190)

    $grid = New-Object System.Windows.Forms.TableLayoutPanel
    $grid.Dock = 'Fill'
    $grid.Padding = New-Object System.Windows.Forms.Padding(10)
    $grid.ColumnCount = 3
    $grid.RowCount = 4
    [void]$grid.ColumnStyles.Add((New-Object System.Windows.Forms.ColumnStyle('AutoSize')))
    [void]$grid.ColumnStyles.Add((New-Object System.Windows.Forms.ColumnStyle('Percent', 100)))
    [void]$grid.ColumnStyles.Add((New-Object System.Windows.Forms.ColumnStyle('AutoSize')))
    [void]$grid.RowStyles.Add((New-Object System.Windows.Forms.RowStyle('AutoSize')))
    [void]$grid.RowStyles.Add((New-Object System.Windows.Forms.RowStyle('AutoSize')))
    [void]$grid.RowStyles.Add((New-Object System.Windows.Forms.RowStyle('Percent', 100)))
    [void]$grid.RowStyles.Add((New-Object System.Windows.Forms.RowStyle('AutoSize')))
    $dialog.Controls.Add($grid)

    $boxes = @()
    for ($row = 0; $row -lt 2; $row++) {
        $grid.Controls.Add((New-Label ('Carpeta {0}:' -f @('A', 'B')[$row])), 0, $row)
        $box = New-Object System.Windows.Forms.TextBox
        $box.Dock = 'Fill'
        $box.Margin = New-Object System.Windows.Forms.Padding(3, 5, 3, 3)
        $box.Text = $script:CompareFolders[$row]
        $grid.Controls.Add($box, 1, $row)
        $boxes += $box
    }
    $boxA = $boxes[0]
    $boxB = $boxes[1]
    $pickA = New-Object System.Windows.Forms.Button
    $pickA.Text = 'Elegir...'
    $pickA.AutoSize = $true
    $pickA.Add_Click({ Select-CompareFolder -TextBox $boxA -Owner $dialog -Description 'Carpeta A' })
    $grid.Controls.Add($pickA, 2, 0)
    $pickB = New-Object System.Windows.Forms.Button
    $pickB.Text = 'Elegir...'
    $pickB.AutoSize = $true
    $pickB.Add_Click({ Select-CompareFolder -TextBox $boxB -Owner $dialog -Description 'Carpeta B' })
    $grid.Controls.Add($pickB, 2, 1)

    $hint = New-Object System.Windows.Forms.Label
    $hint.Text = 'Compara todos los archivos por SHA256 y arma un informe con lo que cambió, separando releases, código fuente y Git. Solo lee: no cambia nada en ninguna de las dos.'
    $hint.Dock = 'Fill'
    $hint.ForeColor = [System.Drawing.SystemColors]::GrayText
    $hint.Margin = New-Object System.Windows.Forms.Padding(3, 8, 3, 3)
    $grid.Controls.Add($hint, 0, 2)
    $grid.SetColumnSpan($hint, 3)

    $actions = New-Object System.Windows.Forms.FlowLayoutPanel
    $actions.AutoSize = $true
    $actions.Dock = 'Fill'
    $actions.FlowDirection = 'RightToLeft'
    $close = New-Object System.Windows.Forms.Button
    $close.Text = 'Cerrar'
    $close.AutoSize = $true
    $close.DialogResult = [System.Windows.Forms.DialogResult]::Cancel
    $accept = New-Object System.Windows.Forms.Button
    $accept.Text = 'Comparar'
    $accept.AutoSize = $true
    $accept.Add_Click({
        $problem = Test-FolderPair -FolderA $boxA.Text.Trim() -FolderB $boxB.Text.Trim()
        if ($problem) { [System.Windows.Forms.MessageBox]::Show($problem, 'Comparar carpetas', 'OK', 'Warning') | Out-Null; return }
        $dialog.DialogResult = [System.Windows.Forms.DialogResult]::OK
    })
    $actions.Controls.AddRange(@($close, $accept))
    $grid.Controls.Add($actions, 0, 3)
    $grid.SetColumnSpan($actions, 3)
    $dialog.AcceptButton = $accept
    $dialog.CancelButton = $close

    $answer = $dialog.ShowDialog($form)
    $chosen = @($boxA.Text.Trim(), $boxB.Text.Trim())
    $dialog.Dispose()
    if ($answer -ne [System.Windows.Forms.DialogResult]::OK) { return $null }
    return [PSCustomObject]@{ A = [IO.Path]::GetFullPath($chosen[0]); B = [IO.Path]::GetFullPath($chosen[1]) }
}

function Start-FolderCompare {
    if (-not (Test-Path -LiteralPath $CompareScript -PathType Leaf)) {
        [System.Windows.Forms.MessageBox]::Show("No se encontró Compare-Folders.ps1 en:`n$PSScriptRoot", 'GitHub Release Backup', 'OK', 'Error') | Out-Null
        return
    }
    $folders = Show-FoldersDialog
    if (-not $folders) { return }
    $script:CompareFolders = @($folders.A, $folders.B)
    $script:CompareReport = $null
    Save-CurrentSettings
    Start-ScriptProcess -Mode 'Folders' -ScriptPath $CompareScript -Parameters @{ FolderA = $folders.A; FolderB = $folders.B } -FileLabel 'carpetas' -Header ("=== Comparando {0} con {1} ===" -f $folders.A, $folders.B) -StatusText 'Comparando carpetas...'
}

function Stop-CurrentRun {
    if ($script:CurrentRun) { Stop-ProcessTree $script:CurrentRun.Process }
}

function Stop-ProcessTree($process) {
    if (-not $process.HasExited) {
        # taskkill /T termina también los procesos hijos (git, descargas).
        & "$env:SystemRoot\System32\taskkill.exe" /PID $process.Id /T /F 2>&1 | Out-Null
    }
}

function Add-LogFileHint {
    if ($script:LogFilePath) {
        $path = $script:LogFilePath
        Add-LogLine "Registro guardado en: $path"
        $script:LogFilePath = $null
        $script:LastLogFilePath = $path
    }
    else {
        $txtLog.AppendText('[AVISO] No se pudo guardar el registro en un archivo.' + [Environment]::NewLine)
    }
}

function Complete-Run {
    $timer.Stop()
    $run = $script:CurrentRun
    $exitCode = $run.Process.ExitCode
    $run.Process.Dispose()
    $script:CurrentRun = $null
    Set-Running $false

    if ($script:Cancelled) {
        $detail = if ($script:CurrentMode -in @('Folders', 'Verify', 'Compare')) { '=== Cancelado. ' } else { '=== Cancelado. Las descargas incompletas (.partial) se reintentan en la próxima ejecución. ' }
        Add-LogLine ($detail + (Get-Date -Format 'yyyy-MM-dd HH:mm:ss') + ' ===')
        Add-LogFileHint
        Set-Status 'Cancelado.' ([System.Drawing.Color]::DarkOrange)
        $script:Cancelled = $false
        return
    }

    if ($script:CurrentMode -eq 'Compare' -and $script:CompareResult) {
        # Verde, todo igual; naranja, el servidor tiene otra cosa; rojo, hay algo dañado o no se pudo.
        $color = if ($exitCode -eq 0) { [System.Drawing.Color]::ForestGreen }
            elseif ($exitCode -eq 2 -and $script:CompareResult -notmatch 'dañados: [1-9]') { [System.Drawing.Color]::DarkOrange }
            else { [System.Drawing.Color]::Firebrick }
        $result = $script:CompareResult.Substring(0, 1).ToUpper() + $script:CompareResult.Substring(1)
        Set-Status $(if ($exitCode -eq 0) { $result } else { "$result Mirá el detalle en el registro." }) $color
    }
    elseif ($script:CurrentMode -eq 'Folders') {
        # Sin la línea RESULTADO la comparación no terminó, diga lo que diga el código.
        if (-not $script:CompareResult) { Set-Status 'No se pudo comparar. Revisá el registro.' ([System.Drawing.Color]::Firebrick) }
        else {
            # En la barra entran las dos primeras frases; el resto está en el registro y en el informe.
            $short = if ($script:CompareResult -match '^(.+?\.\s.+?\.)(\s|$)') { $Matches[1] } else { $script:CompareResult }
            $color = if ($exitCode -eq 0) { [System.Drawing.Color]::ForestGreen }
                elseif ($exitCode -eq 2 -and $short -notmatch '^(CAMBIARON RELEASES|IGUALES ENTRE SÍ, PERO ALTERADOS)') { [System.Drawing.Color]::DarkOrange }
                else { [System.Drawing.Color]::Firebrick }
            Set-Status $short $color
        }
        $btnOpenReport.Visible = [bool]($script:CompareReport -and (Test-Path -LiteralPath $script:CompareReport))
    }
    else { switch ($exitCode) {
        0 {
            if ($script:HistoryRewritten) {
                Set-Status 'Backup completo. Alguien reescribió o borró historia en el servidor: la versión anterior quedó conservada (ver HISTORIA-REESCRITA.txt).' ([System.Drawing.Color]::DarkOrange)
            }
            else {
                $message = if ($script:CurrentMode -eq 'Verify') { 'Verificación correcta: todos los archivos están bien.' } else { 'Backup completado sin errores.' }
                Set-Status $message ([System.Drawing.Color]::ForestGreen)
            }
        }
        2 {
            Set-Status 'La verificación encontró archivos faltantes o modificados (código 2). Revisá el registro.' ([System.Drawing.Color]::Firebrick)
        }
        default {
            Set-Status ("Terminó con errores (código {0}). Revisá el registro." -f $exitCode) ([System.Drawing.Color]::Firebrick)
        }
    } }
    Add-LogLine ("=== Fin (código de salida {0}) {1:yyyy-MM-dd HH:mm:ss} ===" -f $exitCode, (Get-Date))
    Add-LogFileHint
}

$timer.Add_Tick({
    if (-not $script:CurrentRun) { $timer.Stop(); return }
    try {
        $result = Read-AvailableLines -Run $script:CurrentRun
        foreach ($line in $result.Lines) {
            # La carpeta real del backup la informa el script ("Destino: ...").
            if (-not $line.IsError -and $line.Text -match '\[INFO\] Destino: (.+)$') { $script:LastBackupFolder = $Matches[1].Trim() }
            if (-not $line.IsError -and $line.Text -match '\[INFO\] Carpeta de esta copia: (.+)$') { $script:LastRunRoot = $Matches[1].Trim() }
            if (-not $line.IsError -and $line.Text -match 'HISTORIA REESCRITA') { $script:HistoryRewritten = $true }
            if (-not $line.IsError) { Update-WaitStatus $line.Text }
            if (-not $line.IsError -and $line.Text -match '\] Resultado: (.+)$') { $script:CompareResult = $Matches[1].Trim() }
            if (-not $line.IsError -and $script:CurrentMode -eq 'Folders' -and $line.Text -match '\] INFORME: (.+)$') { $script:CompareReport = $Matches[1].Trim() }
            if ($line.IsError) { Add-LogLine ('[stderr] ' + $line.Text) } else { Add-LogLine $line.Text }
        }
        if ($result.Finished) { Complete-Run }
    }
    catch {
        $timer.Stop()
        Add-LogLine "[ERROR] $($_.Exception.Message)"
        Set-Running $false
    }
})

$btnBrowse.Add_Click({
    $dialog = New-Object System.Windows.Forms.FolderBrowserDialog
    $dialog.Description = 'Carpeta donde se guardan los backups'
    $dialog.ShowNewFolderButton = $true
    if ($txtDest.Text -and (Test-Path -LiteralPath $txtDest.Text)) { $dialog.SelectedPath = $txtDest.Text }
    if ($dialog.ShowDialog($form) -eq [System.Windows.Forms.DialogResult]::OK) {
        $txtDest.Text = $dialog.SelectedPath
    }
    $dialog.Dispose()
})

$btnOpenLog.Add_Click({
    $path = if ($script:LogFilePath) { $script:LogFilePath } else { $script:LastLogFilePath }
    if ($path -and (Test-Path -LiteralPath $path)) {
        Start-Process -FilePath 'notepad.exe' -ArgumentList ('"{0}"' -f $path)
    }
})

$btnList.Add_Click({
    $dialog = New-Object System.Windows.Forms.OpenFileDialog
    $dialog.Title = 'Lista de repositorios'
    $dialog.Filter = 'Listas de repositorios (*.txt;*.csv)|*.txt;*.csv|Todos los archivos (*.*)|*.*'
    if ($txtList.Text -and (Test-Path -LiteralPath $txtList.Text)) { $dialog.FileName = $txtList.Text }
    if ($dialog.ShowDialog($form) -eq [System.Windows.Forms.DialogResult]::OK) { $txtList.Text = $dialog.FileName }
    $dialog.Dispose()
})
$btnListClear.Add_Click({ $txtList.Text = '' })

$btnBackup.Add_Click({ Start-Run 'Backup' })
$btnVerify.Add_Click({ Start-Run 'Verify' })
$btnCompare.Add_Click({ Start-Run 'Compare' })
$btnFolders.Add_Click({ Start-FolderCompare })
$btnOpenReport.Add_Click({
    if (-not $script:CompareReport -or -not (Test-Path -LiteralPath $script:CompareReport)) { return }
    # Se abre en el navegador predeterminado.
    try { Start-Process -FilePath $script:CompareReport }
    catch { [System.Windows.Forms.MessageBox]::Show("No se pudo abrir el informe:`n$($script:CompareReport)", 'GitHub Release Backup', 'OK', 'Warning') | Out-Null }
})

$btnCancel.Add_Click({
    # "No" es el botón por defecto: un Enter o un espacio sin querer no cancela.
    $question = if ($script:CurrentMode -eq 'Backup') { "¿Cancelar la ejecución en curso?`n`nLas descargas incompletas se retoman la próxima vez." } else { '¿Cancelar la ejecución en curso?' }
    $answer = [System.Windows.Forms.MessageBox]::Show($question, 'GitHub Release Backup', [System.Windows.Forms.MessageBoxButtons]::YesNo, [System.Windows.Forms.MessageBoxIcon]::Question, [System.Windows.Forms.MessageBoxDefaultButton]::Button2)
    if ($answer -eq [System.Windows.Forms.DialogResult]::Yes) {
        $script:Cancelled = $true
        Set-Status 'Cancelando...' ([System.Drawing.Color]::DarkOrange)
        Stop-CurrentRun
    }
})

$btnOpen.Add_Click({
    $destination = $txtDest.Text.Trim()
    if (-not $destination) { return }
    $target = $destination
    $pastedForOpen = @(Get-PastedRepositories)
    $repoInfo = if ($pastedForOpen.Count -eq 1) { Resolve-RepositoryInput -Text $pastedForOpen[0] -Provider (Get-SelectedProvider) } else { $null }
    if ($script:LastRunWasList) {
        # Una lista: la carpeta de la copia (si se creó una) o el destino.
        if ($script:LastRunRoot -and (Test-Path -LiteralPath $script:LastRunRoot)) { $target = $script:LastRunRoot }
    }
    elseif ($script:LastBackupFolder -and (Test-Path -LiteralPath $script:LastBackupFolder) -and
        $script:LastBackupFolder.StartsWith($destination, [StringComparison]::OrdinalIgnoreCase)) {
        $target = $script:LastBackupFolder
    }
    elseif ($repoInfo) {
        $repoFolder = Join-Path $destination $repoInfo.Repo
        if (Test-Path -LiteralPath $repoFolder) { $target = $repoFolder }
    }
    if (Test-Path -LiteralPath $target) {
        Start-Process -FilePath 'explorer.exe' -ArgumentList ('"{0}"' -f $target)
    }
    else {
        [System.Windows.Forms.MessageBox]::Show("La carpeta todavía no existe:`n$target", 'GitHub Release Backup', 'OK', 'Information') | Out-Null
    }
})

$form.Add_FormClosing({
    param($eventSender, $e)
    if (-not $script:IsRunning) { return }

    # Apagado o cierre de sesión de Windows, o el Administrador de tareas: no se
    # puede impedir; se detiene el backup para no dejar procesos sueltos.
    if ($e.CloseReason -in @([System.Windows.Forms.CloseReason]::WindowsShutDown, [System.Windows.Forms.CloseReason]::TaskManagerClosing)) {
        $timer.Stop()
        Stop-CurrentRun
        return
    }

    # Con una ejecución en curso, la ventana no se cierra: primero hay que cancelar.
    $e.Cancel = $true
    [System.Windows.Forms.MessageBox]::Show(
        "Hay una ejecución en curso, así que la ventana no se cierra.`n`nSi querés detenerla, tocá Cancelar y, cuando termine, cerrá la ventana.",
        'GitHub Release Backup', [System.Windows.Forms.MessageBoxButtons]::OK, [System.Windows.Forms.MessageBoxIcon]::Information) | Out-Null
})

$script:Cancelled = $false
$script:IsRunning = $false
$script:HistoryRewritten = $false
$script:CompareResult = $null
$script:LastLogFilePath = $null
$script:LastBackupFolder = $null
$script:LastRunRoot = $null
$script:LastRunWasList = $false
[void]$form.ShowDialog()
$timer.Dispose()
$form.Dispose()
