# GitHub Release Backup

**Preserve GitHub releases before they disappear.**

A PowerShell utility to back up releases, downloadable assets, source archives, release metadata, and Git history from GitHub, GitLab, Codeberg and Gitea/Forgejo.

## Supported platforms

| Platform | Detected automatically | Repository URL |
|---|---|---|
| GitHub (github.com) | Yes | `https://github.com/owner/repo` |
| GitLab (gitlab.com or self-hosted) | gitlab.com: yes; self-hosted: by probing its API | `https://gitlab.com/group/subgroup/project` |
| Codeberg, Gitea, Forgejo (codeberg.org, gitea.com or self-hosted) | codeberg.org and gitea.com: yes; self-hosted: by probing its API | `https://codeberg.org/owner/repo` |
| Any other Git server (generic Git: Git mirror and bundle only, no releases) | Yes, when the URL can be cloned and no other platform matches | `https://git.example.com/path/repo.git` |

For a self-hosted server, the script first tries the Gitea/Forgejo API (`/api/v1/version`), then the GitLab API, and finally `git ls-remote` on the URL; if the URL can be cloned, it is backed up as a generic Git repository. If nothing answers, pass `-Provider Gitea`, `-Provider GitLab` or `-Provider Git`.

Generic Git (`-Provider Git`) works with any `http://` or `https://` URL that `git clone` accepts, on any host (including GitHub, GitLab or Gitea when only the history is wanted). The URL is cloned exactly as given; the backup folder is named after the last part of the URL without `.git`. It needs Git installed, cannot be combined with `-SkipGitMirror`, and a repository that asks for a user name or password fails instead of waiting for input. Web archives such as the Wayback Machine usually store pages, not a working Git server, so their `.git` URLs normally cannot be cloned; check with `git ls-remote <url>` first. If the server lives under a sub-path (for example `https://example.com/git/`), also pass `-ServerUrl "https://example.com/git"`.

The platform you choose must match the URL's host: for example, a `gitlab.com` URL with `-Provider Gitea` is rejected. In the graphical interface, servers under a sub-path need the command line (`-ServerUrl`).

`-VerifyOnly` never contacts the server. For a self-hosted server with a URL of more than two parts (GitLab subgroups, or a Gitea URL such as `.../owner/repo/releases`), it uses the backup folder that already exists; if it cannot tell, choose the platform explicitly.

Before updating an existing backup, the script checks that the folder and the Git mirror belong to the same repository and platform; if not, it stops and asks for another destination. `backup-report.json` records `Provider` and `Server`.

Platform-specific code lives in `BackupProviders.ps1`; downloads, verification, the manifest, the Git mirror and the bundle work the same for every platform.

## Features

- Discovers all releases through the platform's REST API, including paginated results.
- Downloads release assets and the platform-generated source archives (ZIP and TAR.GZ; GitLab also offers TAR.BZ2 and TAR).
- Stores release metadata as JSON.
- Creates or updates a Git mirror (optional; requires Git).
- Packs the full Git history (branches and tags) into a portable `.bundle`, verified with `git bundle verify` and a test restore before it replaces the previous one.
- Retries transient API and download failures with exponential backoff.
- Downloads to temporary `.partial` files and promotes them only after validation.
- Preserves completed, verified files when a backup is run again.
- Compares release assets against the platform's SHA256 digest when it provides one (GitHub does; GitLab and Gitea/Forgejo do not, so those files are checked against the previous manifest).
- Generates a SHA256 manifest and a JSON execution report.
- Provides a local verification mode to detect missing or modified backup files.
- Compares an existing backup with what is published now, without downloading or changing anything.
- Compares two folders file by file by SHA256, without changing either of them, and writes a detailed report.
- Backs up a list of repositories (TXT or CSV) in one run, continuing when one fails, with a global report.
- Never loses history on a force push: when a branch or tag is rewritten or deleted on the server, the previous version is kept in the same mirror and bundle, and you are told about it.
- Shows the latest release and the last commit of each repository before starting, to choose what to download.
- Optionally downloads several GitHub release files at the same time.
- Optionally writes each run to a new time-stamped folder, so a later force push cannot overwrite an earlier copy.

## Requirements

- Windows 10 or Windows 11.
- Windows PowerShell 5.1 or PowerShell 7+.
- Internet connection.
- Git for Windows 2.29 or later (optional; required for the Git mirror and the Git bundle).
- `BackupProviders.ps1` and `New-GitBundle.ps1` in the same folder as `Backup-GitHub.ps1`. `Compare-Folders.ps1` works on its own.

Public repositories can be backed up without an account or token. Each platform's API rate limits still apply: GitHub allows 60 requests per hour without an account. A backup uses one request per 100 releases, and choosing what to download uses one more per repository. Release files, source archives and Git do not count.

A URL with a user name, password or token in it (`https://TOKEN@host/owner/repo`) is rejected, and that part is never written to logs, reports or saved settings.

## Graphical interface

Double-click `Backup-GitHub-GUI.cmd` (or run `Backup-GitHub-GUI.ps1`) to open a window where you can:

- Enter a repository URL from any supported platform (or `owner/repo` for GitHub), paste several URLs one per line, or pick a list of repositories (`.txt` or `.csv`). Pasted URLs are checked before starting and run as a list; they are saved to `%APPDATA%\GitHub-Release-Backup\listas-pegadas` so the list report can point to them.
- Choose the platform, or leave it on automatic detection.
- Choose the destination folder.
- Set the Git mirror/bundle, new time-stamped copy, fast download, download order and retry options.
- Choose what to download from the latest release and last commit of each repository.
- Run a backup, verify an existing one or compare it with the server, and follow the live output.
- Compare two folders by content (**Comparar carpetas...**) and open the report.
- Cancel a running backup and open the backup folder.

The interface runs `Backup-GitHub.ps1` or `Compare-Folders.ps1` in a separate PowerShell process, so it does exactly what the command line does and the window stays responsive. Keep all `.ps1` and `.cmd` files in the same folder. Each run's output is also saved to `logs\gui_YYYYMMDD_HHMMSS_<mode>_<owner>_<repo>.log` next to the scripts (or in `%LOCALAPPDATA%\GitHub-Release-Backup\logs` if that folder is not writable); use **Abrir registro (.log)** to open it. The last values used are saved in `%APPDATA%\GitHub-Release-Backup\gui-settings.json`.

## Usage

### Back up a repository using its URL

```powershell
.\Backup-GitHub.ps1 -Repository "https://github.com/octocat/Hello-World"
```

### Back up from GitLab or Codeberg

```powershell
.\Backup-GitHub.ps1 -Repository "https://gitlab.com/group/subgroup/project"
.\Backup-GitHub.ps1 -Repository "https://codeberg.org/owner/repo"
```

### Back up from a self-hosted server

```powershell
.\Backup-GitHub.ps1 -Repository "https://git.example.com/team/app" -Provider Gitea
.\Backup-GitHub.ps1 -Repository "https://example.com/gitlab/group/project" -Provider GitLab -ServerUrl "https://example.com/gitlab"
```

`-Provider` accepts `Auto` (default), `GitHub`, `Gitea` (also for Forgejo and Codeberg), `GitLab` and `Git` (generic Git: mirror and bundle only).

### Back up any Git repository (generic Git)

```powershell
.\Backup-GitHub.ps1 -Repository "https://git.example.com/projects/tool.git"
.\Backup-GitHub.ps1 -Repository "https://github.com/octocat/Hello-World" -Provider Git
```

### Back up a list of repositories

```powershell
.\Backup-GitHub.ps1 -RepositoryList "D:\Lists\repos.txt"
```

A `.txt` list has one repository URL per line; empty lines and lines starting with `#` are ignored:

```text
# My backups
https://github.com/octocat/Hello-World
https://gitlab.com/group/subgroup/project
https://codeberg.org/owner/repo
```

A `.csv` list (comma- or semicolon-separated, as Excel saves it) can also set the platform and server per repository (`Provider` and `ServerUrl` are optional):

```text
Repository,Provider,ServerUrl
https://git.example.com/team/app,Gitea,
https://example.com/gitlab/group/project,GitLab,https://example.com/gitlab
```

Each repository is backed up in turn with the same options (`-Destination`, `-SkipGitMirror`, `-Snapshot`, retries); if one fails, the rest continue. Repeated URLs are skipped. A summary and `list-reports\list_YYYYMMDD_HHMMSS.json` are written in the destination, and the exit code is `1` if any repository failed, `2` if any verification failed, otherwise `0`. `-VerifyOnly` works with lists too; its summary and report go to the `logs` folder next to the scripts, not to the destination. Repositories with the same name must go to different destinations (see Backup layout).

`owner/repo` is accepted as a shortcut for GitHub. To process only some repositories of a list, put their URLs in a text file and pass it as `-RepositorySelection`; they are processed in the order of that file.

### Check what is new before downloading

```powershell
.\Backup-GitHub.ps1 -RepositoryList "D:\Lists\repos.txt" -Preview
```

`-Preview` shows, for each repository, the latest release and its date, the date of the last commit on the main branch, and whether there is anything that the backup in `-Destination` does not have yet. It downloads nothing and writes nothing. It also works with a single `-Repository`, and returns objects, so it can be piped to `Export-Csv` or `Where-Object`.

In the graphical interface, **Elegir qué bajar antes de empezar** (on by default) opens that information in a window when you start a backup, with a checkbox for each repository. Repositories without news start unchecked.

It uses one API request per repository, for the releases; the commit comes from Git, which does not count towards the rate limit. The ten newest releases are compared: a change in an older one is not noticed until the next backup.

### Rewritten history (force push)

Running the backup again in the same folder never drops a commit, branch or tag that was already backed up. If someone rewrites or deletes a branch or a tag on the server, the backup:

1. Keeps the previous version inside the same mirror and the same `.bundle`, as `refs/respaldo/<heads|tags>/<name>/<commit>`.
2. Replaces the previous bundle only after checking that the new one contains everything the old one had.
3. Tells you: a warning in the log, an orange status in the graphical interface, a note in the list summary, `HistoryRewrites` in `backup-report.json`, and an entry in `HISTORIA-REESCRITA.txt` in the backup folder. The exit code is still `0`.

Only the difference is stored, not another full copy. Pull request references are kept as well, but only their number is reported.

To recover a previous version, take its name from `HISTORIA-REESCRITA.txt`:

```powershell
git clone "D:\GitHub-Backups\Hello-World\Hello-World.bundle" C:\temp\rescue
git -C C:\temp\rescue fetch origin "refs/respaldo/heads/main/0123456789ab:refs/heads/rescue"
git -C C:\temp\rescue switch rescue
```

To list everything that is kept: `git bundle list-heads Hello-World.bundle`.

Limits: it cannot keep what appears and disappears on the server between two runs, or what was lost before the first backup with this version. There is one mirror and one bundle, so if both are damaged the kept history is lost; use `-Snapshot` or a copy on another disk for critical repositories.

Older versions of this script do not know about the kept history. Once a folder has been updated, they refuse to run on it (versions from before the multi-platform support do not check, so do not use them on the same folder).

**Removing something on purpose** (for example, a leaked password): kept history also keeps it. Delete each kept reference that contains the commit, set the bundle aside, clean the mirror and run the backup again:

```powershell
$m = "D:\GitHub-Backups\Hello-World-git-mirror.git"
git -C $m for-each-ref --contains <commit> refs/respaldo
git -C $m update-ref -d <kept reference>
Rename-Item "D:\GitHub-Backups\Hello-World\Hello-World.bundle" "Hello-World.bundle.purge"
git -C $m gc --prune=now
# Run the backup and -VerifyOnly; then delete Hello-World.bundle.purge
```

### Keep every copy: new time-stamped folder

```powershell
.\Backup-GitHub.ps1 -Repository "https://github.com/octocat/Hello-World" -Snapshot
```

`-Snapshot` creates a new folder named `DDMMYYYYHHMMSSmmm` (day, month, year, hours, minutes, seconds and milliseconds, for example `26122026144308111`) inside `-Destination` and puts the whole backup there, including a new Git mirror and bundle. Earlier copies are never touched. It is not needed to survive a force push (see above); use it when you want fully independent copies. Each snapshot downloads everything again and uses its own disk space. With `-RepositoryList`, the whole list goes into the same snapshot folder. To verify a snapshot, pass its folder as `-Destination` with `-VerifyOnly`.

### Fast download (GitHub)

```powershell
.\Backup-GitHub.ps1 -Repository "https://github.com/octocat/Hello-World" -FastDownload -ParallelDownloads 8
```

`-FastDownload` (**Descarga rápida** in the graphical interface) downloads several release files at the same time: 4, or the number set with `-ParallelDownloads`, from 2 to 16. It is off by default and only applies to GitHub: on other platforms the files are still downloaded one at a time. A higher number helps until your connection is full; after that it only splits the same speed among more files.

Each file goes to its own `.partial` and passes the same checks as in the normal mode before it takes its final name. A file that fails is left for the normal mode, one at a time and with its retries. If the server limits the requests or stops responding, the rest of the backup continues that way too.

It helps most with many small files: a single large file is not split. It does not use more API requests, but it uses them sooner. The Git mirror and the bundle take the same time.

### Download order

```powershell
.\Backup-GitHub.ps1 -RepositoryList "D:\Lists\repos.txt" -NewestFirst -GitFirst
```

By default a list runs in its own order, and each repository downloads its releases from the oldest to the newest and then its Git history. Two independent options save first what matters most, in case the backup is interrupted or a repository disappears while it runs.

`-NewestFirst` (**Empezar por lo más reciente** in the graphical interface) starts with what was published last:

- The list starts with the repository that has the newest release or commit, whichever is later. Repositories that cannot be checked go last.
- Each repository starts with its newest release.

`-GitFirst` (**Guardar Git antes que los releases**) saves the Git mirror and the bundle before the releases. Commits made after the last release exist only in Git.

Only the order changes: folders, files and manifest are the same, and both options can be turned on or off between runs of the same backup. For `-NewestFirst`, dates are checked before starting and cost one API request per repository. In the graphical interface, **Elegir qué bajar antes de empezar** already has them, so they are not requested again, and its window shows the resulting order.

### Run from cmd or a shortcut

`Backup-GitHub.cmd` runs the script with the same parameters, without opening the `.ps1` file:

```text
Backup-GitHub.cmd -RepositoryList "D:\Lists\repos.txt" -Snapshot
```

### Back up using owner and repository name (GitHub)

```powershell
.\Backup-GitHub.ps1 -Owner "octocat" -Repo "Hello-World"
```

### Choose a destination

```powershell
.\Backup-GitHub.ps1 -Repository "https://github.com/octocat/Hello-World" -Destination "E:\GitHub-Backups"
```

### Skip the Git mirror

```powershell
.\Backup-GitHub.ps1 -Repository "https://github.com/octocat/Hello-World" -SkipGitMirror
```

`-SkipGitMirror` also skips the Git bundle, because the bundle is built from the freshly updated mirror. An existing bundle is kept.

### Configure retry behavior

```powershell
.\Backup-GitHub.ps1 -Repository "https://github.com/octocat/Hello-World" -RetryCount 7 -RetryDelaySeconds 5
```

The retry delay grows exponentially and honors the platform's `Retry-After` / rate-limit reset headers when available. If the hourly limit runs out, the log and the window say until what time the backup waits, and then it continues on its own.

### Verify an existing backup

```powershell
.\Backup-GitHub.ps1 -Owner "octocat" -Repo "Hello-World" -Destination "D:\GitHub-Backups" -VerifyOnly
```

`-VerifyOnly` checks the files against `SHA256-MANIFEST.csv` without downloading anything or contacting the platform. Exit code `0` means all listed files passed; exit code `2` means the manifest is missing or one or more files failed verification.

When the backup contains a Git bundle, `-VerifyOnly` also runs `git bundle verify`, restores the bundle into a temporary repository and checks it with `git fsck` (requires Git; if the backup has a bundle and Git is not installed, verification fails with exit code `2`). `git bundle verify` alone only checks the bundle header and references, not the packed data.

Verification never writes to the backup folder, so it also works on read-only media. Its log goes to `logs\verify_YYYYMMDD_HHMMSS_<repo>.log` next to the scripts (or to `%LOCALAPPDATA%\GitHub-Release-Backup\logs`), and the test restore uses the Windows temporary folder. If there is not enough space there, the restore is skipped with a warning and the bundle is checked by its SHA256; set the `TEMP` variable to another drive to run it.

### Compare an existing backup with the server

```powershell
.\Backup-GitHub.ps1 -Repository "https://github.com/octocat/Hello-World" -Compare
```

`-Compare` (**Comparar con el servidor** in the graphical interface) checks what is published now against what is already downloaded, file by file for every release, and every branch and tag. It downloads nothing and never writes to the backup folder; its log goes next to the scripts, like the one of `-VerifyOnly`. It uses about two API requests per repository.

Each item is reported as equal, `DISTINTO` (changed on the server), `FALTA` (published, but not in the backup), `DAÑADO` (the local file changed or disappeared since it was downloaded) or `SOLO EN TU BACKUP` (no longer published). The exit code is `0` if the backup has everything that is published, `2` if there are differences and `1` if the comparison could not be completed. Items that exist only in the backup do not count as a difference.

What can be compared depends on what the platform publishes, and the log says which one was used for each file:

- SHA256, when GitHub publishes it: an exact comparison.
- Size and asset ID otherwise. GitLab does not report the size.
- Generated source archives have no published data at all: they are only checked against the manifest.

Use `-VerifyOnly` to check the backup without a connection, including the test restore of the Git bundle.

### Compare two folders

```powershell
.\Compare-Folders.ps1 -FolderA "D:\GitHub-Backups\Hello-World" -FolderB "E:\Copy\Hello-World"
```

From cmd: `Compare-Folders.cmd "D:\GitHub-Backups\Hello-World" "E:\Copy\Hello-World"`. In the window: **Comparar carpetas...** It needs no connection: use it for two copies of your own, such as the PC and the NAS, or two time-stamped copies. To check a backup against what is published now, see [Compare an existing backup with the server](#compare-an-existing-backup-with-the-server).

It works with any two folders, not only backups. Every file in both folders, including subfolders and hidden files, is read and compared by SHA256; dates are shown but do not count. It only reads: nothing is written, moved or deleted in either folder.

In backups made by `Backup-GitHub.ps1`, each kind of file is judged on its own, because not all of them should be equal:

| Kind | What is expected |
|---|---|
| Release assets | The author publishes them once, so the hash should never change. **Any different hash is reported as an alert.** |
| Source code ZIP/TAR.GZ | The platform generates them on each download, so the bytes can change while the code is the same. The files inside are compared. |
| Git bundle and mirror | Git can pack the same history into different bytes. Branches, tags and commits are compared, and both copies are checked for damage. The mirror check needs Git. |
| Release data | `release-info.json` and `releases-index.json`, ignoring the download counter. |
| Other files | Everything else, by hash. |
| Backup records | Logs, reports, manifests, the history note and leftovers of interrupted runs. Each run writes its own, so they are listed but never counted. |

For every file that changed, the report says:

- **Which copy changed.** Each backup records the hash of what it downloaded and the hash published by the platform. With that, the report tells apart a file altered or damaged on disk after the backup from a file that was replaced on the site between both backups.
- **What changed.** Line by line for text; files added, removed and changed inside ZIP and TAR.GZ files (also line by line for small text files); first different byte and amount of changes for other binaries.
- **How the history changed.** New commits, rewritten branches (force push) and moved tags. If one copy went through a force push, the report shows where it keeps the previous version, and warns when deleting that copy would lose it. For source archives, the commit they were generated from.

It also warns when the last backup of either folder was interrupted, ended with errors or is still running.

Two reports are saved next to the scripts, in `logs\` (or in `%LOCALAPPDATA%\GitHub-Release-Backup\logs`), never inside the compared folders:

- `carpetas_YYYYMMDD_HHMMSS_mmm.html`: opens in the browser, with every file and the size, date and SHA256 in both folders. It can be searched and filtered. **Abrir informe** opens it from the window.
- `carpetas_YYYYMMDD_HHMMSS_mmm.csv`: the same list for Excel, without the line-by-line detail.

Exit code `0` means same content, `2` means there is something to review, and `1` means an error or that something could not be read. Links to other folders are not followed and empty folders are not compared. TAR.BZ2 files cannot be opened, so they are compared only by hash.

### Restore a repository from the bundle

```powershell
git clone "D:\GitHub-Backups\Hello-World\Hello-World.bundle" "D:\Restore\Hello-World"
```

The bundle is a single file with every branch and tag, so the repository can be rebuilt without GitHub. Use `git clone --mirror` instead to restore all references exactly as they were backed up.

## Backup layout

```text
GitHub-Backups/
└── Hello-World/
    ├── releases/
    │   └── 2026-01-01_v1.0.0/
    │       ├── assets/
    │       ├── source-code.zip
    │       ├── source-code.tar.gz
    │       └── release-info.json
    ├── logs/
    │   └── backup_YYYYMMDD_HHMMSS.log
    ├── metadata/
    │   ├── backup-report.json
    │   └── git-bundle-report.json
    ├── Hello-World.bundle
    ├── releases-index.json
    └── SHA256-MANIFEST.csv
```

The Git mirror is stored alongside the repository backup as `Hello-World-git-mirror.git`.

The backup folder is named after the repository (the project, for GitLab). Two repositories with the same name on different owners or platforms would share a folder, so give each one its own `-Destination`.

## Integrity and recovery notes

- GitHub's REST API may provide a `sha256:` digest for release assets. When present, the script compares the downloaded file with that digest before accepting it.
- GitHub does not provide the same remote digest for generated source ZIP/TAR.GZ archives. Their local SHA256 is recorded in the manifest and used to validate subsequent local copies.
- The manifest distinguishes platform-verified asset hashes from local-only hashes, and records the tag, release ID, asset ID, published name and URL of each file.
- GitLab release links can point to any website and GitLab does not report their size; they are downloaded as published, without size or remote digest validation.
- Downloads are written to `.partial` files. A failed or interrupted transfer is not promoted to the final filename. Run the script again to retry failed items; already completed and verified files are retained.
- Progress is saved file by file in `metadata/checkpoint.jsonl` while a backup runs, and removed when the manifest is written. After an interruption, files that were already validated are not downloaded again, even if the platform does not publish their hash. To resume an interrupted `-Snapshot`, pass its folder as `-Destination` without `-Snapshot`.
- Only one backup at a time can use a folder; a second one stops with an error. Free disk space is checked before each download and before the bundle is created. A connection that stays silent for 5 minutes is cut and retried.
- Every log ends with a `FIN.` line: exit code, reason, last item and duration. If the process was killed, the next run adds that line to the old log.
- `PROBAR.cmd` runs every test with a double click and writes `RESULTADO.txt`: interrupted downloads and API requests (without internet), a real repository downloaded in one go and in pieces with every SHA256 compared, a force push on a local repository, folder comparisons, and the graphical interface driving itself. It only uses a temporary folder.
- Recovery is file-level, not byte-range resume: an interrupted `.partial` download is restarted on the next run.
- `-VerifyOnly` verifies the local backup against its saved manifest. It does not prove that a source archive still matches a remote tag that may have moved.
- The Git bundle is created from the mirror with `git bundle create --all`, then checked with `git bundle verify`, restored into a temporary repository and compared reference by reference. Only then does it replace the previous bundle; if any step fails, the previous bundle is kept and the failure is recorded in the report.
- The bundle's SHA256 is recorded in `SHA256-MANIFEST.csv` and in `metadata/git-bundle-report.json`.
- A repository without Git history is reported as `SKIPPED_EMPTY` and is not treated as an error. A failed bundle step is reported as `FAILED` in `git-bundle-report.json` and counts as a backup error.
- If a bundle recorded in the manifest goes missing, the next backup reports it as an error and `-VerifyOnly` keeps flagging it.
- The bundle includes every reference of the mirror, including pull/merge request heads (`refs/pull/*` on GitHub and Gitea, `refs/merge-requests/*` on GitLab).
- The test restore during a backup creates a temporary repository next to the bundle, so the backup drive needs free space roughly equal to the bundle size. `-VerifyOnly` uses the Windows temporary folder instead.
- SHA256 detects accidental changes or corruption; it is not a publisher signature and does not prove that software is trustworthy.

## Roadmap

- [x] Download retry and recovery for completed files.
- [x] Compare release assets with GitHub-provided SHA256 digests when available.
- [x] Local backup verification mode.
- [x] Detailed execution logs and JSON reports.
- [x] Git bundle generation and verification.
- [x] GitLab, Codeberg and Gitea/Forgejo support, with automatic platform detection.
- [x] Generic Git repositories from any server (Git mirror and bundle).
- [ ] Private repository support using access tokens.
- [ ] Git LFS and Wiki backup.
- [x] Bulk backup of multiple repositories from TXT or CSV lists, with a global report.
- [x] Optional time-stamped copies that keep earlier backups untouched.
- [x] Rewritten or deleted branches and tags are kept, with a notice.
- [x] Latest release and last commit of each repository before downloading, to choose which ones.
- [x] Comparison of an existing backup with the server.
- [x] Parallel download of GitHub release files.
- [x] Newest repositories and releases first, and Git before releases (optional).
- [x] Comparison of two folders by content and SHA256.
- [ ] Optional GitHub Actions integration.

## License

MIT License.
