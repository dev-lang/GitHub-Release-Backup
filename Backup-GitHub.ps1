
param(
    [string]$Repository,
    [string]$Owner,
    [string]$Repo,
    [string]$Destination = "D:\GitHub-Backups",
    [switch]$SkipGitMirror
)

$ErrorActionPreference = "Stop"

# ============================================================
# 1. IDENTIFICAR REPOSITORIO
# ============================================================

if ($Repository) {
    if ($Repository -match '^https?://(?:www\.)?github\.com/([^/]+)/([^/?#]+)') {
        $Owner = $Matches[1]
        $Repo = $Matches[2] -replace '\.git$', ''
    }
    else {
        throw "URL de GitHub no valida: $Repository"
    }
}

if (!$Owner -or !$Repo) {
    throw "Indica -Repository o ambos parametros -Owner y -Repo."
}

if ($Owner -notmatch '^[a-zA-Z0-9-]+$' -or
    $Repo -notmatch '^[a-zA-Z0-9._-]+$') {
    throw "Nombre de usuario o repositorio no valido."
}

$BaseDir = Join-Path $Destination $Repo
$ReleaseDir = Join-Path $BaseDir "releases"
$MirrorDir = Join-Path $Destination "$Repo-git-mirror.git"

New-Item -ItemType Directory -Force -Path $ReleaseDir |
    Out-Null

$Headers = @{
    "User-Agent" = "GitHub-Universal-Backup"
    "Accept" = "application/vnd.github+json"
}

$Api = "https://api.github.com/repos/$Owner/$Repo"

# ============================================================
# 2. CONSULTAR TODOS LOS RELEASES
# ============================================================

Write-Host "`n========================================" -ForegroundColor Cyan
Write-Host " GITHUB BACKUP"
Write-Host " Repositorio: $Owner/$Repo"
Write-Host " Destino: $BaseDir"
Write-Host "========================================`n" -ForegroundColor Cyan

$AllReleases = @()
$Page = 1

do {
    Write-Host "Consultando pagina $Page..."

    $URL = "$Api/releases?per_page=100&page=$Page"

    $Response = Invoke-RestMethod -Uri $URL -Headers $Headers

    $AllReleases += $Response
    $Page++

} while ($Response.Count -gt 0)

$AllReleases = @(
    $AllReleases | Sort-Object {
        if ($_.published_at) {
            $_.published_at
        } else {
            $_.created_at
        }
    }
)

Write-Host "`nReleases encontrados: $($AllReleases.Count)" `
    -ForegroundColor Green

# ============================================================
# 3. DESCARGAR RELEASES
# ============================================================

$Index = 0

foreach ($Release in $AllReleases) {

    $Index++

    $Tag = $Release.tag_name

    $SafeTag = $Tag -replace '[\\/:*?"<>|]', '_'

    $Date = if ($Release.published_at) {
        ([datetime]$Release.published_at).ToString("yyyy-MM-dd")
    } else {
        ([datetime]$Release.created_at).ToString("yyyy-MM-dd")
    }

    $FolderName = "${Date}_${SafeTag}"
    $Folder = Join-Path $ReleaseDir $FolderName
    $AssetsFolder = Join-Path $Folder "assets"

    New-Item -ItemType Directory -Force -Path $AssetsFolder |
        Out-Null

    Write-Host "`n[$Index/$($AllReleases.Count)] $Tag" `
        -ForegroundColor Yellow

    # --------------------------------------------------------
    # Assets originales
    # --------------------------------------------------------

    foreach ($Asset in $Release.assets) {

        $SafeName = [IO.Path]::GetFileName($Asset.name)
        $File = Join-Path $AssetsFolder $SafeName

        if ((Test-Path $File) -and
            (Get-Item $File).Length -eq $Asset.size) {

            Write-Host "  [EXISTE] $SafeName"
            continue
        }

        if (Test-Path $File) {
            Remove-Item $File -Force
        }

        Write-Host "  [ASSET] $SafeName"

        Invoke-WebRequest `
            -Uri $Asset.browser_download_url `
            -Headers $Headers `
            -OutFile $File
    }

    # --------------------------------------------------------
    # Codigo fuente ZIP
    # --------------------------------------------------------

    $SourceZip = Join-Path $Folder "source-code.zip"

    if (!(Test-Path $SourceZip)) {

        Write-Host "  [SOURCE] ZIP"

        Invoke-WebRequest `
            -Uri $Release.zipball_url `
            -Headers $Headers `
            -OutFile $SourceZip
    }

    # --------------------------------------------------------
    # Codigo fuente TAR.GZ
    # --------------------------------------------------------

    $SourceTar = Join-Path $Folder "source-code.tar.gz"

    if (!(Test-Path $SourceTar)) {

        Write-Host "  [SOURCE] TAR.GZ"

        Invoke-WebRequest `
            -Uri $Release.tarball_url `
            -Headers $Headers `
            -OutFile $SourceTar
    }

    # --------------------------------------------------------
    # Metadatos
    # --------------------------------------------------------

    $Release |
        ConvertTo-Json -Depth 40 |
        Set-Content `
            -Path (Join-Path $Folder "release-info.json") `
            -Encoding UTF8
}

# ============================================================
# 4. INDICE GENERAL
# ============================================================

$AllReleases |
    ConvertTo-Json -Depth 40 |
    Set-Content `
        -Path (Join-Path $BaseDir "releases-index.json") `
        -Encoding UTF8

# ============================================================
# 5. GIT MIRROR
# ============================================================

if (!$SkipGitMirror) {

    Write-Host "`nActualizando Git Mirror..." -ForegroundColor Cyan

    if (!(Get-Command git -ErrorAction SilentlyContinue)) {
        Write-Warning "Git no esta instalado. Se omite Git Mirror."
    }
    elseif (Test-Path $MirrorDir) {

        git -C $MirrorDir remote update --prune

        if ($LASTEXITCODE -ne 0) {
            throw "Error actualizando Git Mirror."
        }
    }
    else {

        git clone --mirror `
            "https://github.com/$Owner/$Repo.git" `
            $MirrorDir

        if ($LASTEXITCODE -ne 0) {
            throw "Error creando Git Mirror."
        }
    }
}

# ============================================================
# 6. MANIFEST SHA256
# ============================================================

Write-Host "`nCalculando SHA256..." -ForegroundColor Cyan

$Manifest = Get-ChildItem $ReleaseDir -File -Recurse |
    ForEach-Object {

        $Hash = Get-FileHash $_.FullName -Algorithm SHA256

        [PSCustomObject]@{
            File = $_.FullName.Substring($BaseDir.Length + 1)
            Size = $_.Length
            SHA256 = $Hash.Hash
        }
    }

$Manifest |
    Export-Csv `
        -Path (Join-Path $BaseDir "SHA256-MANIFEST.csv") `
        -NoTypeInformation `
        -Encoding UTF8

# ============================================================
# 7. RESUMEN
# ============================================================

$TotalFiles = (Get-ChildItem $ReleaseDir -File -Recurse).Count

$TotalSize = (
    Get-ChildItem $ReleaseDir -File -Recurse |
    Measure-Object Length -Sum
).Sum

Write-Host "`n========================================" -ForegroundColor Green
Write-Host " BACKUP COMPLETADO"
Write-Host "========================================"
Write-Host "Repositorio : $Owner/$Repo"
Write-Host "Releases    : $($AllReleases.Count)"
Write-Host "Archivos    : $TotalFiles"
Write-Host "Tamano      : $([math]::Round($TotalSize / 1GB, 2)) GB"
Write-Host "Ubicacion   : $BaseDir"
Write-Host "========================================`n" -ForegroundColor Green
