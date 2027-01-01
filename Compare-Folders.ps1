param(
    [Parameter(Mandatory=$true)][string]$FolderA,
    [Parameter(Mandatory=$true)][string]$FolderB
)

# Compara dos carpetas archivo por archivo, por contenido (SHA256), y explica qué
# cambió. Si son backups, separa los archivos de releases (que no deberían cambiar
# nunca) del código fuente y del historial Git (que se vuelven a generar).
# Solo lee: no escribe, mueve ni borra nada en ninguna de las dos.
#
# Códigos de salida: 0 = mismo contenido, 2 = hay diferencias o algo para revisar,
# 1 = error o comparación incompleta (algo no se pudo leer).

$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
$script:MaxListed = 50     # por tipo, en pantalla; el informe los tiene todos
$script:MaxDetailed = 300  # archivos sueltos a los que se les analiza el contenido

function Write-Log {
    param(
        [Parameter(Mandatory=$true)][string]$Message,
        [ValidateSet('INFO','WARN','ERROR','SUCCESS')][string]$Level = 'INFO'
    )
    $line = "{0} [{1}] {2}" -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $Level, $Message
    switch ($Level) {
        'ERROR'   { Write-Host $line -ForegroundColor Red }
        'WARN'    { Write-Host $line -ForegroundColor Yellow }
        'SUCCESS' { Write-Host $line -ForegroundColor Green }
        default   { Write-Host $line }
    }
}

function Format-Size([long]$Bytes) {
    if ($Bytes -ge 1GB) { return '{0:N2} GB' -f ($Bytes / 1GB) }
    if ($Bytes -ge 1MB) { return '{0:N1} MB' -f ($Bytes / 1MB) }
    if ($Bytes -ge 1KB) { return '{0:N1} KB' -f ($Bytes / 1KB) }
    return "$Bytes bytes"
}

function Format-Count([int]$Count, [string]$One, [string]$Many) {
    if ($Count -eq 1) { return "1 $One" }
    return "$Count $Many"
}

function Get-ShortHash([string]$Hash) {
    if ($Hash.Length -gt 12) { return $Hash.Substring(0, 12) }
    return $Hash
}

function Resolve-Folder {
    param([Parameter(Mandatory=$true)][string]$Path, [Parameter(Mandatory=$true)][string]$Label)
    if (-not (Test-Path -LiteralPath $Path -PathType Container)) { throw "No se encontró la carpeta ${Label}: $Path" }
    $full = (Get-Item -LiteralPath ([IO.Path]::GetFullPath((Resolve-Path -LiteralPath $Path).ProviderPath)) -Force).FullName
    $trimmed = $full.TrimEnd('\', '/')
    # La raíz de una unidad (D:\) necesita la barra final.
    if (-not $trimmed -or $trimmed -match '^[A-Za-z]:$') { return $full }
    return $trimmed
}

function Get-FolderPrefix([string]$Folder) {
    $separator = [string][IO.Path]::DirectorySeparatorChar
    if ($Folder.EndsWith($separator)) { return $Folder }
    return $Folder + $separator
}

# -----------------------------------------------------------------------------
# Lectura de carpetas
# -----------------------------------------------------------------------------
function Get-FolderContent {
    # Recorre la carpeta. Lo que no se puede listar queda anotado: nunca se da por
    # igual algo que no se leyó.
    param([Parameter(Mandatory=$true)][string]$Root, [Parameter(Mandatory=$true)][string]$Label)

    $files = New-Object 'System.Collections.Generic.Dictionary[string,object]' ([StringComparer]::Ordinal)
    $unreadable = New-Object System.Collections.Generic.List[object]
    $links = New-Object System.Collections.Generic.List[string]
    $prefixLength = (Get-FolderPrefix $Root).Length
    [long]$bytes = 0

    $pending = New-Object System.Collections.Generic.Stack[string]
    $pending.Push($Root)
    while ($pending.Count -gt 0) {
        $folder = $pending.Pop()
        $problems = $null
        $children = @(Get-ChildItem -LiteralPath $folder -Force -ErrorAction SilentlyContinue -ErrorVariable problems)
        if (@($problems).Count -gt 0) {
            $relative = if ($folder.Length -ge $prefixLength) { $folder.Substring($prefixLength) } else { '' }
            $unreadable.Add([PSCustomObject]@{ Key = $relative.Replace('\', '/'); Relative = $relative; Message = $problems[0].Exception.Message })
        }
        foreach ($child in $children) {
            $relative = $child.FullName.Substring($prefixLength)
            if ($child.PSIsContainer) {
                # Un enlace a otra carpeta puede salir de la carpeta o volver a ella
                # sin fin. OneDrive también usa este atributo, pero sin LinkType.
                $isLink = ($child.Attributes -band [IO.FileAttributes]::ReparsePoint) -and ([string]$child.LinkType -in @('Junction', 'SymbolicLink'))
                if ($isLink) { $links.Add($relative) } else { $pending.Push($child.FullName) }
                continue
            }
            $key = $relative.Replace('\', '/')
            $files[$key] = [PSCustomObject]@{ Key = $key; Relative = $relative; FullName = $child.FullName; Length = [long]$child.Length; Modified = $child.LastWriteTime; Hash = $null; Problem = $null }
            $bytes += [long]$child.Length
        }
    }
    return [PSCustomObject]@{ Label = $Label; Root = $Root; Files = $files; Bytes = $bytes; Unreadable = $unreadable; Links = $links }
}

function Open-FileForReading([string]$Path, [long]$Length = 1MB) {
    # ReadWrite: permite leer un archivo que otro programa tiene abierto (un registro en uso).
    # El búfer acompaña al tamaño: reservar 1 MB por cada archivo chico es lento.
    $buffer = [int][Math]::Min(1MB, [Math]::Max(4KB, $Length))
    return [IO.FileStream]::new($Path, [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]::ReadWrite, $buffer, [IO.FileOptions]::SequentialScan)
}

function Add-FileHash {
    # Calcula el SHA256 de todos los archivos de una carpeta.
    param([Parameter(Mandatory=$true)]$Content)
    $sha = [Security.Cryptography.SHA256]::Create()
    $watch = [Diagnostics.Stopwatch]::StartNew()
    [long]$done = 0
    $count = 0
    try {
        foreach ($file in $Content.Files.Values) {
            try {
                $stream = Open-FileForReading $file.FullName $file.Length
                try { $file.Hash = ([BitConverter]::ToString($sha.ComputeHash($stream)) -replace '-', '').ToLowerInvariant() }
                finally { $stream.Dispose() }
            }
            catch {
                $reason = if ($_.Exception.InnerException) { $_.Exception.InnerException.Message } else { $_.Exception.Message }
                $file.Problem = $reason
            }
            $done += $file.Length
            $count++
            if ($watch.Elapsed.TotalSeconds -ge 5) {
                $watch.Restart()
                Write-Log -Message ("Leyendo {0}: {1} de {2} archivos ({3} de {4})" -f $Content.Label, $count, $Content.Files.Count, (Format-Size $done), (Format-Size $Content.Bytes))
            }
        }
    }
    finally { $sha.Dispose() }
}

# -----------------------------------------------------------------------------
# Historial Git: el mismo historial puede quedar empaquetado con otros bytes
# -----------------------------------------------------------------------------
# Un backup guarda acá la versión anterior de cada rama o tag que el servidor
# reescribió o borró: refs/respaldo/<heads|tags>/<nombre>/<commit>.
$script:KeptPrefix = 'refs/respaldo/'
$script:OnlyKeptIn = @{ A = 0; B = 0 }

function Compare-RefMap {
    # Devuelve las ramas, tags o referencias que no apuntan al mismo commit.
    param([Parameter(Mandatory=$true)]$RefsA, [Parameter(Mandatory=$true)]$RefsB)
    $changes = @()
    foreach ($name in @($RefsA.Keys)) {
        if (-not $RefsB.ContainsKey($name)) { $changes += [PSCustomObject]@{ Name = $name; A = $RefsA[$name]; B = '' } }
        elseif ($RefsA[$name] -cne $RefsB[$name]) { $changes += [PSCustomObject]@{ Name = $name; A = $RefsA[$name]; B = $RefsB[$name] } }
    }
    foreach ($name in @($RefsB.Keys)) {
        if (-not $RefsA.ContainsKey($name)) { $changes += [PSCustomObject]@{ Name = $name; A = ''; B = $RefsB[$name] } }
    }
    return $changes
}

function Read-GitBundle {
    # Lee las ramas y tags de un .bundle y comprueba la suma de control de su
    # paquete, sin necesitar Git ni extraer nada.
    param([Parameter(Mandatory=$true)][string]$Path)

    $stream = Open-FileForReading $Path
    try {
        $latin = [Text.Encoding]::GetEncoding(28591)
        $size = 1MB
        $headerEnd = -1
        while ($headerEnd -lt 0) {
            $length = [int][Math]::Min([long]$size, $stream.Length)
            $bytes = New-Object byte[] $length
            $stream.Position = 0
            $read = 0
            while ($read -lt $length) {
                $n = $stream.Read($bytes, $read, $length - $read)
                if ($n -le 0) { throw 'no se pudo leer completo.' }
                $read += $n
            }
            $headerEnd = $latin.GetString($bytes).IndexOf("`n`nPACK", [StringComparison]::Ordinal)
            if ($headerEnd -ge 0) { break }
            if ($length -eq $stream.Length -or $size -ge 512MB) { throw 'no tiene el formato de un bundle de Git.' }
            $size = $size * 4
        }
        $lines = [Text.Encoding]::UTF8.GetString($bytes, 0, $headerEnd) -split "`n"
        if ($lines[0] -notmatch '^# v\d+ git bundle$') { throw 'no tiene el formato de un bundle de Git.' }

        $refs = New-Object 'System.Collections.Generic.Dictionary[string,string]' ([StringComparer]::Ordinal)
        $algorithm = 'SHA1'
        foreach ($line in ($lines | Select-Object -Skip 1)) {
            if ($line -eq '@object-format=sha256') { $algorithm = 'SHA256' }
            elseif ($line -match '^-([0-9a-f]+)') { $refs["(requiere) $($Matches[1])"] = $Matches[1] }
            elseif ($line -match '^([0-9a-f]+) (.+)$') { $refs[$Matches[2]] = $Matches[1] }
        }

        $hasher = if ($algorithm -eq 'SHA256') { [Security.Cryptography.SHA256]::Create() } else { [Security.Cryptography.SHA1]::Create() }
        try {
            $trailerLength = [int]($hasher.HashSize / 8)
            $stream.Position = $headerEnd + 2
            [long]$left = $stream.Length - $stream.Position - $trailerLength
            if ($left -le 0) { throw 'está incompleto.' }
            $buffer = New-Object byte[] 1048576
            while ($left -gt 0) {
                $n = $stream.Read($buffer, 0, [int][Math]::Min([long]$buffer.Length, $left))
                if ($n -le 0) { throw 'está incompleto.' }
                [void]$hasher.TransformBlock($buffer, 0, $n, $buffer, 0)
                $left -= $n
            }
            [void]$hasher.TransformFinalBlock($buffer, 0, 0)
            $trailer = New-Object byte[] $trailerLength
            $read = 0
            while ($read -lt $trailerLength) {
                $n = $stream.Read($trailer, $read, $trailerLength - $read)
                if ($n -le 0) { throw 'está incompleto.' }
                $read += $n
            }
            if ([BitConverter]::ToString($hasher.Hash) -ne [BitConverter]::ToString($trailer)) { throw 'está dañado: no coincide su suma de control.' }
        }
        finally { $hasher.Dispose() }
        return [PSCustomObject]@{ Refs = $refs }
    }
    finally { $stream.Dispose() }
}

function Invoke-GitRead {
    # Git de solo lectura, por Process: así Windows PowerShell 5.1 no toma los
    # mensajes de Git como errores y los nombres con acentos llegan bien.
    param([Parameter(Mandatory=$true)][string[]]$Arguments, [switch]$KeepBlank)
    $git = Get-Command git -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
    if (-not $git) { throw 'Git no está instalado.' }
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = $git.Source
    $psi.Arguments = (@($Arguments | ForEach-Object { '"' + $_.Replace('"', '\"') + '"' }) -join ' ')
    $psi.UseShellExecute = $false
    $psi.CreateNoWindow = $true
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $psi.StandardOutputEncoding = New-Object System.Text.UTF8Encoding($false)
    $psi.StandardErrorEncoding = New-Object System.Text.UTF8Encoding($false)
    $psi.EnvironmentVariables['LC_ALL'] = 'C'
    $psi.EnvironmentVariables['GIT_OPTIONAL_LOCKS'] = '0'
    foreach ($name in 'GIT_DIR', 'GIT_WORK_TREE', 'GIT_OBJECT_DIRECTORY', 'GIT_ALTERNATE_OBJECT_DIRECTORIES') { $psi.EnvironmentVariables.Remove($name) }
    $process = [System.Diagnostics.Process]::Start($psi)
    try {
        $errorTask = $process.StandardError.ReadToEndAsync()
        $output = $process.StandardOutput.ReadToEnd()
        $process.WaitForExit()
        return [PSCustomObject]@{
            ExitCode = $process.ExitCode
            Output   = @($output.TrimEnd("`n") -split "`r?`n" | Where-Object { $_ -or $KeepBlank })
            Errors   = @($errorTask.Result -split "`r?`n" | Where-Object { $_ })
        }
    }
    finally { $process.Dispose() }
}

function Read-GitMirror {
    # Ramas y tags del mirror, después de comprobar que no esté dañado.
    param([Parameter(Mandatory=$true)][string]$Path)

    $listed = Invoke-GitRead -Arguments @('--git-dir', $Path, 'for-each-ref', '--format=%(objectname) %(refname)')
    if ($listed.ExitCode -ne 0) { throw ('Git no lo pudo abrir: {0}' -f ($listed.Errors | Select-Object -First 1)) }
    $refs = New-Object 'System.Collections.Generic.Dictionary[string,string]' ([StringComparer]::Ordinal)
    foreach ($line in $listed.Output) {
        $parts = $line -split ' ', 2
        if ($parts.Count -eq 2) { $refs[$parts[1]] = $parts[0] }
    }
    $refs['HEAD'] = ([IO.File]::ReadAllText((Join-Path $Path 'HEAD'))).Trim()
    return [PSCustomObject]@{ Refs = $refs }
}

function Get-GitMirrorDamage {
    # Relee todos los objetos: el nombre de cada uno es el hash de su contenido.
    param([Parameter(Mandatory=$true)][string]$Path)
    $check = Invoke-GitRead -Arguments @('--git-dir', $Path, 'fsck', '--full', '--no-dangling', '--no-progress')
    if ($check.ExitCode -eq 0) { return $null }
    # "error in commit <id>: ..." es un objeto íntegro pero mal formado de origen,
    # algo común en repositorios viejos: no es un daño de la copia.
    $serious = @($check.Errors + $check.Output | Where-Object { $_ -notmatch '^(error|warning) in \w+ [0-9a-f]+: ' -and $_ -notmatch '^(notice|warning): ' })
    if ($serious.Count -eq 0) { return $null }
    return $serious[0]
}

# -----------------------------------------------------------------------------
# Detalle: qué cambió adentro de cada archivo
# -----------------------------------------------------------------------------
function New-DetailBlock([string]$Title, [string[]]$Lines, [string]$Kind = 'list') {
    return [PSCustomObject]@{ Title = $Title; Lines = @($Lines); Kind = $Kind }
}

function Read-Fully {
    # Stream.Read puede devolver menos de lo pedido: insiste hasta completar o llegar al final.
    param($Stream, [byte[]]$Buffer, [int]$Count)
    $read = 0
    while ($read -lt $Count) {
        $n = $Stream.Read($Buffer, $read, $Count - $read)
        if ($n -le 0) { break }
        $read += $n
    }
    return $read
}

function Test-TarHeader([byte[]]$Header) {
    return ($Header.Length -ge 512 -and [Text.Encoding]::ASCII.GetString($Header, 257, 5) -eq 'ustar')
}

function Get-ArchiveKind([string]$Path) {
    # Por contenido y no por extensión: un .apk o un .nupkg también son ZIP.
    $stream = Open-FileForReading $Path 4KB
    try {
        $start = New-Object byte[] 512
        $read = Read-Fully $stream $start 512
        if ($read -ge 4 -and $start[0] -eq 0x50 -and $start[1] -eq 0x4B -and ($start[2] -in 3, 5)) { return 'zip' }
        if ($read -eq 512 -and (Test-TarHeader $start)) { return 'tar' }
        if ($read -ge 2 -and $start[0] -eq 0x1F -and $start[1] -eq 0x8B) {
            $stream.Position = 0
            $gzip = New-Object IO.Compression.GZipStream($stream, [IO.Compression.CompressionMode]::Decompress, $true)
            try {
                $read = Read-Fully $gzip $start 512
                if ($read -eq 512 -and (Test-TarHeader $start)) { return 'tar.gz' }
            }
            catch { }
            finally { $gzip.Dispose() }
        }
        return ''
    }
    finally { $stream.Dispose() }
}

function Add-ArchiveEntry {
    param($Archive, [string]$Name, [long]$Size, [string]$Hash, $Bytes)
    if ($Name.StartsWith('./')) { $Name = $Name.Substring(2) }
    $unique = $Name
    $n = 2
    while ($Archive.Entries.ContainsKey($unique)) { $unique = "$Name (repetido $n)"; $n++ }
    $Archive.Entries[$unique] = [PSCustomObject]@{ Size = $Size; Hash = $Hash }
    if ($null -ne $Bytes) { $Archive.Captured[$unique] = $Bytes }
}

function Read-TarContent {
    param($Stream, $Archive, $Wanted, $Sha)
    $utf8 = [Text.Encoding]::UTF8
    $header = New-Object byte[] 512
    $longName = $null
    $longLink = $null
    $pax = @{}
    while ($true) {
        $n = Read-Fully $Stream $header 512
        if ($n -eq 0 -or ($n -eq 512 -and $header[0] -eq 0)) { break }
        if ($n -lt 512 -or -not (Test-TarHeader $header)) { throw 'está dañado o incompleto.' }

        $type = [int]$header[156]
        $isMeta = $type -in 0x78, 0x67, 0x4C, 0x4B   # x, g, L, K
        [long]$size = 0
        if (-not $isMeta -and $pax.ContainsKey('size')) { $size = [long]$pax['size'] }
        elseif ($header[124] -band 0x80) { for ($i = 125; $i -lt 136; $i++) { $size = $size * 256 + $header[$i] } }
        else {
            $octal = [Text.Encoding]::ASCII.GetString($header, 124, 12).Trim([char[]](0, 32))
            if ($octal) { $size = [Convert]::ToInt64($octal, 8) }
        }
        # Enlaces, carpetas y dispositivos no llevan datos.
        if ($type -in 0x31, 0x32, 0x33, 0x34, 0x35, 0x36) { $size = 0 }
        [long]$padded = [Math]::Ceiling($size / 512) * 512

        if ($isMeta) {
            if ($size -gt 16MB) { throw 'está dañado.' }
            $data = New-Object byte[] ([int]$padded)
            if ((Read-Fully $Stream $data ([int]$padded)) -lt $padded) { throw 'está incompleto.' }
            if ($type -eq 0x4C) { $longName = $utf8.GetString($data, 0, [int]$size).TrimEnd([char]0) }
            elseif ($type -eq 0x4B) { $longLink = $utf8.GetString($data, 0, [int]$size).TrimEnd([char]0) }
            else {
                $position = 0
                while ($position -lt $size) {
                    $space = [Array]::IndexOf($data, [byte]0x20, $position)
                    if ($space -lt 0) { break }
                    $length = 0
                    if (-not [int]::TryParse($utf8.GetString($data, $position, $space - $position), [ref]$length) -or $length -le 0 -or $position + $length -gt $size) { break }
                    $pair = $utf8.GetString($data, $space + 1, $position + $length - $space - 2) -split '=', 2
                    if ($pair.Count -eq 2) {
                        # git archive guarda acá el commit del que salió el archivo.
                        if ($type -eq 0x67) { if ($pair[0] -eq 'comment' -and $pair[1] -match '^[0-9a-f]{40,64}$') { $Archive.Commit = $pair[1] } }
                        else { $pax[$pair[0]] = $pair[1] }
                    }
                    $position += $length
                }
            }
            continue
        }

        if ($pax.ContainsKey('path')) { $name = $pax['path'] }
        elseif ($longName) { $name = $longName }
        else {
            $name = $utf8.GetString($header, 0, 100).Split([char]0)[0]
            # El campo "prefix" solo existe en el formato ustar estricto.
            if ($header[262] -eq 0) {
                $prefix = $utf8.GetString($header, 345, 155).Split([char]0)[0]
                if ($prefix) { $name = "$prefix/$name" }
            }
        }

        if ($type -in 0, 0x30, 0x37) {
            if ($padded -le 4MB) {
                $data = New-Object byte[] ([int]$padded)
                if ((Read-Fully $Stream $data ([int]$padded)) -lt $padded) { throw 'está incompleto.' }
                $hash = [BitConverter]::ToString($Sha.ComputeHash($data, 0, [int]$size)).Replace('-', '').ToLowerInvariant()
                $captured = $null
                if ($Wanted.Contains($name)) { $captured = New-Object byte[] ([int]$size); [Array]::Copy($data, $captured, [int]$size) }
                Add-ArchiveEntry $Archive $name $size $hash $captured
            }
            else {
                $buffer = New-Object byte[] 1048576
                [long]$left = $size
                $large = [Security.Cryptography.SHA256]::Create()
                try {
                    while ($left -gt 0) {
                        $n = $Stream.Read($buffer, 0, [int][Math]::Min([long]$buffer.Length, $left))
                        if ($n -le 0) { throw 'está incompleto.' }
                        [void]$large.TransformBlock($buffer, 0, $n, $buffer, 0)
                        $left -= $n
                    }
                    [void]$large.TransformFinalBlock($buffer, 0, 0)
                    $hash = [BitConverter]::ToString($large.Hash).Replace('-', '').ToLowerInvariant()
                }
                finally { $large.Dispose() }
                $rest = [int]($padded - $size)
                if ((Read-Fully $Stream $buffer $rest) -lt $rest) { throw 'está incompleto.' }
                Add-ArchiveEntry $Archive $name $size $hash $null
            }
        }
        elseif ($type -in 0x31, 0x32) {
            $target = if ($pax.ContainsKey('linkpath')) { $pax['linkpath'] } elseif ($longLink) { $longLink } else { $utf8.GetString($header, 157, 100).Split([char]0)[0] }
            Add-ArchiveEntry $Archive $name 0 "enlace a $target" $null
        }
        $pax = @{}
        $longName = $null
        $longLink = $null
    }
}

function Read-ArchiveContent {
    # Lista lo que hay adentro con el SHA256 de cada archivo. No extrae nada a
    # disco. -Capture devuelve además los bytes de los archivos pedidos.
    param([string]$Path, [string]$Kind, [string[]]$Capture = @())
    $archive = [PSCustomObject]@{
        Entries  = New-Object 'System.Collections.Generic.Dictionary[string,object]' ([StringComparer]::Ordinal)
        Captured = New-Object 'System.Collections.Generic.Dictionary[string,object]' ([StringComparer]::Ordinal)
        Commit   = ''
    }
    $wanted = New-Object 'System.Collections.Generic.HashSet[string]' ([StringComparer]::Ordinal)
    foreach ($name in $Capture) { [void]$wanted.Add($name) }
    $sha = [Security.Cryptography.SHA256]::Create()
    $stream = Open-FileForReading $Path
    try {
        if ($Kind -eq 'zip') {
            # git archive guarda el commit en el comentario del ZIP, al final del archivo.
            $tail = New-Object byte[] ([int][Math]::Min($stream.Length, 1024))
            [void]$stream.Seek(-$tail.Length, [IO.SeekOrigin]::End)
            [void](Read-Fully $stream $tail $tail.Length)
            if ([Text.Encoding]::GetEncoding(28591).GetString($tail) -cmatch 'PK\x05\x06[\s\S]{16}[\x28\x40]\x00([0-9a-f]{40,64})$') { $archive.Commit = $Matches[1] }
            $stream.Position = 0
            $zip = New-Object IO.Compression.ZipArchive($stream, [IO.Compression.ZipArchiveMode]::Read, $true)
            try {
                foreach ($entry in $zip.Entries) {
                    if ($entry.FullName.EndsWith('/') -and $entry.Length -eq 0) { continue }
                    $content = $entry.Open()
                    try {
                        $captured = $null
                        if ($wanted.Contains($entry.FullName)) {
                            $memory = New-Object IO.MemoryStream
                            $content.CopyTo($memory)
                            $captured = $memory.ToArray()
                            $hash = $sha.ComputeHash($captured)
                        }
                        else { $hash = $sha.ComputeHash($content) }
                    }
                    finally { $content.Dispose() }
                    Add-ArchiveEntry $archive $entry.FullName $entry.Length ([BitConverter]::ToString($hash).Replace('-', '').ToLowerInvariant()) $captured
                }
            }
            finally { $zip.Dispose() }
        }
        elseif ($Kind -eq 'tar') { Read-TarContent -Stream $stream -Archive $archive -Wanted $wanted -Sha $sha }
        else {
            $gzip = New-Object IO.Compression.GZipStream($stream, [IO.Compression.CompressionMode]::Decompress, $true)
            try {
                Read-TarContent -Stream $gzip -Archive $archive -Wanted $wanted -Sha $sha
                # Llegar hasta el final hace que se compruebe la suma de control del GZIP.
                $rest = New-Object byte[] 65536
                while ($gzip.Read($rest, 0, $rest.Length) -gt 0) { }
            }
            finally { $gzip.Dispose() }
        }
    }
    finally { $stream.Dispose(); $sha.Dispose() }
    return $archive
}

function Get-ArchiveRoot($Archive) {
    # Carpeta única que envuelve todo (GitHub usa repo-version/). '' si no hay.
    $root = $null
    foreach ($name in $Archive.Entries.Keys) {
        $slash = $name.IndexOf('/')
        if ($slash -le 0) { return '' }
        $first = $name.Substring(0, $slash + 1)
        if ($null -eq $root) { $root = $first } elseif ($root -cne $first) { return '' }
    }
    return [string]$root
}

function ConvertTo-Text([byte[]]$Bytes) {
    # Texto del archivo, o $null si es binario.
    if ($Bytes.Length -ge 2 -and (($Bytes[0] -eq 0xFF -and $Bytes[1] -eq 0xFE) -or ($Bytes[0] -eq 0xFE -and $Bytes[1] -eq 0xFF))) {
        $encoding = if ($Bytes[0] -eq 0xFF) { [Text.Encoding]::Unicode } else { [Text.Encoding]::BigEndianUnicode }
        return $encoding.GetString($Bytes, 2, $Bytes.Length - 2)
    }
    if ([Array]::IndexOf($Bytes, [byte]0) -ge 0) { return $null }
    try { return (New-Object Text.UTF8Encoding($false, $true)).GetString($Bytes).TrimStart([char]0xFEFF) }
    catch { return [Text.Encoding]::GetEncoding(28591).GetString($Bytes) }
}

function Get-TextDiff {
    # Diferencias línea por línea. Usa Git si está; si no, muestra el tramo que cambia.
    param([string]$TextA, [string]$TextB, [int]$MaxLines = 200)
    if ($TextA -ceq $TextB) { return @('(el texto es igual: cambia la codificación del archivo)') }
    $endingsChange = $TextA.Contains("`r`n") -ne $TextB.Contains("`r`n")
    $TextA = $TextA.Replace("`r`n", "`n")
    $TextB = $TextB.Replace("`r`n", "`n")
    if ($TextA -ceq $TextB) { return @('(el texto es igual: solo cambian los fines de línea, CRLF o LF)') }

    $lines = $null
    try {
        $fileA = Join-Path $script:TempDir 'a.txt'
        $fileB = Join-Path $script:TempDir 'b.txt'
        $plain = New-Object Text.UTF8Encoding($false)
        [IO.File]::WriteAllText($fileA, $TextA, $plain)
        [IO.File]::WriteAllText($fileB, $TextB, $plain)
        $diff = Invoke-GitRead -KeepBlank -Arguments @('diff', '--no-index', '--no-color', '--no-ext-diff', '--no-textconv', '-U2', '--', $fileA, $fileB)
        if ($diff.ExitCode -eq 1) {
            $start = 0
            while ($start -lt $diff.Output.Count -and -not $diff.Output[$start].StartsWith('@@')) { $start++ }
            if ($start -lt $diff.Output.Count) { $lines = @($diff.Output[$start..($diff.Output.Count - 1)]) }
        }
    }
    catch { }
    if (-not $lines) {
        $a = @($TextA -split "`n")
        $b = @($TextB -split "`n")
        $top = 0
        while ($top -lt $a.Count -and $top -lt $b.Count -and $a[$top] -ceq $b[$top]) { $top++ }
        $bottom = 0
        while ($bottom -lt $a.Count - $top -and $bottom -lt $b.Count - $top -and $a[$a.Count - 1 - $bottom] -ceq $b[$b.Count - 1 - $bottom]) { $bottom++ }
        $lines = @("@@ desde la línea $($top + 1) @@")
        if ($a.Count - $bottom -gt $top) { $lines += @($a[$top..($a.Count - $bottom - 1)] | Select-Object -First $MaxLines | ForEach-Object { "-$_" }) }
        if ($b.Count - $bottom -gt $top) { $lines += @($b[$top..($b.Count - $bottom - 1)] | Select-Object -First $MaxLines | ForEach-Object { "+$_" }) }
    }
    $total = $lines.Count
    $lines = @($lines | Select-Object -First $MaxLines | ForEach-Object { if ($_.Length -gt 300) { $_.Substring(0, 300) + '...' } else { $_ } })
    if ($total -gt $MaxLines) { $lines += "... y $($total - $MaxLines) líneas más" }
    if ($endingsChange) { $lines = @('(además cambian los fines de línea, CRLF o LF)') + $lines }
    return $lines
}

function Get-BinaryFact {
    # Dónde y cuánto cambian dos archivos binarios.
    param([string]$PathA, [string]$PathB)
    $blockSize = 65536
    $streamA = Open-FileForReading $PathA
    try {
        $streamB = Open-FileForReading $PathB
        try {
            $bufferA = New-Object byte[] $blockSize
            $bufferB = New-Object byte[] $blockSize
            [long]$common = [Math]::Min($streamA.Length, $streamB.Length)
            [long]$position = 0
            [long]$first = -1
            [long]$blocks = 0
            [long]$changedBlocks = 0
            [long]$changedBytes = 0
            $sample = ''
            while ($position -lt $common) {
                $n = [int][Math]::Min([long]$blockSize, $common - $position)
                if ($n -lt $blockSize) { $bufferA = New-Object byte[] $n; $bufferB = New-Object byte[] $n }
                if ((Read-Fully $streamA $bufferA $n) -lt $n -or (Read-Fully $streamB $bufferB $n) -lt $n) { break }
                $blocks++
                if (-not [Linq.Enumerable]::SequenceEqual([byte[]]$bufferA, [byte[]]$bufferB)) {
                    $changedBlocks++
                    # Contar byte por byte es lento: solo mientras sean pocos bloques.
                    if ($changedBlocks -le 8) {
                        for ($i = 0; $i -lt $n; $i++) {
                            if ($bufferA[$i] -eq $bufferB[$i]) { continue }
                            $changedBytes++
                            if ($first -lt 0) { $first = $position + $i; $sample = 'en A es {0:X2} y en B es {1:X2}' -f $bufferA[$i], $bufferB[$i] }
                        }
                    }
                }
                $position += $n
            }
            $facts = @()
            if ($first -ge 0) { $facts += ('Primera diferencia en el byte {0:N0} (0x{0:X}): {1}.' -f $first, $sample) }
            if ($changedBlocks -gt 0 -and $changedBlocks -le 8) { $facts += ('Bytes distintos en la parte común: {0:N0} de {1:N0}.' -f $changedBytes, $common) }
            elseif ($changedBlocks -gt 0) { $facts += ('Cambian {0:N0} de {1:N0} bloques de 64 KB ({2:N0} %).' -f $changedBlocks, $blocks, (100 * $changedBlocks / $blocks)) }
            if ($streamA.Length -ne $streamB.Length) {
                $longer = if ($streamA.Length -gt $streamB.Length) { 'A' } else { 'B' }
                $extra = [Math]::Abs($streamA.Length - $streamB.Length)
                if ($changedBlocks -eq 0) { $facts += ('El de {0} es igual hasta donde termina el otro y sigue {1:N0} bytes más: el más corto puede estar cortado.' -f $longer, $extra) }
                else { $facts += ('El de {0} tiene {1:N0} bytes más.' -f $longer, $extra) }
            }
            return $facts
        }
        finally { $streamB.Dispose() }
    }
    finally { $streamA.Dispose() }
}

function Compare-ArchiveContent {
    # Compara dos ZIP o TAR.GZ por lo que tienen adentro.
    param([string]$PathA, [string]$PathB, [string]$KindA, [string]$KindB)
    $result = [PSCustomObject]@{ Problem = ''; Same = $false; Summary = ''; Commits = ''; Blocks = @() }
    $label = 'A'
    try {
        $a = Read-ArchiveContent -Path $PathA -Kind $KindA
        $label = 'B'
        $b = Read-ArchiveContent -Path $PathB -Kind $KindB
    }
    catch {
        $reason = if ($_.Exception.InnerException) { $_.Exception.InnerException.Message } else { $_.Exception.Message }
        $result.Problem = "El de $label no se puede abrir entero, puede estar dañado: $reason"
        return $result
    }
    if ($a.Commit -and $b.Commit) {
        if ($a.Commit -ceq $b.Commit) { $result.Commits = "Los dos salieron del mismo commit ($(Get-ShortHash $a.Commit))." }
        else { $result.Commits = "Salieron de commits distintos: A $(Get-ShortHash $a.Commit), B $(Get-ShortHash $b.Commit). El tag se movió." }
    }

    # La carpeta que envuelve todo lleva la versión o el commit: se ignora si cambia.
    $rootA = Get-ArchiveRoot $a
    $rootB = Get-ArchiveRoot $b
    if ($rootA -ceq $rootB -or -not $rootA -or -not $rootB) { $rootA = ''; $rootB = '' }
    $namesB = New-Object 'System.Collections.Generic.Dictionary[string,string]' ([StringComparer]::Ordinal)
    foreach ($name in $b.Entries.Keys) { $namesB[$name.Substring($rootB.Length)] = $name }

    $changed = @()
    $onlyA = @()
    $seen = New-Object 'System.Collections.Generic.HashSet[string]' ([StringComparer]::Ordinal)
    foreach ($full in $a.Entries.Keys) {
        $name = $full.Substring($rootA.Length)
        if (-not $namesB.ContainsKey($name)) { $onlyA += $name; continue }
        [void]$seen.Add($name)
        $entryA = $a.Entries[$full]
        $entryB = $b.Entries[$namesB[$name]]
        if ($entryA.Hash -cne $entryB.Hash) { $changed += [PSCustomObject]@{ Name = $name; FullA = $full; FullB = $namesB[$name]; A = $entryA; B = $entryB } }
    }
    $onlyB = @($namesB.Keys | Where-Object { -not $seen.Contains($_) })

    if ($changed.Count -eq 0 -and $onlyA.Count -eq 0 -and $onlyB.Count -eq 0) {
        $result.Same = $true
        $result.Summary = "Adentro tiene los mismos $($a.Entries.Count) archivos, con el mismo contenido: cambió solo el empaquetado."
        return $result
    }
    $result.Summary = "Adentro: cambiados $($changed.Count), solo en A $($onlyA.Count), solo en B $($onlyB.Count), iguales $($seen.Count - $changed.Count)."
    $max = 200
    if ($changed.Count -gt 0) {
        $lines = @($changed | Sort-Object Name | Select-Object -First $max | ForEach-Object { '{0}   A: {1}, {2}   B: {3}, {4}' -f $_.Name, (Format-Size $_.A.Size), (Get-ShortHash $_.A.Hash), (Format-Size $_.B.Size), (Get-ShortHash $_.B.Hash) })
        if ($changed.Count -gt $max) { $lines += "... y $($changed.Count - $max) más" }
        $result.Blocks += New-DetailBlock "Archivos cambiados adentro ($($changed.Count))" $lines
    }
    foreach ($side in @(@('A', $onlyA), @('B', $onlyB))) {
        $names = @($side[1] | Sort-Object)
        if ($names.Count -eq 0) { continue }
        $lines = @($names | Select-Object -First $max)
        if ($names.Count -gt $max) { $lines += "... y $($names.Count - $max) más" }
        $result.Blocks += New-DetailBlock "Adentro, solo en $($side[0]) ($($names.Count))" $lines
    }

    # Línea por línea para los archivos de texto más chicos.
    $small = @($changed | Where-Object { $_.A.Size -le 1MB -and $_.B.Size -le 1MB -and -not $_.A.Hash.StartsWith('enlace') -and -not $_.B.Hash.StartsWith('enlace') } | Sort-Object Name | Select-Object -First 10)
    if ($small.Count -gt 0) {
        $bytesA = (Read-ArchiveContent -Path $PathA -Kind $KindA -Capture @($small | ForEach-Object { $_.FullA })).Captured
        $bytesB = (Read-ArchiveContent -Path $PathB -Kind $KindB -Capture @($small | ForEach-Object { $_.FullB })).Captured
        foreach ($item in $small) {
            if (-not $bytesA.ContainsKey($item.FullA) -or -not $bytesB.ContainsKey($item.FullB)) { continue }
            $textA = ConvertTo-Text $bytesA[$item.FullA]
            $textB = ConvertTo-Text $bytesB[$item.FullB]
            if ($null -eq $textA -or $null -eq $textB) { continue }
            $result.Blocks += New-DetailBlock "Cambios en $($item.Name)" (Get-TextDiff -TextA $textA -TextB $textB -MaxLines 80) 'diff'
        }
    }
    return $result
}

# -----------------------------------------------------------------------------
# Clasificación
# -----------------------------------------------------------------------------
$script:Categories = @(
    [PSCustomObject]@{ Id = 'RELEASE'; Title = 'Archivos de releases'; Hint = 'Son los archivos publicados por el autor. Su hash no debería cambiar nunca: cualquier diferencia acá hay que revisarla.' }
    [PSCustomObject]@{ Id = 'SOURCE'; Title = 'Código fuente (ZIP y TAR.GZ)'; Hint = 'Los genera la plataforma en cada descarga, así que el hash puede cambiar sin que cambie el código. Se compara lo que tienen adentro.' }
    [PSCustomObject]@{ Id = 'GIT'; Title = 'Historial Git (bundle y mirror)'; Hint = 'Git puede empaquetar distinto el mismo historial. Se comparan ramas, tags y commits, y las versiones anteriores que conservó cada backup.' }
    [PSCustomObject]@{ Id = 'RELEASE_INFO'; Title = 'Datos de los releases'; Hint = 'Título, notas, fechas y lista de archivos que informa la plataforma. El contador de descargas se ignora.' }
    [PSCustomObject]@{ Id = 'OTHER'; Title = 'Otros archivos'; Hint = 'Todo lo que no es parte de un release ni del historial Git.' }
    [PSCustomObject]@{ Id = 'RECORD'; Title = 'Registros de cada backup'; Hint = 'Logs, informes, manifiestos, notas y restos de ejecuciones cortadas. Cada backup escribe los suyos, así que cambian siempre y no cuentan como diferencia.' }
)

function New-Row {
    param([string]$Status, $A, $B, [string]$Explanation = '', [string]$File = '', [string]$Category = 'OTHER')
    $name = if ($File) { $File } elseif ($A) { $A.Relative } else { $B.Relative }
    return [PSCustomObject]@{
        Status      = $Status
        Category    = $Category
        File        = $name
        A           = $A
        B           = $B
        Key         = $(if ($A) { $A.Key } elseif ($B) { $B.Key } else { $name.Replace('\', '/') })
        Explanation = $Explanation
        Alert       = $false
        Blocks      = @()
    }
}

function Test-UnderKey([string]$Key, [string]$Folder) {
    if (-not $Folder) { return $true }
    return $Key.StartsWith($Folder + '/', [StringComparison]::OrdinalIgnoreCase)
}

function Get-ComparisonRows {
    param([Parameter(Mandatory=$true)]$ContentA, [Parameter(Mandatory=$true)]$ContentB)
    $rows = New-Object System.Collections.Generic.List[object]

    # Primero por ruta exacta; lo que sobra, sin distinguir mayúsculas (Windows no las distingue).
    $looseB = New-Object 'System.Collections.Generic.Dictionary[string,object]' ([StringComparer]::OrdinalIgnoreCase)
    $usedB = New-Object 'System.Collections.Generic.HashSet[string]' ([StringComparer]::Ordinal)
    foreach ($key in $ContentB.Files.Keys) {
        if (-not $ContentA.Files.ContainsKey($key) -and -not $looseB.ContainsKey($key)) { $looseB[$key] = $ContentB.Files[$key] }
    }
    $pairs = New-Object System.Collections.Generic.List[object]
    foreach ($key in $ContentA.Files.Keys) {
        $other = $null
        if ($ContentB.Files.ContainsKey($key)) { $other = $ContentB.Files[$key] }
        elseif ($looseB.ContainsKey($key)) { $other = $looseB[$key]; [void]$looseB.Remove($key) }
        if ($other) { [void]$usedB.Add($other.Key) }
        $pairs.Add([PSCustomObject]@{ A = $ContentA.Files[$key]; B = $other })
    }
    foreach ($key in $ContentB.Files.Keys) {
        if (-not $usedB.Contains($key)) { $pairs.Add([PSCustomObject]@{ A = $null; B = $ContentB.Files[$key] }) }
    }

    foreach ($pair in $pairs) {
        $a = $pair.A
        $b = $pair.B
        $problems = @()
        if ($a -and $a.Problem) { $problems += "A: $($a.Problem)" }
        if ($b -and $b.Problem) { $problems += "B: $($b.Problem)" }
        # Si la otra carpeta no se pudo listar, no se sabe si el archivo falta.
        if ($a -and -not $b) { foreach ($hole in $ContentB.Unreadable) { if (Test-UnderKey $a.Key $hole.Key) { $problems += 'B: no se pudo leer la carpeta'; break } } }
        if ($b -and -not $a) { foreach ($hole in $ContentA.Unreadable) { if (Test-UnderKey $b.Key $hole.Key) { $problems += 'A: no se pudo leer la carpeta'; break } } }

        if ($problems.Count -gt 0) { $rows.Add((New-Row -Status 'UNREADABLE' -A $a -B $b -Explanation ($problems -join ' | '))) }
        elseif (-not $b) { $rows.Add((New-Row -Status 'ONLY_IN_A' -A $a -B $null)) }
        elseif (-not $a) { $rows.Add((New-Row -Status 'ONLY_IN_B' -A $null -B $b)) }
        elseif ($a.Length -eq $b.Length -and $a.Hash -ceq $b.Hash) { $rows.Add((New-Row -Status 'IDENTICAL' -A $a -B $b)) }
        else { $rows.Add((New-Row -Status 'DIFFERENT' -A $a -B $b)) }
    }
    foreach ($content in @($ContentA, $ContentB)) {
        foreach ($hole in $content.Unreadable) {
            $name = if ($hole.Relative) { $hole.Relative } else { '.' }
            $rows.Add((New-Row -Status 'UNREADABLE' -A $null -B $null -File $name -Explanation ('{0}: {1}' -f $content.Label, $hole.Message)))
        }
    }
    # Sin coma: el llamador envuelve con @().
    return $rows.ToArray()
}

function Set-RowCategory {
    # Separa releases, código fuente, Git, datos y registros según la estructura que
    # crea Backup-GitHub.ps1. Una carpeta cualquiera queda toda en "Otros archivos".
    param([Parameter(Mandatory=$true)][AllowEmptyCollection()][object[]]$Rows, [Parameter(Mandatory=$true)][string[]]$Roots)

    $ignoreCase = [StringComparer]::OrdinalIgnoreCase
    $releases = New-Object 'System.Collections.Generic.HashSet[string]' ($ignoreCase)
    $backups = New-Object 'System.Collections.Generic.HashSet[string]' ($ignoreCase)
    foreach ($row in $Rows) {
        if ($row.Key -match '^(?:(.+)/)?release-info\.json$') { [void]$releases.Add([string]$Matches[1]) }
        elseif ($row.Key -match '^(?:(.+)/)?metadata/(?:backup-report|run-state)\.json$') { [void]$backups.Add([string]$Matches[1]) }
    }
    # También si se eligió directamente la carpeta "assets" de un release, o un mirror.
    $rootIsAssets = @($Roots | Where-Object { (Split-Path -Leaf $_) -eq 'assets' -and (Test-Path -LiteralPath (Join-Path (Split-Path -Parent $_) 'release-info.json') -PathType Leaf) }).Count -gt 0
    $rootIsMirror = @($Roots | Where-Object { $_ -match '-git-mirror\.git$' }).Count -gt 0

    foreach ($row in $Rows) {
        $key = $row.Key
        $slash = $key.LastIndexOf('/')
        $folder = if ($slash -ge 0) { $key.Substring(0, $slash) } else { '' }
        $leaf = $key.Substring($slash + 1)

        # Lo que dejó una ejecución cortada: descargas a medias y mirrors sin terminar.
        if ($key -match '-git-mirror\.git\.(clonando|partial|incompleto_[^/]+)(/|$)') { $row.Category = 'RECORD'; $row.Explanation = 'Mirror que quedó a medias en una ejecución cortada.'; continue }
        if ($leaf -match '\.partial(\.lock)?$' -and @($backups | Where-Object { Test-UnderKey $key $_ }).Count -gt 0) { $row.Category = 'RECORD'; $row.Explanation = 'Descarga a medias de una ejecución cortada.'; continue }
        if ($rootIsMirror -or $key -match '-git-mirror\.git(/|$)' -or $leaf -match '\.bundle$') { $row.Category = 'GIT'; continue }
        if ($rootIsAssets -and -not $folder) { $row.Category = 'RELEASE'; continue }
        if ($key -match '(^|/)releases/[^/]+/assets/[^/]+$') { $row.Category = 'RELEASE'; continue }
        if ($folder -eq 'assets' -and $releases.Contains('')) { $row.Category = 'RELEASE'; continue }
        if ($folder -match '^(.+)/assets$' -and $releases.Contains($Matches[1])) { $row.Category = 'RELEASE'; continue }
        if ($leaf -match '^source-code\.' -and ($releases.Contains($folder) -or $folder -match '(^|/)releases/[^/]+$')) { $row.Category = 'SOURCE'; continue }
        if ($leaf -eq 'release-info.json' -or ($leaf -eq 'releases-index.json' -and $backups.Contains($folder))) { $row.Category = 'RELEASE_INFO'; continue }
        if ($key -match '(^|/)list-reports/list_[^/]+\.(json|log)$') { $row.Category = 'RECORD'; continue }
        foreach ($backup in $backups) {
            if (-not (Test-UnderKey $key $backup)) { continue }
            $inside = if ($backup) { $key.Substring($backup.Length + 1) } else { $key }
            if ($inside -match '^(logs/[^/]+\.log|metadata/((backup-report|git-bundle-report|run-state)\.json|checkpoint\.jsonl|\.backup\.lock)|SHA256-MANIFEST\.csv|HISTORIA-REESCRITA\.txt)$') { $row.Category = 'RECORD'; break }
        }
    }
    foreach ($row in $Rows) {
        if ($row.Category -eq 'RECORD' -and $row.Status -in @('DIFFERENT', 'ONLY_IN_A', 'ONLY_IN_B')) { $row.Status = 'BACKUP_RECORD' }
    }
}

function Add-ManifestInfo {
    # Cada backup anota en SHA256-MANIFEST.csv el hash de lo que descargó y el que
    # publicó la plataforma: sirve para saber cuál de las dos copias cambió.
    param([Parameter(Mandatory=$true)]$Content)
    foreach ($file in $Content.Files.Values) {
        $file | Add-Member -NotePropertyName Recorded -NotePropertyValue ''
        $file | Add-Member -NotePropertyName Published -NotePropertyValue ''
    }
    foreach ($manifest in @($Content.Files.Values | Where-Object { $_.Key -match '(^|/)SHA256-MANIFEST\.csv$' -and -not $_.Problem })) {
        $folder = $manifest.Key.Substring(0, $manifest.Key.Length - 'SHA256-MANIFEST.csv'.Length)
        try { $entries = @(Import-Csv -LiteralPath $manifest.FullName -Encoding UTF8) }
        catch { Write-Log -Level WARN -Message "No se pudo leer el manifiesto de $($Content.Label): $($manifest.Relative)"; continue }
        foreach ($entry in $entries) {
            if (-not $entry.File) { continue }
            $key = $folder + $entry.File.Replace('\', '/')
            if (-not $Content.Files.ContainsKey($key)) { continue }
            if ($entry.SHA256 -match '^[0-9a-fA-F]{64}$') { $Content.Files[$key].Recorded = $entry.SHA256.ToLowerInvariant() }
            if ($entry.RemoteSHA256 -match '^[0-9a-fA-F]{64}$') { $Content.Files[$key].Published = $entry.RemoteSHA256.ToLowerInvariant() }
        }
    }
}

function Get-BackupStateNote {
    # Cada backup anota en metadata/run-state.json cómo terminó su última ejecución.
    param([Parameter(Mandatory=$true)]$Content)
    foreach ($file in @($Content.Files.Values | Where-Object { $_.Key -match '(^|/)metadata/run-state\.json$' -and -not $_.Problem })) {
        try { $state = [IO.File]::ReadAllText($file.FullName) | ConvertFrom-Json } catch { continue }
        if (-not $state -or $state.Status -eq 'COMPLETED') { continue }
        $folder = $file.Key.Substring(0, $file.Key.Length - 'metadata/run-state.json'.Length).TrimEnd('/')
        $name = if ($folder) { "$($Content.Label) ($folder)" } else { $Content.Label }
        $when = try { ([datetime]$state.UpdatedAt).ToString('yyyy-MM-dd HH:mm') } catch { 'fecha desconocida' }
        $lock = $(if ($folder) { "$folder/" } else { '' }) + 'metadata/.backup.lock'
        # El archivo de bloqueo existe solo mientras el backup trabaja, y nadie más lo puede abrir.
        if ($state.Status -eq 'RUNNING' -and $Content.Files.ContainsKey($lock) -and $Content.Files[$lock].Problem) { "Hay un backup en curso en ${name}: repetí la comparación cuando termine." }
        elseif ($state.Status -eq 'FAILED') { "El último backup de $name terminó con errores ($when): $($state.Reason). Puede faltar algo." }
        else { "El último backup de $name quedó cortado ($when), en: $($state.LastItem). Puede faltar lo que no llegó a bajar." }
    }
}

function Get-FileCheck($File) {
    # Control de una copia contra su propio manifiesto y el hash publicado.
    if (-not $File -or -not $File.Hash) { return '' }
    $checks = @()
    if ($File.Published) { $checks += $(if ($File.Published -ceq $File.Hash) { 'coincide con el hash publicado' } else { 'NO coincide con el hash publicado' }) }
    if ($File.Recorded) { $checks += $(if ($File.Recorded -ceq $File.Hash) { 'igual que al hacer el backup' } else { 'CAMBIÓ después del backup' }) }
    return ($checks -join '; ')
}

function Test-FileAltered($File) {
    return ($File -and (($File.Recorded -and $File.Recorded -cne $File.Hash) -or ($File.Published -and $File.Published -cne $File.Hash)))
}

function Get-OriginExplanation($Row) {
    # Cuál de las dos copias cambió, según lo que anotó cada backup.
    $a = $Row.A
    $b = $Row.B
    $alteredA = Test-FileAltered $a
    $alteredB = Test-FileAltered $b
    $knownA = [bool]($a.Recorded -or $a.Published)
    $knownB = [bool]($b.Recorded -or $b.Published)
    if ($alteredA -and $alteredB) { return 'Las dos copias cambiaron después de hacer su backup.' }
    if ($alteredA) { return 'Cambió la copia de A: ya no coincide con lo que guardó su backup.' + $(if ($knownB) { ' La de B está intacta.' } else { '' }) }
    if ($alteredB) { return 'Cambió la copia de B: ya no coincide con lo que guardó su backup.' + $(if ($knownA) { ' La de A está intacta.' } else { '' }) }
    if ($knownA -and $knownB) {
        if ($Row.Category -eq 'RELEASE') { return 'Las dos copias están como se descargaron: el archivo publicado fue reemplazado en el sitio entre un backup y el otro.' }
        return 'Las dos copias están como se guardaron en su backup.'
    }
    if ($Row.Category -in @('RELEASE', 'SOURCE')) { return 'No hay manifiesto en las dos carpetas, así que no se puede saber cuál cambió.' }
    return ''
}

function Get-KeptCommit($Refs) {
    # Commits que esa copia conserva de ramas y tags reescritos, con sus referencias.
    $kept = @{}
    foreach ($name in $Refs.Keys) { if ($name.StartsWith($script:KeptPrefix)) { $kept[$Refs[$name]] = @($kept[$Refs[$name]] | Where-Object { $_ }) + $name } }
    return $kept
}

function Find-KeptRef([hashtable]$Kept, [string]$Name, [string]$Commit) {
    # Un mismo commit puede estar guardado por una rama y por un tag: primero, la de ese nombre.
    if (-not $Kept.ContainsKey($Commit)) { return $null }
    $own = $script:KeptPrefix + ($Name -creplace '^refs/', '') + '/'
    return @(@($Kept[$Commit] | Where-Object { $_.StartsWith($own) }) + @($Kept[$Commit]))[0]
}

function Set-HistoryDetail {
    # Explica las diferencias entre dos historiales Git y separa las versiones
    # anteriores que conservó cada backup de las ramas y tags que realmente cambian.
    param([Parameter(Mandatory=$true)]$Row, [Parameter(Mandatory=$true)]$RefsA, [Parameter(Mandatory=$true)]$RefsB, [Parameter(Mandatory=$true)][object[]]$Changes, [string]$PathA = '', [string]$PathB = '')
    $normal = @($Changes | Where-Object { -not $_.Name.StartsWith($script:KeptPrefix) })
    # En un bundle, HEAD repite el commit de la rama principal: no es otro cambio.
    if ($normal.Count -gt 1) { $normal = @($normal | Where-Object { $_.Name -cne 'HEAD' -or "$($_.A)$($_.B)" -like 'ref:*' }) }
    $keptA = Get-KeptCommit $RefsA
    $keptB = Get-KeptCommit $RefsB

    $text = if ($normal.Count -gt 0) { "Distinto historial Git: $(if ($normal.Count -eq 1) { 'cambia' } else { 'cambian' }) $(Format-Count $normal.Count 'rama, tag o referencia' 'ramas, tags o referencias')." } else { 'Las ramas y los tags son los mismos.' }
    $blocks = @()
    if ($normal.Count -gt 0) { $blocks += Get-RefBlock -Changes $normal -PathA $PathA -PathB $PathB -KeptA $keptA -KeptB $keptB }
    foreach ($side in @(@('A', 'B', $RefsB), @('B', 'A', $RefsA))) {
        $own = @($Changes | Where-Object { $_.Name.StartsWith($script:KeptPrefix) -and $_.($side[0]) -and -not $_.($side[1]) })
        if ($own.Count -eq 0) { continue }
        $text += " $($side[0]) conserva $(Format-Count $own.Count 'versión anterior de una rama o tag' 'versiones anteriores de ramas o tags') que el servidor reescribió o borró."
        $others = @($side[2].Values)
        $unique = @($own | Where-Object { $others -cnotcontains $_.($side[0]) })
        if ($unique.Count -gt $script:OnlyKeptIn[$side[0]]) { $script:OnlyKeptIn[$side[0]] = $unique.Count }
        $lines = @($own | Sort-Object Name | Select-Object -First 40 | ForEach-Object { "$($_.Name)   ($(Get-ShortHash $_.($side[0])))" })
        if ($own.Count -gt 40) { $lines += "... y $($own.Count - 40) más" }
        $blocks += New-DetailBlock "Versiones anteriores que conserva $($side[0]) ($($own.Count))" $lines
    }
    $Row.Explanation = ("$text " + $Row.Explanation).Trim()
    $Row.Blocks = $blocks
}

function Get-RefChange {
    # Explica cómo cambió una rama o tag entre las dos copias.
    param($Change, [string]$PathA, [string]$PathB, [hashtable]$KeptA = @{}, [hashtable]$KeptB = @{})
    $name = $Change.Name
    foreach ($side in @(@('A', 'B', $Change.A, $Change.B, $KeptB), @('B', 'A', $Change.B, $Change.A, $KeptA))) {
        if ($side[3]) { continue }
        $line = "$name   solo en $($side[0]) ($(Get-ShortHash $side[2]))"
        $keptRef = Find-KeptRef -Kept $side[4] -Name $name -Commit $side[2]
        if ($keptRef) { $line += ": se borró en el servidor, y $($side[1]) conserva esa versión en $keptRef" }
        return @($line)
    }
    $lines = @("$name   A: $(Get-ShortHash $Change.A)   B: $(Get-ShortHash $Change.B)")
    # Si una copia pasó por el cambio, guardó la versión que todavía tiene la otra.
    foreach ($side in @(@('A', 'B', $Change.A, $KeptB), @('B', 'A', $Change.B, $KeptA))) {
        $keptRef = if ($name -ne 'HEAD') { Find-KeptRef -Kept $side[3] -Name $name -Commit $side[2] }
        if ($keptRef) { return $lines + "    Se reescribió en el servidor. $($side[1]) conserva la versión de $($side[0]) en $keptRef" }
    }
    if (-not $PathA -or $name -eq 'HEAD') { return $lines }
    foreach ($try in @(@('B', $PathB, $Change.A, $Change.B), @('A', $PathA, $Change.B, $Change.A))) {
        $older = $try[2] + '^{commit}'
        $newer = $try[3] + '^{commit}'
        $ancestor = Invoke-GitRead -Arguments @('--git-dir', $try[1], 'merge-base', '--is-ancestor', $older, $newer)
        if ($ancestor.ExitCode -ne 0) { continue }
        $log = Invoke-GitRead -Arguments @('--git-dir', $try[1], 'log', '--date=short', '--format=%h %ad %an: %s', "$older..$newer")
        if ($name -like 'refs/tags/*') { $lines += "    OJO: el tag se movió a otro commit; el de $($try[0]) es el más nuevo (commits de diferencia: $($log.Output.Count))" }
        else { $lines += "    $($try[0]) tiene commits nuevos ($($log.Output.Count)), sin reescribir lo anterior" }
        $lines += @($log.Output | Select-Object -First 10 | ForEach-Object { "      $_" })
        if ($log.Output.Count -gt 10) { $lines += "      ... y $($log.Output.Count - 10) más" }
        return $lines
    }
    if ($name -like 'refs/tags/*') { $lines += '    OJO: el tag apunta a otro commit que no sigue al anterior' }
    else { $lines += '    OJO: el historial se reescribió (force push): ninguna copia contiene a la otra' }
    return $lines
}

function Get-RefBlock {
    param([object[]]$Changes, [string]$PathA = '', [string]$PathB = '', [hashtable]$KeptA = @{}, [hashtable]$KeptB = @{})
    # Primero ramas y tags; los pull requests al final.
    $ordered = @($Changes | Sort-Object @{ Expression = { $_.Name -match '^refs/(pull|merge-requests)/' } }, Name)
    $lines = @()
    foreach ($change in ($ordered | Select-Object -First 40)) { $lines += @(Get-RefChange -Change $change -PathA $PathA -PathB $PathB -KeptA $KeptA -KeptB $KeptB) }
    if ($ordered.Count -gt 40) { $lines += "... y $($ordered.Count - 40) más" }
    return New-DetailBlock "Ramas, tags y referencias que cambian ($($ordered.Count))" $lines
}

function Resolve-GitMirrorRow {
    # Un mirror con otros bytes se compara por historial y se informa como un solo
    # elemento, no como cientos de archivos internos de Git.
    param([Parameter(Mandatory=$true)][AllowEmptyCollection()][object[]]$Rows, [Parameter(Mandatory=$true)][string]$RootA, [Parameter(Mandatory=$true)][string]$RootB)

    $mirrors = New-Object 'System.Collections.Generic.HashSet[string]' ([StringComparer]::OrdinalIgnoreCase)
    $rootIsMirror = ($RootA -match '-git-mirror\.git$') -or ($RootB -match '-git-mirror\.git$')
    foreach ($row in $Rows) {
        if ($row.Key -match '^(.*-git-mirror\.git)/HEAD$') { [void]$mirrors.Add($Matches[1]) }
        elseif ($rootIsMirror -and $row.Key -eq 'HEAD') { [void]$mirrors.Add('') }
    }
    $added = @()
    foreach ($mirror in $mirrors) {
        $inside = @($Rows | Where-Object { Test-UnderKey $_.Key $mirror })
        $changed = @($inside | Where-Object { $_.Status -ne 'IDENTICAL' })
        if (@($changed | Where-Object { $_.Status -eq 'UNREADABLE' }).Count -gt 0) { continue }

        $native = $mirror.Replace('/', [string][IO.Path]::DirectorySeparatorChar)
        $unit = New-Row -Status 'DIFFERENT' -A $null -B $null -File $(if ($native) { $native } else { '.' }) -Category 'GIT'
        $countA = @($inside | Where-Object { $_.A }).Count
        $countB = @($inside | Where-Object { $_.B }).Count
        if ($changed.Count -eq 0) { $unit.Status = 'IDENTICAL'; $unit.Explanation = "Mirror de Git: sus $countA archivos internos son iguales." }
        elseif ($countB -eq 0) { $unit.Status = 'ONLY_IN_A'; $unit.Explanation = "Mirror de Git, $countA archivos internos." }
        elseif ($countA -eq 0) { $unit.Status = 'ONLY_IN_B'; $unit.Explanation = "Mirror de Git, $countB archivos internos." }
        else {
            $pathA = if ($native) { Join-Path $RootA $native } else { $RootA }
            $pathB = if ($native) { Join-Path $RootB $native } else { $RootB }
            Write-Log -Message "Comparando el historial Git de $($unit.File) (en repositorios grandes puede tardar)..."
            $label = 'A'
            try {
                $gitA = Read-GitMirror -Path $pathA
                $label = 'B'
                $gitB = Read-GitMirror -Path $pathB
                $changes = @(Compare-RefMap -RefsA $gitA.Refs -RefsB $gitB.Refs)
                $damage = @()
                foreach ($side in @(@('A', $pathA), @('B', $pathB))) {
                    $found = Get-GitMirrorDamage -Path $side[1]
                    if ($found) { $damage += "El de $($side[0]) está dañado: $found." }
                }
                if ($damage.Count -gt 0) { $unit.Explanation = $damage -join ' ' }
                if ($changes.Count -gt 0) { Set-HistoryDetail -Row $unit -RefsA $gitA.Refs -RefsB $gitB.Refs -Changes $changes -PathA $pathA -PathB $pathB }
                elseif ($damage.Count -eq 0) { $unit.Status = 'SAME_CONTENT'; $unit.Explanation = "Mismo historial Git: las $($gitA.Refs.Count) ramas, tags y referencias apuntan a los mismos commits. Cambia solo el empaquetado." }
            }
            catch { $unit.Explanation = "Sus archivos cambian y no se pudo revisar el historial del de ${label}: $($_.Exception.Message)" }
        }
        foreach ($row in $inside) { $row.Status = 'GIT_INTERNAL'; $row.Explanation = "parte de $($unit.File)" }
        $added += $unit
    }
    return $added
}

function Resolve-BundleRow($Row) {
    $label = 'A'
    try {
        $bundleA = Read-GitBundle -Path $Row.A.FullName
        $label = 'B'
        $bundleB = Read-GitBundle -Path $Row.B.FullName
    }
    catch {
        $Row.Explanation = ("El de $label $($_.Exception.Message) " + (Get-OriginExplanation $Row)).Trim()
        $Row.Blocks = @(New-DetailBlock 'Dónde cambia' (Get-BinaryFact -PathA $Row.A.FullName -PathB $Row.B.FullName))
        return
    }
    $changes = @(Compare-RefMap -RefsA $bundleA.Refs -RefsB $bundleB.Refs)
    if ($changes.Count -eq 0) {
        $Row.Status = 'SAME_CONTENT'
        $Row.Explanation = "Mismo historial Git: las $($bundleA.Refs.Count) ramas, tags y referencias apuntan a los mismos commits. Cambia solo el empaquetado."
        return
    }
    Set-HistoryDetail -Row $Row -RefsA $bundleA.Refs -RefsB $bundleB.Refs -Changes $changes
}

function Resolve-DifferentRow($Row) {
    # Averigua qué cambió en un archivo que está en las dos carpetas.
    if ($Row.Key -match '\.bundle$') { Resolve-BundleRow $Row; return }
    $pathA = $Row.A.FullName
    $pathB = $Row.B.FullName

    if ($Row.Category -eq 'RELEASE_INFO') {
        $counter = '[ \t]*"download_count":\s*\d+,?\r?\n?'
        $textA = [IO.File]::ReadAllText($pathA) -replace $counter, ''
        $textB = [IO.File]::ReadAllText($pathB) -replace $counter, ''
        if ($textA -ceq $textB) { $Row.Status = 'SAME_CONTENT'; $Row.Explanation = 'Solo cambió el contador de descargas.'; return }
        $Row.Explanation = 'Cambiaron los datos del release en la plataforma.'
        $Row.Blocks = @(New-DetailBlock 'Cambios' (Get-TextDiff -TextA $textA -TextB $textB) 'diff')
        return
    }

    $explanation = @()
    $origin = Get-OriginExplanation $Row
    if ($origin) { $explanation += $origin }

    $kindA = Get-ArchiveKind $pathA
    $kindB = Get-ArchiveKind $pathB
    if ($kindA -or $kindB) {
        # Si uno no se reconoce, se intenta abrir igual para decir cuál está dañado.
        $archive = Compare-ArchiveContent -PathA $pathA -PathB $pathB -KindA $(if ($kindA) { $kindA } else { $kindB }) -KindB $(if ($kindB) { $kindB } else { $kindA })
        foreach ($text in $archive.Problem, $archive.Commits, $archive.Summary) { if ($text) { $explanation += $text } }
        $Row.Blocks = @($archive.Blocks)
        if ($archive.Same -and $Row.Category -eq 'SOURCE') {
            $Row.Status = 'SAME_CONTENT'
            $Row.Explanation = (@($archive.Commits, $archive.Summary) | Where-Object { $_ }) -join ' '
            return
        }
        if ($archive.Problem -or $archive.Same) { $Row.Blocks += New-DetailBlock 'Dónde cambia' (Get-BinaryFact -PathA $pathA -PathB $pathB) }
        $Row.Explanation = $explanation -join ' '
        return
    }

    if ($Row.Category -eq 'SOURCE') { $explanation += 'Este formato no se puede abrir, así que no se sabe si cambió el código o solo el empaquetado.' }

    if ($Row.A.Length -le 5MB -and $Row.B.Length -le 5MB) {
        $textA = ConvertTo-Text ([IO.File]::ReadAllBytes($pathA))
        $textB = ConvertTo-Text ([IO.File]::ReadAllBytes($pathB))
        if ($null -ne $textA -and $null -ne $textB) {
            $Row.Explanation = $explanation -join ' '
            $Row.Blocks = @(New-DetailBlock 'Cambios línea por línea' (Get-TextDiff -TextA $textA -TextB $textB) 'diff')
            return
        }
    }
    $Row.Explanation = $explanation -join ' '
    $Row.Blocks = @(New-DetailBlock 'Dónde cambia' (Get-BinaryFact -PathA $pathA -PathB $pathB))
}

function Join-MovedRow {
    # Mismo contenido con otro nombre o en otra carpeta: une "solo en A" con "solo en B".
    param([Parameter(Mandatory=$true)][AllowEmptyCollection()][object[]]$Rows)
    $byHash = @{}
    foreach ($row in $Rows) {
        # Los archivos vacíos son todos iguales entre sí: no dicen nada.
        if ($row.Status -ne 'ONLY_IN_B' -or -not $row.B -or $row.B.Length -eq 0) { continue }
        if (-not $byHash.ContainsKey($row.B.Hash)) { $byHash[$row.B.Hash] = New-Object System.Collections.Generic.List[object] }
        $byHash[$row.B.Hash].Add($row)
    }
    foreach ($row in $Rows) {
        if ($row.Status -ne 'ONLY_IN_A' -or -not $row.A -or -not $byHash.ContainsKey($row.A.Hash)) { continue }
        $candidates = $byHash[$row.A.Hash]
        if ($candidates.Count -eq 0) { continue }
        $leaf = ($row.Key -split '/')[-1]
        $position = 0
        for ($i = 0; $i -lt $candidates.Count; $i++) { if ((($candidates[$i].Key -split '/')[-1]) -eq $leaf) { $position = $i; break } }
        $match = $candidates[$position]
        $candidates.RemoveAt($position)
        $row.Status = 'MOVED'
        $row.B = $match.B
        $row.Explanation = "Mismo hash, con otro nombre o en otra carpeta. En B está en: $($match.B.Relative)"
        $match.Status = 'MERGED'
    }
}

# -----------------------------------------------------------------------------
# Informe
# -----------------------------------------------------------------------------
$script:StatusOrder = @('UNREADABLE', 'DIFFERENT', 'ONLY_IN_A', 'ONLY_IN_B', 'MOVED', 'SAME_CONTENT', 'IDENTICAL', 'BACKUP_RECORD')
$script:StatusText = @{
    UNREADABLE = 'No se pudo leer'; DIFFERENT = 'Distinto'; ONLY_IN_A = 'Solo en A'; ONLY_IN_B = 'Solo en B'
    MOVED = 'Movido'; SAME_CONTENT = 'Mismo contenido'; IDENTICAL = 'Igual'; BACKUP_RECORD = 'Registro'
}

function Get-StatusText($Row) {
    if ($Row.Category -eq 'RELEASE' -and $Row.Status -eq 'DIFFERENT') { return 'Cambió el hash' }
    return $script:StatusText[$Row.Status]
}

function Get-ReportFolder {
    # El informe va junto a los scripts, nunca dentro de las carpetas comparadas.
    param([Parameter(Mandatory=$true)][string[]]$Folders)
    $candidates = @(Join-Path $PSScriptRoot 'logs')
    if ($env:LOCALAPPDATA) { $candidates += Join-Path $env:LOCALAPPDATA 'GitHub-Release-Backup\logs' }
    $candidates += Join-Path ([IO.Path]::GetTempPath()) 'GitHub-Release-Backup'
    foreach ($candidate in $candidates) {
        $target = Get-FolderPrefix ([IO.Path]::GetFullPath($candidate))
        if (@($Folders | Where-Object { $target.StartsWith((Get-FolderPrefix $_), [StringComparison]::OrdinalIgnoreCase) }).Count -gt 0) { continue }
        try {
            New-Item -ItemType Directory -Force -Path $candidate | Out-Null
            $probe = Join-Path $candidate ('.prueba-' + [guid]::NewGuid().ToString('N'))
            [IO.File]::WriteAllText($probe, '')
            [IO.File]::Delete($probe)
            return $candidate
        }
        catch { }
    }
    return $null
}

function Save-CsvReport {
    param([Parameter(Mandatory=$true)][AllowEmptyCollection()][object[]]$Rows, [Parameter(Mandatory=$true)][string]$Path)
    $lines = @($Rows | ForEach-Object {
        $a = $_.A
        $b = $_.B
        [PSCustomObject]@{
            Category    = $_.Category
            Status      = $_.Status
            File        = $_.File
            FileInB     = $(if ($b) { $b.Relative } else { '' })
            SizeA       = $(if ($a) { $a.Length } else { '' })
            SizeB       = $(if ($b) { $b.Length } else { '' })
            ModifiedA   = $(if ($a) { $a.Modified.ToString('yyyy-MM-dd HH:mm:ss') } else { '' })
            ModifiedB   = $(if ($b) { $b.Modified.ToString('yyyy-MM-dd HH:mm:ss') } else { '' })
            SHA256A     = $(if ($a) { $a.Hash } else { '' })
            SHA256B     = $(if ($b) { $b.Hash } else { '' })
            PublishedSHA256A = $(if ($a) { $a.Published } else { '' })
            PublishedSHA256B = $(if ($b) { $b.Published } else { '' })
            CheckA      = Get-FileCheck $a
            CheckB      = Get-FileCheck $b
            Explanation = $_.Explanation
        }
    } | ConvertTo-Csv -NoTypeInformation -UseCulture)
    # Con BOM y el separador de Windows, para que Excel lo abra en columnas y con acentos.
    [IO.File]::WriteAllLines($Path, [string[]]$lines, (New-Object System.Text.UTF8Encoding($true)))
}

function ConvertTo-Html5([string]$Text) { return [Net.WebUtility]::HtmlEncode($Text) }

function Get-SideHtml($File, $Other, [bool]$Mark) {
    if (-not $File) { return '<td class="side none">no está</td>' }
    $html = New-Object Text.StringBuilder
    [void]$html.Append('<td class="side"><span class="meta">').Append((ConvertTo-Html5 ('{0:N0} bytes, {1:yyyy-MM-dd HH:mm}' -f $File.Length, $File.Modified))).Append('</span>')
    $class = if ($Mark -and $Other -and $File.Hash -cne $Other.Hash) { 'hash diff' } else { 'hash' }
    [void]$html.Append("<code class=""$class"">").Append((ConvertTo-Html5 $File.Hash)).Append('</code>')
    $check = Get-FileCheck $File
    if ($check) { [void]$html.Append($(if (Test-FileAltered $File) { '<span class="check bad">' } else { '<span class="check">' })).Append((ConvertTo-Html5 $check)).Append('</span>') }
    return $html.Append('</td>').ToString()
}

function Get-BlockHtml($Block) {
    $html = New-Object Text.StringBuilder
    [void]$html.Append('<details open><summary>').Append((ConvertTo-Html5 $Block.Title)).Append('</summary><pre>')
    foreach ($line in $Block.Lines) {
        $class = ''
        if ($Block.Kind -eq 'diff') {
            if ($line.StartsWith('+')) { $class = 'add' } elseif ($line.StartsWith('-')) { $class = 'del' } elseif ($line.StartsWith('@@')) { $class = 'at' }
        }
        elseif ($line -match '^\s+OJO: ') { $class = 'del' }
        if ($class) { [void]$html.Append("<span class=""$class"">").Append((ConvertTo-Html5 $line)).Append("</span>`n") }
        else { [void]$html.Append((ConvertTo-Html5 $line)).Append("`n") }
    }
    return $html.Append('</pre></details>').ToString()
}

function Save-HtmlReport {
    param(
        [Parameter(Mandatory=$true)][AllowEmptyCollection()][object[]]$Rows,
        [Parameter(Mandatory=$true)][string]$Path,
        [Parameter(Mandatory=$true)][string]$RootA,
        [Parameter(Mandatory=$true)][string]$RootB,
        [Parameter(Mandatory=$true)][string]$Verdict,
        [Parameter(Mandatory=$true)][string]$Tone,
        [string[]]$Notes = @(),
        [string]$CsvName = ''
    )
    $maxIdentical = 2000
    $maxOther = 3000
    $writer = New-Object IO.StreamWriter($Path, $false, (New-Object Text.UTF8Encoding($false)))
    try {
        $writer.Write(@'
<!DOCTYPE html>
<html lang="es"><head><meta charset="utf-8"><meta name="viewport" content="width=device-width, initial-scale=1">
<meta http-equiv="Content-Security-Policy" content="default-src 'none'; style-src 'unsafe-inline'; script-src 'unsafe-inline'">
<title>Comparación de carpetas</title>
<style>
:root{--bg:#f7f7f5;--card:#fff;--ink:#1d2126;--soft:#5d6570;--line:#dcdfe3;--ok:#1c7344;--okbg:#e6f3eb;--warn:#8f5200;--warnbg:#fdf0da;--bad:#b3261e;--badbg:#fbe6e4;--mono:Consolas,"Cascadia Mono",Menlo,monospace}
@media (prefers-color-scheme:dark){:root{--bg:#16191d;--card:#1e2227;--ink:#e6e8ea;--soft:#a0a8b2;--line:#343a42;--ok:#7fd1a0;--okbg:#1d3528;--warn:#f0bd6c;--warnbg:#3b2d14;--bad:#ff9d94;--badbg:#45211e}}
*{box-sizing:border-box}
body{margin:0;background:var(--bg);color:var(--ink);font:15px/1.5 "Segoe UI",system-ui,sans-serif}
main{max-width:1280px;margin:0 auto;padding:28px 24px 64px}
h1{font-size:24px;margin:0 0 12px}h2{font-size:18px;margin:36px 0 2px}
.hint{color:var(--soft);margin:0 0 10px;max-width:80ch}
dl{display:grid;grid-template-columns:auto 1fr;gap:2px 12px;margin:0 0 16px}dt{color:var(--soft)}dd{margin:0;overflow-wrap:anywhere}
.verdict{padding:14px 16px;border-radius:6px;font-weight:600;font-size:16px}
.verdict.ok{background:var(--okbg);color:var(--ok)}.verdict.warn{background:var(--warnbg);color:var(--warn)}.verdict.bad{background:var(--badbg);color:var(--bad)}
.note{color:var(--warn);margin:8px 0 0}
table{width:100%;border-collapse:collapse;background:var(--card);border:1px solid var(--line)}
th,td{text-align:left;vertical-align:top;padding:8px 10px;border-top:1px solid var(--line)}
thead th{font-weight:600;color:var(--soft);font-size:13px;border-top:0}
.sum td,.sum th{font-variant-numeric:tabular-nums}.sum td:not(:first-child),.sum thead th:not(:first-child){text-align:right}.sum .zero{color:var(--soft);opacity:.55}.sum .hot{color:var(--bad);font-weight:700}
.sum{margin-top:16px}.wrap{overflow-x:auto}
.tools{position:sticky;top:0;z-index:1;display:flex;gap:16px;align-items:center;flex-wrap:wrap;background:var(--bg);padding:12px 0;margin-top:20px;border-bottom:1px solid var(--line)}
input[type=search]{font:inherit;padding:7px 10px;border:1px solid var(--line);border-radius:5px;background:var(--card);color:var(--ink);width:min(380px,100%)}
.st{white-space:nowrap;width:1%}.tag{display:inline-block;font-size:13px;font-weight:600;padding:1px 8px;border-radius:4px;background:var(--okbg);color:var(--ok)}
.tag.DIFFERENT,.tag.UNREADABLE{background:var(--badbg);color:var(--bad)}.tag.ONLY_IN_A,.tag.ONLY_IN_B,.tag.MOVED{background:var(--warnbg);color:var(--warn)}.tag.BACKUP_RECORD{background:none;color:var(--soft);padding-left:0}
.file{overflow-wrap:anywhere;min-width:220px}.why{color:var(--soft);margin:4px 0 0}.why.alert{color:var(--bad)}
.side{width:32ch;min-width:calc(32ch + 20px);font-size:13px}.side.none{color:var(--soft)}.meta,.check{display:block;color:var(--soft)}.check.bad{color:var(--bad);font-weight:600}
.hash{display:block;font:12.5px/1.45 var(--mono);width:32ch;word-break:break-all}.hash.diff{color:var(--bad)}
.more td{border-top:0;padding-top:0}details{margin:0 0 8px}summary{cursor:pointer;color:var(--soft)}
pre{margin:6px 0 0;padding:10px 12px;border:1px solid var(--line);border-radius:5px;background:var(--bg);font:12.5px/1.5 var(--mono);white-space:pre-wrap;overflow-wrap:anywhere;max-height:420px;overflow-y:auto}
.add{color:var(--ok)}.del{color:var(--bad)}.at{color:var(--soft)}
.cut{color:var(--soft)}.empty{display:none;color:var(--soft)}
@media print{.tools{display:none}pre{max-height:none}}
</style></head><body><main>
<h1>Comparación de carpetas</h1>
'@)
        $writer.Write(('<dl><dt>Carpeta A</dt><dd>{0}</dd><dt>Carpeta B</dt><dd>{1}</dd><dt>Fecha</dt><dd>{2:yyyy-MM-dd HH:mm}</dd></dl>' -f (ConvertTo-Html5 $RootA), (ConvertTo-Html5 $RootB), (Get-Date)))
        $writer.Write(('<div class="verdict {0}">{1}</div>' -f $Tone, (ConvertTo-Html5 $Verdict)))
        foreach ($note in $Notes) { $writer.Write(('<p class="note">{0}</p>' -f (ConvertTo-Html5 $note))) }

        $columns = @('IDENTICAL', 'DIFFERENT', 'ONLY_IN_A', 'ONLY_IN_B', 'MOVED', 'SAME_CONTENT', 'UNREADABLE')
        $writer.Write('<div class="wrap"><table class="sum"><thead><tr><th>Tipo</th><th>Iguales</th><th>Distintos</th><th>Solo en A</th><th>Solo en B</th><th>Movidos</th><th>Mismo contenido, otros bytes</th><th>No se pudo leer</th></tr></thead><tbody>')
        foreach ($category in $script:Categories) {
            $own = @($Rows | Where-Object { $_.Category -eq $category.Id })
            if ($own.Count -eq 0) { continue }
            $writer.Write(('<tr><td>{0}</td>' -f (ConvertTo-Html5 $category.Title)))
            if ($category.Id -eq 'RECORD') { $writer.Write(('<td colspan="7" class="zero">{0} archivos, no se cuentan</td></tr>' -f $own.Count)); continue }
            foreach ($column in $columns) {
                $count = @($own | Where-Object { $_.Status -eq $column }).Count
                $class = if ($count -eq 0) { 'zero' } elseif ($column -in @('DIFFERENT', 'UNREADABLE')) { 'hot' } else { '' }
                $writer.Write(('<td class="{0}">{1:N0}</td>' -f $class, $count))
            }
            $writer.Write('</tr>')
        }
        $writer.Write('</tbody></table></div><div class="tools"><input type="search" id="q" placeholder="Buscar por archivo o hash" aria-label="Buscar por archivo o hash"><label><input type="checkbox" id="only"> Ver solo lo que cambió</label></div>')

        foreach ($category in $script:Categories) {
            $own = @($Rows | Where-Object { $_.Category -eq $category.Id } | Sort-Object @{ Expression = { if ($_.Alert) { -1 } else { [Array]::IndexOf($script:StatusOrder, $_.Status) } } }, File)
            if ($own.Count -eq 0) { continue }
            $writer.Write(('<section><h2>{0}</h2><p class="hint">{1}</p><div class="wrap"><table><thead><tr><th>Estado</th><th>Archivo</th><th>Carpeta A: tamaño, fecha y SHA256</th><th>Carpeta B: tamaño, fecha y SHA256</th></tr></thead>' -f (ConvertTo-Html5 $category.Title), (ConvertTo-Html5 $category.Hint)))
            $identical = 0
            $other = 0
            $cut = 0
            foreach ($row in $own) {
                $quiet = $row.Status -in @('IDENTICAL', 'SAME_CONTENT', 'BACKUP_RECORD') -and -not $row.Alert
                if ($quiet) { $identical++ } else { $other++ }
                if (($quiet -and $identical -gt $maxIdentical) -or (-not $quiet -and $other -gt $maxOther)) { $cut++; continue }
                $writer.Write(('<tbody class="item{0}"><tr><td class="st"><span class="tag {1}">{2}</span></td><td class="file">{3}' -f $(if ($quiet) { ' quiet' } else { '' }), $row.Status, (ConvertTo-Html5 (Get-StatusText $row)), (ConvertTo-Html5 $row.File)))
                if ($row.Explanation) { $writer.Write(('<p class="why{0}">{1}</p>' -f $(if ($row.Alert -or ($row.Category -eq 'RELEASE' -and $row.Status -eq 'DIFFERENT')) { ' alert' } else { '' }), (ConvertTo-Html5 $row.Explanation))) }
                $writer.Write('</td>')
                if (-not $row.A -and -not $row.B) { $writer.Write('<td class="side none" colspan="2">se compara como un solo elemento</td></tr>') }
                else { $mark = $row.Status -eq 'DIFFERENT'; $writer.Write((Get-SideHtml $row.A $row.B $mark)); $writer.Write((Get-SideHtml $row.B $row.A $mark)); $writer.Write('</tr>') }
                if ($row.Blocks.Count -gt 0) {
                    $writer.Write('<tr class="more"><td></td><td colspan="3">')
                    foreach ($block in $row.Blocks) { $writer.Write((Get-BlockHtml $block)) }
                    $writer.Write('</td></tr>')
                }
                $writer.Write("</tbody>`n")
            }
            $writer.Write('</table></div>')
            if ($cut -gt 0) { $writer.Write(('<p class="cut">Hay {0:N0} archivos más que no entran en esta página. Están todos en {1}.</p>' -f $cut, (ConvertTo-Html5 $CsvName))) }
            $writer.Write('</section>')
        }
        $writer.Write(@'
<p class="empty" id="none">Ningún archivo coincide con la búsqueda.</p>
<script>
(function(){var q=document.getElementById('q'),only=document.getElementById('only'),none=document.getElementById('none'),
items=[].slice.call(document.querySelectorAll('tbody.item')),sections=[].slice.call(document.querySelectorAll('section'));
function apply(){var t=q.value.trim().toLowerCase(),any=false;
items.forEach(function(i){var show=(!only.checked||!i.classList.contains('quiet'))&&(!t||i.textContent.toLowerCase().indexOf(t)>=0);i.hidden=!show;any=any||show;});
sections.forEach(function(s){s.hidden=!s.querySelector('tbody.item:not([hidden])');});none.style.display=any?'none':'block';}
q.addEventListener('input',apply);only.addEventListener('change',apply);})();
</script></main></body></html>
'@)
    }
    finally { $writer.Dispose() }
}

function Write-CategoryLog {
    # Resumen en pantalla, por tipo de archivo. El detalle completo está en el informe.
    param([Parameter(Mandatory=$true)][AllowEmptyCollection()][object[]]$Rows)
    foreach ($category in $script:Categories) {
        $own = @($Rows | Where-Object { $_.Category -eq $category.Id })
        if ($own.Count -eq 0) { continue }
        if ($category.Id -eq 'RECORD') { Write-Log -Message "$($category.Title): $($own.Count) archivos, cambian siempre y no se cuentan."; continue }
        $parts = @()
        foreach ($status in 'IDENTICAL', 'DIFFERENT', 'ONLY_IN_A', 'ONLY_IN_B', 'MOVED', 'SAME_CONTENT', 'UNREADABLE') {
            $count = @($own | Where-Object { $_.Status -eq $status }).Count
            if ($count -eq 0) { continue }
            $parts += switch ($status) {
                'IDENTICAL'    { "$count con el mismo hash" }
                'DIFFERENT'    { if ($category.Id -eq 'RELEASE') { "$count CON OTRO HASH" } else { "$count distintos" } }
                'ONLY_IN_A'    { "$count solo en A" }
                'ONLY_IN_B'    { "$count solo en B" }
                'MOVED'        { "$count con otro nombre o carpeta" }
                'SAME_CONTENT' { "$count con otros bytes pero el mismo contenido" }
                'UNREADABLE'   { "$count que no se pudieron leer" }
            }
        }
        $review = @($own | Where-Object { $_.Alert -or $_.Status -notin @('IDENTICAL', 'SAME_CONTENT') } | Sort-Object @{ Expression = { [Array]::IndexOf($script:StatusOrder, $_.Status) } }, File)
        $level = if ($review.Count -eq 0) { 'INFO' } elseif (@($own | Where-Object { $_.Status -eq 'UNREADABLE' }).Count -gt 0 -or ($category.Id -eq 'RELEASE' -and @($own | Where-Object { $_.Status -eq 'DIFFERENT' }).Count -gt 0)) { 'ERROR' } else { 'WARN' }
        Write-Log -Level $level -Message "$($category.Title): $($parts -join ', ')."
        foreach ($row in ($review | Select-Object -First $script:MaxListed)) {
            Write-Host "    [$(Get-StatusText $row)] $($row.File)"
            if ($row.Explanation) { Write-Host "        $($row.Explanation)" }
            if ($row.Status -eq 'DIFFERENT' -and $row.A -and $row.B) {
                Write-Host ('        A: {0}  {1}' -f $row.A.Hash, (Format-Size $row.A.Length))
                Write-Host ('        B: {0}  {1}' -f $row.B.Hash, (Format-Size $row.B.Length))
            }
        }
        if ($review.Count -gt $script:MaxListed) { Write-Host "    ... y $($review.Count - $script:MaxListed) más (están todos en el informe)" }
    }
}

function Get-Verdict {
    # Una frase, con los releases primero. Code: 0 = mismo contenido, 2 = hay algo para revisar, 1 = incompleta.
    param([Parameter(Mandatory=$true)][AllowEmptyCollection()][object[]]$Rows, [int]$LinkCount = 0)
    $counted = @($Rows | Where-Object { $_.Category -ne 'RECORD' -and $_.Status -notin @('GIT_INTERNAL', 'MERGED') })
    $releases = @($counted | Where-Object { $_.Category -eq 'RELEASE' })
    $count = @{}
    foreach ($status in $script:StatusOrder) { $count[$status] = @($counted | Where-Object { $_.Status -eq $status }).Count }
    $release = @{}
    foreach ($status in $script:StatusOrder) { $release[$status] = @($releases | Where-Object { $_.Status -eq $status }).Count }
    $differences = $count.DIFFERENT + $count.ONLY_IN_A + $count.ONLY_IN_B + $count.MOVED
    $summary = "$($count.DIFFERENT) distintos, $($count.ONLY_IN_A) solo en A, $($count.ONLY_IN_B) solo en B, $($count.MOVED) con otro nombre o carpeta"
    $alerts = @($counted | Where-Object { $_.Alert }).Count
    $links = if ($LinkCount -gt 0) { " Sin contar $LinkCount enlaces a otras carpetas." } else { '' }
    $sameReleases = if ($releases.Count -gt 0 -and $release.IDENTICAL -eq $releases.Count) { "Los $($releases.Count) archivos de releases tienen el mismo hash" } else { '' }

    if ($count.UNREADABLE -gt 0) { $code = 1; $tone = 'bad'; $text = "COMPARACIÓN INCOMPLETA. No se pudieron leer $($count.UNREADABLE) elementos. Del resto: $summary." }
    elseif ($release.DIFFERENT -gt 0) { $code = 2; $tone = 'bad'; $text = "CAMBIARON RELEASES. $($release.DIFFERENT) de $($releases.Count) archivos de releases tienen otro hash. En total: $summary." }
    elseif ($release.ONLY_IN_A + $release.ONLY_IN_B + $release.MOVED -gt 0) { $code = 2; $tone = 'warn'; $text = "HAY DIFERENCIAS EN RELEASES. Ninguno cambió de hash, pero hay $($release.ONLY_IN_A) solo en A, $($release.ONLY_IN_B) solo en B y $($release.MOVED) en otro lugar. En total: $summary." }
    elseif ($differences -gt 0) { $code = 2; $tone = 'warn'; $text = if ($sameReleases) { "HAY DIFERENCIAS, PERO NO EN LOS RELEASES. $sameReleases. En el resto: $summary." } else { "HAY DIFERENCIAS. $summary." } }
    elseif ($alerts -gt 0) { $code = 2; $tone = 'bad'; $text = "IGUALES ENTRE SÍ, PERO ALTERADOS. $alerts archivos son iguales en las dos carpetas y no coinciden con lo que guardó el backup." }
    elseif ($counted.Count -eq 0) { $code = 0; $tone = 'warn'; $text = 'NO HAY ARCHIVOS PARA COMPARAR en ninguna de las dos carpetas.' }
    elseif ($count.SAME_CONTENT -gt 0 -or @($Rows | Where-Object { $_.Status -eq 'BACKUP_RECORD' }).Count -gt 0) {
        $code = 0; $tone = 'ok'
        $text = "MISMO CONTENIDO. " + $(if ($sameReleases) { "$sameReleases. " } else { '' }) + "En total: $($count.IDENTICAL) idénticos" + $(if ($count.SAME_CONTENT -gt 0) { " y $($count.SAME_CONTENT) con el mismo contenido y otro empaquetado o contador." } else { '.' })
    }
    else { $code = 0; $tone = 'ok'; $text = 'IGUALES. Todos los archivos tienen el mismo hash en las dos carpetas.' }
    return [PSCustomObject]@{ Code = $code; Tone = $tone; Text = $text + $links }
}

# -----------------------------------------------------------------------------
# Programa
# -----------------------------------------------------------------------------
$script:TempDir = $null
$exitCode = 1
try {
    Add-Type -AssemblyName System.IO.Compression
    $rootA = Resolve-Folder -Path $FolderA -Label 'A'
    $rootB = Resolve-Folder -Path $FolderB -Label 'B'
    $prefixA = Get-FolderPrefix $rootA
    $prefixB = Get-FolderPrefix $rootB
    if ($prefixA -eq $prefixB) { throw 'Elegiste la misma carpeta dos veces.' }
    if ($prefixA.StartsWith($prefixB, [StringComparison]::OrdinalIgnoreCase) -or $prefixB.StartsWith($prefixA, [StringComparison]::OrdinalIgnoreCase)) {
        throw 'Una carpeta está dentro de la otra. Elegí dos carpetas separadas.'
    }

    Write-Log -Message "Carpeta A: $rootA"
    Write-Log -Message "Carpeta B: $rootB"
    $contentA = Get-FolderContent -Root $rootA -Label 'A'
    $contentB = Get-FolderContent -Root $rootB -Label 'B'
    foreach ($content in @($contentA, $contentB)) { Write-Log -Message ('{0}: {1} archivos, {2}' -f $content.Label, $content.Files.Count, (Format-Size $content.Bytes)) }

    Write-Log -Message 'Calculando el SHA256 de cada archivo...'
    Add-FileHash -Content $contentA
    Add-FileHash -Content $contentB
    Add-ManifestInfo -Content $contentA
    Add-ManifestInfo -Content $contentB

    $script:TempDir = Join-Path ([IO.Path]::GetTempPath()) ('ghb-compare-' + [guid]::NewGuid().ToString('N'))
    New-Item -ItemType Directory -Path $script:TempDir | Out-Null

    $rows = @(Get-ComparisonRows -ContentA $contentA -ContentB $contentB)
    Set-RowCategory -Rows $rows -Roots @($rootA, $rootB)
    $rows += @(Resolve-GitMirrorRow -Rows $rows -RootA $rootA -RootB $rootB)
    Join-MovedRow -Rows $rows

    # Detalle de lo que cambió, empezando por los releases.
    $order = @($script:Categories | ForEach-Object { $_.Id })
    $pending = @($rows | Where-Object { $_.Status -eq 'DIFFERENT' -and $_.A -and $_.B } | Sort-Object @{ Expression = { [Array]::IndexOf($order, $_.Category) } }, File)
    $notes = @()
    if ($pending.Count -gt 0) {
        Write-Log -Message "Analizando qué cambió (archivos distintos: $($pending.Count))..."
        $watch = [Diagnostics.Stopwatch]::StartNew()
        for ($i = 0; $i -lt $pending.Count; $i++) {
            # El código fuente y los bundles se revisan siempre: sin abrirlos no se sabe si cambiaron.
            if ($i -ge $script:MaxDetailed -and $pending[$i].Category -eq 'OTHER') { $pending[$i].Explanation = 'Sin detalle: hay demasiados archivos distintos.'; continue }
            try { Resolve-DifferentRow $pending[$i] }
            catch { $pending[$i].Explanation = "No se pudo analizar el detalle: $($_.Exception.Message)" }
            if ($watch.Elapsed.TotalSeconds -ge 5) { $watch.Restart(); Write-Log -Message "Analizando: $($i + 1) de $($pending.Count)" }
        }
        $skipped = @($pending | Where-Object { $_.Explanation -like 'Sin detalle:*' }).Count
        if ($skipped -gt 0) { $notes += "Hay $skipped archivos distintos sin el detalle de qué cambió, porque son demasiados. Sus hashes están igual en el informe." }
    }

    # Iguales entre sí, pero distintos de lo que se descargó o se publicó.
    foreach ($row in $rows) {
        if ($row.Status -eq 'IDENTICAL' -and $row.A -and $row.B -and ((Test-FileAltered $row.A) -or (Test-FileAltered $row.B))) {
            $row.Alert = $true
            $row.Explanation = 'Es igual en las dos carpetas, pero no coincide con lo que guardó el backup.'
        }
    }
    $rows = @($rows | Where-Object { $_.Status -ne 'MERGED' })
    $visible = @($rows | Where-Object { $_.Status -ne 'GIT_INTERNAL' })

    $links = @(@($contentA.Links | ForEach-Object { "A: $_" }) + @($contentB.Links | ForEach-Object { "B: $_" }))
    foreach ($link in $links) { $notes += "Es un enlace a otra carpeta y no se recorrió: $link" }

    $notes += @(Get-BackupStateNote -Content $contentA) + @(Get-BackupStateNote -Content $contentB)
    foreach ($side in @(@('A', 'B'), @('B', 'A'))) {
        $kept = $script:OnlyKeptIn[$side[0]]
        if ($kept -gt 0) { $notes += "$($side[0]) conserva $(Format-Count $kept 'versión anterior de una rama o tag' 'versiones anteriores de ramas o tags') que $($side[1]) no tiene: si borrás $($side[0]), se $(if ($kept -eq 1) { 'pierde' } else { 'pierden' })." }
    }

    Write-CategoryLog -Rows $visible
    foreach ($note in $notes) { Write-Log -Level WARN -Message $note }
    $verdict = Get-Verdict -Rows $rows -LinkCount $links.Count

    $folder = Get-ReportFolder -Folders @($rootA, $rootB)
    try {
        if (-not $folder) { throw 'no hay una carpeta donde escribir.' }
        $base = Join-Path $folder ('carpetas_{0}' -f (Get-Date -Format 'yyyyMMdd_HHmmss_fff'))
        Save-CsvReport -Rows @($rows | Sort-Object @{ Expression = { [Array]::IndexOf($order, $_.Category) } }, File) -Path "$base.csv"
        Save-HtmlReport -Rows $visible -Path "$base.html" -RootA $rootA -RootB $rootB -Verdict $verdict.Text -Tone $verdict.Tone -Notes $notes -CsvName (Split-Path -Leaf "$base.csv")
        Write-Log -Message "PLANILLA: $base.csv"
        Write-Log -Message "INFORME: $base.html"
    }
    catch { Write-Log -Level WARN -Message "No se pudo guardar el informe: $($_.Exception.Message)" }

    $level = switch ($verdict.Tone) { 'ok' { 'SUCCESS' } 'warn' { 'WARN' } default { 'ERROR' } }
    Write-Log -Level $level -Message "RESULTADO: $($verdict.Text)"
    $exitCode = $verdict.Code
}
catch {
    Write-Log -Level ERROR -Message $_.Exception.Message
    $exitCode = 1
}
finally {
    if ($script:TempDir -and (Test-Path -LiteralPath $script:TempDir)) { Remove-Item -LiteralPath $script:TempDir -Recurse -Force -ErrorAction SilentlyContinue }
}
exit $exitCode
