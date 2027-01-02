# Proveedores de releases para Backup-GitHub.ps1.
#
# Cada proveedor traduce la API de su plataforma a un formato común:
#   - Resolve-BackupSource: identifica plataforma, servidor, espacio de nombres y repo.
#   - Get-SourceReleases:   devuelve los releases normalizados.
#
# Release normalizado:
#   TagName, SortDate, FolderDate, Raw (JSON original, para release-info.json),
#   Assets  = @( @{ Name; Url; Size (o $null); Digest (sha256 o $null) } ),
#   Sources = @( @{ FileName; Url } )   # archivos de código fuente
#
# Este archivo se carga con dot-sourcing desde Backup-GitHub.ps1 y usa sus
# funciones Write-Log e Invoke-WithRetry.

$script:KnownHosts = @{
    'github.com'   = 'GitHub'
    'gitlab.com'   = 'GitLab'
    'codeberg.org' = 'Gitea'
    'gitea.com'    = 'Gitea'
}

$script:ProviderNames = @{
    'GitHub' = 'GitHub'
    'Gitea'  = 'Gitea/Forgejo'
    'GitLab' = 'GitLab'
    'Git'    = 'Git genérico'
    'Unknown' = 'plataforma no detectada'
}

function Test-PathSegment {
    param([string]$Value)
    return ($Value -match '^[A-Za-z0-9_.-]+$') -and ($Value -ne '.') -and ($Value -ne '..')
}

function ConvertTo-SafeFileName {
    param([string]$Name, [string]$Fallback = 'archivo')
    $leaf = [string]$Name
    if ($leaf -match '[\\/]') { $leaf = ($leaf -split '[\\/]')[-1] }
    $leaf = $leaf -replace '[\x00-\x1f\\/:*?"<>|]', '_'
    $leaf = $leaf.Trim().TrimEnd('.')
    if (-not $leaf -or $leaf -eq '.' -or $leaf -eq '..') { $leaf = $Fallback }
    # Windows no permite estos nombres, con o sin extensión.
    if ($leaf -match '^(CON|PRN|AUX|NUL|COM[1-9]|LPT[1-9])(\..*)?$') { $leaf = "_$leaf" }
    return $leaf
}

function Get-UniqueAssetName {
    # Dos assets con el mismo nombre en un release no pueden pisarse entre sí.
    param([string]$Name, [hashtable]$Used)
    $candidate = $Name; $n = 2
    # También se reserva "<nombre>.partial", que se usa durante la descarga.
    while ($Used.ContainsKey($candidate.ToLowerInvariant()) -or $Used.ContainsKey("$candidate.partial".ToLowerInvariant())) {
        $candidate = '{0} ({1}){2}' -f [IO.Path]::GetFileNameWithoutExtension($Name), $n, [IO.Path]::GetExtension($Name)
        $n++
    }
    $Used[$candidate.ToLowerInvariant()] = $true
    $Used["$candidate.partial".ToLowerInvariant()] = $true
    return $candidate
}

function Get-SortDateValue {
    # Fecha para ordenar y para el nombre de carpeta. ConvertFrom-Json devuelve
    # texto en Windows PowerShell 5.1 y DateTime en PowerShell 7.
    param($Primary, $Secondary)
    if ($Primary) { return $Primary }
    return $Secondary
}

function Split-RepositoryUrl {
    # Devuelve servidor (esquema + host [+ subruta de -ServerUrl]) y segmentos de ruta.
    param([string]$Url, [string]$ServerUrl)

    $value = $Url.Trim()
    if ($value -notmatch '^(https?)://([^/?#]+)(/[^?#]*)?') {
        throw "URL de repositorio no válida: $Url"
    }
    if ($Matches[2] -match '@') {
        throw 'La URL del repositorio no debe incluir usuario, contraseña ni token.'
    }
    $server = '{0}://{1}' -f $Matches[1].ToLowerInvariant(), $Matches[2].ToLowerInvariant()
    $path = [string]$Matches[3]

    if ($ServerUrl) {
        $serverTrim = $ServerUrl.TrimEnd('/')
        if (-not $value.ToLowerInvariant().StartsWith($serverTrim.ToLowerInvariant() + '/')) {
            throw "La URL del repositorio no pertenece al servidor indicado en -ServerUrl ($ServerUrl)."
        }
        $server = $serverTrim
        $path = ($value.Substring($serverTrim.Length) -split '[?#]')[0]
    }

    # GitLab separa las páginas del proyecto con /-/ (por ejemplo, /-/releases).
    $hasProjectSeparator = $path -match '/-/'
    $path = ($path -split '/-/')[0]
    $segments = @($path.Trim('/') -split '/' | Where-Object { $_ })
    if ($segments.Count -gt 0) {
        $segments[$segments.Count - 1] = $segments[$segments.Count - 1] -replace '\.git$', ''
    }
    return [PSCustomObject]@{ Server = $server; Segments = $segments; HasProjectSeparator = $hasProjectSeparator }
}

function Find-ProviderForServer {
    # Para servidores propios: prueba la API de Gitea/Forgejo y luego la de GitLab.
    # Si ninguna responde y la URL se puede clonar con git, es un repositorio Git genérico.
    param([string]$Server, [string[]]$Segments, [string]$RepositoryUrl)

    $headers = @{ 'User-Agent' = 'GitHub-Release-Backup'; 'Accept' = 'application/json' }
    try {
        $version = Invoke-RestMethod -Uri "$Server/api/v1/version" -Headers $headers -TimeoutSec 20
        if ($version -and $version.version) { return 'Gitea' }
    }
    catch { }

    if ($Segments.Count -ge 2) {
        $encoded = [Uri]::EscapeDataString(($Segments -join '/'))
        try {
            $project = Invoke-RestMethod -Uri "$Server/api/v4/projects/$encoded" -Headers $headers -TimeoutSec 20
            if ($project -and $project.path_with_namespace) { return 'GitLab' }
        }
        catch { }
    }

    if ($RepositoryUrl -and (Get-Command git -ErrorAction SilentlyContinue)) {
        $probe = Invoke-GitCapture -Arguments @('ls-remote', '--heads', '--', $RepositoryUrl)
        if ($probe.ExitCode -eq 0) { return 'Git' }
    }

    $hostName = ([Uri]$Server).Host
    throw "No se pudo detectar la plataforma de $hostName ni clonar la URL con git. Elegí la plataforma (en la interfaz, el desplegable Plataforma; en la línea de comandos, -Provider Gitea, GitLab o Git). Si el servidor está en una subruta, indicá también -ServerUrl."
}

function Resolve-BackupSource {
    param(
        [string]$Repository,
        [string]$Owner,
        [string]$Repo,
        [ValidateSet('Auto', 'GitHub', 'Gitea', 'GitLab', 'Git', 'Unknown')][string]$Provider = 'Auto',
        [string]$ServerUrl,
        # Sin red (por ejemplo, -VerifyOnly): no se consulta el servidor para detectar la plataforma.
        [switch]$Offline,
        # Carpeta de destino: sin red, se usa para encontrar el backup ya hecho.
        [string]$BackupRoot
    )

    if ($ServerUrl) {
        if ($ServerUrl -notmatch '^https?://[^/?#]+(/[^?#]*)?$') { throw "-ServerUrl no válido: $ServerUrl" }
        if ($ServerUrl -match '^https?://[^/]*@') { throw '-ServerUrl no debe incluir usuario, contraseña ni token.' }
        $ServerUrl = $ServerUrl.TrimEnd('/')
    }

    if ($Repository) {
        if ($Provider -eq 'Git' -and $Repository.Trim() -notmatch '^https?://') {
            throw 'El modo Git genérico acepta URLs http:// o https://.'
        }
        $parts = Split-RepositoryUrl -Url $Repository -ServerUrl $ServerUrl
        $server = $parts.Server
        $segments = @($parts.Segments)
        $hasProjectSeparator = $parts.HasProjectSeparator
    }
    elseif ($Owner -and $Repo) {
        # Compatibilidad: -Owner/-Repo sin servidor significa github.com.
        $server = if ($ServerUrl) { $ServerUrl } else { 'https://github.com' }
        if ($Owner.Trim('/') -match '/' -and $Provider -ne 'GitLab') {
            throw 'Nombre de usuario o repositorio no válido.'
        }
        $segments = @(($Owner.Trim('/') -split '/') + @($Repo))
        $hasProjectSeparator = $false
    }
    else {
        throw 'Indicá -Repository o ambos parámetros -Owner y -Repo.'
    }

    # www.github.com y similares se tratan como el host sin www.
    $hostName = ([Uri]$server).Host
    if ($hostName.StartsWith('www.') -and $script:KnownHosts.ContainsKey($hostName.Substring(4)) -and -not $ServerUrl) {
        $server = $server -replace '://www\.', '://'
        $hostName = $hostName.Substring(4)
    }

    $knownProvider = if ($script:KnownHosts.ContainsKey($hostName)) { $script:KnownHosts[$hostName] } else { $null }
    if ($knownProvider -and $Provider -notin @('Auto', 'Git') -and $Provider -ne $knownProvider) {
        throw ("La URL es de {0} ({1}), pero se eligió la plataforma {2}. Elegí {1} o la detección automática." -f $hostName, $script:ProviderNames[$knownProvider], $script:ProviderNames[$Provider])
    }

    if ($Provider -eq 'Auto') {
        if ($knownProvider) {
            $Provider = $knownProvider
        }
        elseif ($Offline) {
            $Provider = 'Unknown'
            if ($segments.Count -gt 2) {
                # Sin red no se sabe si es Gitea (dueño/repo/...) o GitLab (grupo/sub/proyecto):
                # se usa la carpeta de backup que ya exista para alguna de las dos lecturas.
                # (Un repositorio Git genérico usa la misma carpeta que la lectura de GitLab: el último segmento.)
                $candidates = @(
                    [PSCustomObject]@{ Provider = 'Gitea'; Segments = @($segments[0], ($segments[1] -replace '\.git$', '')) },
                    [PSCustomObject]@{ Provider = 'GitLab'; Segments = $segments }
                )
                $found = @($candidates | Where-Object {
                    $BackupRoot -and (Test-Path -LiteralPath (Join-Path (Join-Path $BackupRoot $_.Segments[$_.Segments.Count - 1]) 'SHA256-MANIFEST.csv'))
                })
                if ($found.Count -eq 2 -and $found[0].Segments[-1] -eq $found[1].Segments[-1]) { $found = @($found[1]) }
                if ($found.Count -ne 1) {
                    throw "No se puede saber sin conexión qué parte de la URL es el repositorio en $hostName. Elegí la plataforma (desplegable Plataforma o -Provider Gitea / -Provider GitLab)."
                }
                $Provider = $found[0].Provider
                $segments = @($found[0].Segments)
            }
        }
        else {
            $Provider = Find-ProviderForServer -Server $server -Segments $segments -RepositoryUrl $Repository
        }
    }

    if ($Provider -eq 'GitHub') {
        if (([Uri]$server).Host -ne 'github.com') { throw 'El proveedor GitHub solo admite github.com.' }
        # Igual que antes: siempre https://github.com, aunque la URL diga http:// o un puerto.
        $server = 'https://github.com'
    }

    # URLs de GitLab sin /-/ que terminan en una página conocida del proyecto.
    if ($Provider -eq 'GitLab' -and -not $hasProjectSeparator -and $segments.Count -gt 2 -and
        $segments[$segments.Count - 1] -in @('releases', 'tags', 'issues', 'merge_requests')) {
        $segments = @($segments[0..($segments.Count - 2)])
    }

    # GitHub y Gitea usan dueño/repo; GitLab admite grupos y subgrupos; un
    # repositorio Git genérico puede tener cualquier ruta (el último segmento es el nombre).
    if ($Provider -in @('Git', 'Unknown')) {
        if ($segments.Count -lt 1) { throw 'URL incompleta: falta la ruta del repositorio.' }
    }
    elseif ($Provider -eq 'GitLab') {
        if ($segments.Count -lt 2) { throw "URL de GitLab incompleta: se esperaba grupo/proyecto." }
    }
    else {
        if ($segments.Count -lt 2) { throw "URL incompleta: se esperaba dueño/repositorio." }
        $segments = @($segments[0], $segments[1])
        if ($Repository) { $segments[1] = $segments[1] -replace '\.git$', '' }
    }

    foreach ($segment in $segments) {
        if (-not (Test-PathSegment $segment)) { throw "Nombre de usuario, grupo o repositorio no válido: $segment" }
    }
    if ($Provider -eq 'GitHub' -and $segments[0] -notmatch '^[A-Za-z0-9-]+$') {
        throw 'Nombre de usuario o repositorio no válido.'
    }

    $name = $segments[$segments.Count - 1]
    $namespace = if ($segments.Count -gt 1) { ($segments[0..($segments.Count - 2)]) -join '/' } else { '' }
    $fullPath = if ($namespace) { "$namespace/$name" } else { $name }

    $source = [PSCustomObject]@{
        Provider     = $Provider
        ProviderName = $script:ProviderNames[$Provider]
        Server       = $server
        Namespace    = $namespace
        Name         = $name
        FullPath     = $fullPath
        WebUrl       = "$server/$fullPath"
        CloneUrl     = "$server/$fullPath.git"
        ApiBase      = $null
        Headers      = @{ 'User-Agent' = 'GitHub-Release-Backup' }
    }

    switch ($Provider) {
        'GitHub' {
            $source.ApiBase = "https://api.github.com/repos/$fullPath"
            $source.Headers['Accept'] = 'application/vnd.github+json'
        }
        'Gitea' {
            $source.ApiBase = "$server/api/v1/repos/$fullPath"
            $source.Headers['Accept'] = 'application/json'
        }
        'GitLab' {
            $source.ApiBase = "$server/api/v4/projects/$([Uri]::EscapeDataString($fullPath))"
            $source.Headers['Accept'] = 'application/json'
        }
        'Git' {
            # Se clona exactamente la URL indicada (algunos servidores no agregan .git solos).
            if ($Repository) { $source.CloneUrl = (($Repository.Trim() -split '#')[0]).TrimEnd('/') }
            $source.WebUrl = $source.CloneUrl
        }
    }
    return $source
}

function Get-PagedResults {
    # Pide páginas hasta recibir una vacía. $UrlForPage arma la URL de cada página.
    # GitHub avisa en el encabezado Link si hay otra: así no se gasta una consulta del
    # límite por hora en pedir la vacía. Una página incompleta no significa que sea la
    # última; una de 100 sin ese aviso, por las dudas, se sigue.
    param([Parameter(Mandatory = $true)]$Source, [Parameter(Mandatory = $true)][scriptblock]$UrlForPage)

    $all = @()
    $page = 1
    do {
        $url = & $UrlForPage $page
        Write-Log -Message "Consultando releases, página $page."
        if ($Source.Provider -eq 'GitHub') {
            $answer = Invoke-WithRetry -Operation "API releases página $page" -Action {
                # Invoke-RestMethod no muestra los encabezados en Windows PowerShell 5.1.
                $web = Invoke-WebRequest -Uri $url -Headers $Source.Headers -UseBasicParsing @script:WebLimits
                $json = [Text.Encoding]::UTF8.GetString($web.RawContentStream.ToArray())
                [PSCustomObject]@{ Items = @($json | ConvertFrom-Json | ForEach-Object { $_ }); Link = (@($web.Headers['Link']) -join ',') }
            }
            $items = @($answer.Items | Where-Object { $null -ne $_ })
            $more = $answer.Link -match 'rel="next"' -or $items.Count -ge 100
        }
        else {
            $response = Invoke-WithRetry -Operation "API releases página $page" -Action {
                Invoke-RestMethod -Uri $url -Headers $Source.Headers @script:WebLimits
            }
            $items = @($response | Where-Object { $null -ne $_ })
            $more = $items.Count -gt 0
        }
        $all += $items
        $page++
        if ($page -gt 1000) { throw 'Demasiadas páginas de releases (más de 1000).' }
    } while ($more)
    return , $all
}

function ConvertFrom-GitHubRelease {
    param($Release)
    # Windows no distingue mayúsculas: App.zip y app.zip serían el mismo archivo.
    $used = @{}
    $assets = foreach ($asset in @($Release.assets)) {
        if (-not $asset) { continue }
        $digest = $null
        if ($asset.digest -match '^sha256:([a-fA-F0-9]{64})$') { $digest = $Matches[1].ToLowerInvariant() }
        elseif ($asset.digest) { Write-Log -Level WARN -Message "Digest no reconocido para $($asset.name): $($asset.digest)" }
        [PSCustomObject]@{ Name = (Get-UniqueAssetName -Name (ConvertTo-SafeFileName $asset.name -Fallback ('asset-{0}' -f $asset.id)) -Used $used); Url = $asset.browser_download_url; Size = [long]$asset.size; Digest = $digest; Optional = $false; Id = $asset.id; PublishedName = $asset.name }
    }
    $date = Get-SortDateValue $Release.published_at $Release.created_at
    return [PSCustomObject]@{
        TagName    = $Release.tag_name
        SortDate   = $date
        FolderDate = $date
        Raw        = $Release
        Assets     = @($assets)
        Sources    = @(
            [PSCustomObject]@{ FileName = 'source-code.zip'; Url = $Release.zipball_url },
            [PSCustomObject]@{ FileName = 'source-code.tar.gz'; Url = $Release.tarball_url }
        )
    }
}

function ConvertFrom-GiteaRelease {
    param($Release)
    $used = @{}
    $assets = foreach ($asset in @($Release.assets)) {
        if (-not $asset) { continue }
        # Los adjuntos externos (Forgejo) informan tamaño 0: no se valida el tamaño.
        $size = if (($null -ne $asset.size) -and ([long]$asset.size -gt 0) -and ($asset.type -ne 'external')) { [long]$asset.size } else { $null }
        $name = Get-UniqueAssetName -Name (ConvertTo-SafeFileName $asset.name -Fallback ('asset-{0}' -f $asset.id)) -Used $used
        [PSCustomObject]@{ Name = $name; Url = $asset.browser_download_url; Size = $size; Digest = $null; Optional = $false; Id = $asset.id; PublishedName = $asset.name }
    }
    $sources = @()
    if ($Release.zipball_url) { $sources += [PSCustomObject]@{ FileName = 'source-code.zip'; Url = $Release.zipball_url } }
    if ($Release.tarball_url) { $sources += [PSCustomObject]@{ FileName = 'source-code.tar.gz'; Url = $Release.tarball_url } }
    $date = Get-SortDateValue $Release.published_at $Release.created_at
    return [PSCustomObject]@{
        TagName    = $Release.tag_name
        SortDate   = $date
        FolderDate = $date
        Raw        = $Release
        Assets     = @($assets)
        Sources    = $sources
    }
}

function ConvertFrom-GitLabRelease {
    param($Release)
    $used = @{}
    $assets = foreach ($link in @($Release.assets.links)) {
        if (-not $link) { continue }
        $url = if ($link.direct_asset_url) { $link.direct_asset_url } else { $link.url }
        $name = ConvertTo-SafeFileName $link.name -Fallback ('asset-{0}' -f $link.id)
        # El nombre de un link es texto libre ("Linux amd64"): si no tiene
        # extensión y la URL sí, se usa el nombre de archivo de la URL.
        if (-not [IO.Path]::GetExtension($name) -and $url) {
            $urlLeaf = ConvertTo-SafeFileName ([Uri]::UnescapeDataString((($url -split '[?#]')[0] -split '/')[-1])) -Fallback $name
            if ([IO.Path]::GetExtension($urlLeaf)) { $name = $urlLeaf }
        }
        $name = Get-UniqueAssetName -Name $name -Used $used
        # Los links de tipo runbook o image suelen ser páginas, no descargas: un fallo no cuenta como error.
        $optional = ($link.link_type -in @('runbook', 'image'))
        [PSCustomObject]@{ Name = $name; Url = $url; Size = $null; Digest = $null; Optional = $optional; Id = $link.id; PublishedName = $link.name }
    }
    $sources = foreach ($archive in @($Release.assets.sources)) {
        if (-not $archive -or -not $archive.format -or -not $archive.url) { continue }
        $format = $archive.format -replace '[^A-Za-z0-9.]', ''
        [PSCustomObject]@{ FileName = "source-code.$format"; Url = $archive.url }
    }
    $date = Get-SortDateValue $Release.released_at $Release.created_at
    return [PSCustomObject]@{
        TagName    = $Release.tag_name
        SortDate   = $date
        FolderDate = $date
        Raw        = $Release
        Assets     = @($assets)
        Sources    = @($sources)
    }
}

function Get-SourceReleases {
    param([Parameter(Mandatory = $true)]$Source)

    switch ($Source.Provider) {
        'GitHub' {
            $raw = Get-PagedResults -Source $Source -UrlForPage { param($p) "$($Source.ApiBase)/releases?per_page=100&page=$p" }
            $converter = 'ConvertFrom-GitHubRelease'
        }
        'Gitea' {
            $raw = Get-PagedResults -Source $Source -UrlForPage { param($p) "$($Source.ApiBase)/releases?limit=50&page=$p" }
            $converter = 'ConvertFrom-GiteaRelease'
        }
        'GitLab' {
            $raw = Get-PagedResults -Source $Source -UrlForPage { param($p) "$($Source.ApiBase)/releases?per_page=100&page=$p" }
            $converter = 'ConvertFrom-GitLabRelease'
        }
        'Git' {
            # Un repositorio Git suelto no tiene releases: solo se respaldan mirror y bundle.
            return
        }
    }

    $releases = foreach ($item in $raw) { & $converter $item }
    # Sin coma: el llamador envuelve con @(), así 0, 1 o N releases quedan como arreglo.
    return ($releases | Sort-Object { $_.SortDate })
}

function Get-RecentReleases {
    # Los diez releases más nuevos, con una consulta; el último publicado queda al
    # final. GitHub los ordena por la fecha del commit, que puede no coincidir.
    param([Parameter(Mandatory = $true)]$Source)
    $query = if ($Source.Provider -eq 'Gitea') { 'limit=10' } else { 'per_page=10' }
    $response = Invoke-RestMethod -Uri "$($Source.ApiBase)/releases?$query" -Headers $Source.Headers @script:WebLimits
    $converter = "ConvertFrom-$($Source.Provider)Release"
    return ($response | ForEach-Object { $_ } | Where-Object { $null -ne $_ } | ForEach-Object { & $converter $_ } | Sort-Object { $_.SortDate })
}

function Get-ReleaseFingerprint {
    # Identidad de los archivos publicados en un release, para saber si cambiaron.
    param([Parameter(Mandatory = $true)]$Raw)
    $files = if ($Raw.assets.PSObject.Properties['links']) { @($Raw.assets.links) } else { @($Raw.assets) }
    return (@($files | Where-Object { $_ } | ForEach-Object { '{0}|{1}|{2}' -f $_.id, $_.name, $_.size } | Sort-Object) -join "`n")
}

function Get-LatestCommitDate {
    # Fecha del último commit de la rama principal, por la API. Solo se usa si no hay Git.
    param([Parameter(Mandatory = $true)]$Source)
    $path = switch ($Source.Provider) { 'GitHub' { 'commits?per_page=1' } 'Gitea' { 'commits?limit=1' } 'GitLab' { 'repository/commits?per_page=1' } default { throw 'hace falta Git instalado.' } }
    $commit = @(Invoke-RestMethod -Uri "$($Source.ApiBase)/$path" -Headers $Source.Headers @script:WebLimits | ForEach-Object { $_ })[0]
    if ($commit.committed_date) { return $commit.committed_date }
    return $commit.commit.committer.date
}
