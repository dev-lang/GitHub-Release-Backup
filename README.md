# GitHub Release Backup

**Preserve GitHub releases before they disappear.**

A PowerShell utility to back up GitHub releases, downloadable assets, source archives, release metadata, and Git history.

## Features

- Discovers all releases through the GitHub REST API, including paginated results.
- Downloads release assets and GitHub-generated source ZIP/TAR.GZ archives.
- Stores release metadata as JSON.
- Creates or updates a Git mirror (optional; requires Git).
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
- Git for Windows (optional; required for Git Mirror).

Public repositories can be backed up without a GitHub account or token. GitHub API rate limits still apply.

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
    │   └── backup-report.json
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
- SHA256 detects accidental changes or corruption; it is not a publisher signature and does not prove that software is trustworthy.

## Roadmap

- [x] Download retry and recovery for completed files.
- [x] Compare release assets with GitHub-provided SHA256 digests when available.
- [x] Local backup verification mode.
- [x] Detailed execution logs and JSON reports.
- [ ] Private repository support using GitHub Personal Access Tokens.
- [ ] Git bundle generation and verification.
- [ ] Git LFS and Wiki backup.
- [ ] Bulk backup of multiple repositories.
- [ ] Optional GitHub Actions integration.

## License

MIT License.
