# GitHub Release Backup

**Preserve GitHub releases before they disappear.**

A PowerShell utility to back up GitHub releases, downloadable assets, source archives, release metadata, and Git history.

## Features

- Discovers all releases through the GitHub REST API, including paginated results.
- Downloads release assets and GitHub-generated source ZIP/TAR.GZ archives.
- Stores release metadata as JSON.
- Creates or updates a Git mirror (optional; requires Git).
- Packs the full Git history (branches and tags) into a portable `.bundle`, verified with `git bundle verify` and a test restore before it replaces the previous one.
- Retries transient API and download failures with exponential backoff.
- Downloads to temporary `.partial` files and promotes them only after validation.
- Preserves completed, verified files when a backup is run again.
- Compares release assets against GitHub's SHA256 digest when GitHub provides one.
- Generates a SHA256 manifest and a JSON execution report.
- Provides a local verification mode to detect missing or modified backup files.

## Requirements

- Windows 10 or Windows 11.
- Windows PowerShell 5.1 or PowerShell 7+.
- Internet connection.
- Git for Windows (optional; required for the Git mirror and the Git bundle).
- `New-GitBundle.ps1` in the same folder as `Backup-GitHub.ps1`.

Public repositories can be backed up without a GitHub account or token. GitHub API rate limits still apply.

## Graphical interface

Double-click `Backup-GitHub-GUI.cmd` (or run `Backup-GitHub-GUI.ps1`) to open a window where you can:

- Enter a repository as a GitHub URL or `owner/repo`.
- Choose the destination folder.
- Set the Git mirror/bundle and retry options.
- Run a backup or verify an existing one, and follow the live output.
- Cancel a running backup and open the backup folder.

The interface runs `Backup-GitHub.ps1` in a separate PowerShell process, so it does exactly what the command line does and the window stays responsive. Keep all `.ps1` and `.cmd` files in the same folder. Each run's output is also saved to `logs\gui_YYYYMMDD_HHMMSS_<mode>_<owner>_<repo>.log` next to the scripts (or in `%LOCALAPPDATA%\GitHub-Release-Backup\logs` if that folder is not writable); use **Abrir registro (.log)** to open it. The last values used are saved in `%APPDATA%\GitHub-Release-Backup\gui-settings.json`.

## Usage

### Back up a repository using its URL

```powershell
.\Backup-GitHub.ps1 -Repository "https://github.com/octocat/Hello-World"
```

### Back up using owner and repository name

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

The retry delay grows exponentially and honors GitHub's `Retry-After` / rate-limit reset headers when available.

### Verify an existing backup

```powershell
.\Backup-GitHub.ps1 -Owner "octocat" -Repo "Hello-World" -Destination "D:\GitHub-Backups" -VerifyOnly
```

`-VerifyOnly` checks the files against `SHA256-MANIFEST.csv` without downloading anything or contacting GitHub. Exit code `0` means all listed files passed; exit code `2` means the manifest is missing or one or more files failed verification.

When the backup contains a Git bundle, `-VerifyOnly` also runs `git bundle verify`, restores the bundle into a temporary repository and checks it with `git fsck` (requires Git; if the backup has a bundle and Git is not installed, verification fails with exit code `2`). `git bundle verify` alone only checks the bundle header and references, not the packed data.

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

## Integrity and recovery notes

- GitHub's REST API may provide a `sha256:` digest for release assets. When present, the script compares the downloaded file with that digest before accepting it.
- GitHub does not provide the same remote digest for generated source ZIP/TAR.GZ archives. Their local SHA256 is recorded in the manifest and used to validate subsequent local copies.
- The manifest distinguishes GitHub-verified asset hashes from local-only hashes.
- Downloads are written to `.partial` files. A failed or interrupted transfer is not promoted to the final filename. Run the script again to retry failed items; already completed and verified files are retained.
- Recovery is file-level, not byte-range resume: an interrupted `.partial` download is restarted on the next run.
- `-VerifyOnly` verifies the local backup against its saved manifest. It does not prove that a source archive still matches a remote tag that may have moved.
- The Git bundle is created from the mirror with `git bundle create --all`, then checked with `git bundle verify`, restored into a temporary repository and compared reference by reference. Only then does it replace the previous bundle; if any step fails, the previous bundle is kept and the failure is recorded in the report.
- The bundle's SHA256 is recorded in `SHA256-MANIFEST.csv` and in `metadata/git-bundle-report.json`.
- A repository without Git history is reported as `SKIPPED_EMPTY` and is not treated as an error. A failed bundle step is reported as `FAILED` in `git-bundle-report.json` and counts as a backup error.
- If a bundle recorded in the manifest goes missing, the next backup reports it as an error and `-VerifyOnly` keeps flagging it.
- The bundle includes every reference of the GitHub mirror, including `refs/pull/*` (pull request heads).
- The test restore and `-VerifyOnly` create a temporary repository next to the bundle, so the backup drive needs free space roughly equal to the bundle size.
- SHA256 detects accidental changes or corruption; it is not a publisher signature and does not prove that software is trustworthy.

## Roadmap

- [x] Download retry and recovery for completed files.
- [x] Compare release assets with GitHub-provided SHA256 digests when available.
- [x] Local backup verification mode.
- [x] Detailed execution logs and JSON reports.
- [x] Git bundle generation and verification.
- [ ] Private repository support using GitHub Personal Access Tokens.
- [ ] Git LFS and Wiki backup.
- [ ] Bulk backup of multiple repositories.
- [ ] Optional GitHub Actions integration.

## License

MIT License.
