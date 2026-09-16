# Testing FTP Mount

The repository has a fast Swift/XCTest suite and a Docker-backed integration suite. Docker tests use disposable in-memory server data and fixed local-only development credentials (`ftpuser` / `ftppass`).

## Commands

```sh
# Fast tests; Docker protocol and stress cases are excluded
scripts/test-unit.sh

# Builds the local server, exercises all protocols, tests a real /Volumes mount,
# and removes the containers afterward
scripts/test-integration.sh

# Large live FTP/SFTP files and trees (several minutes, temporary disk space required)
scripts/test-stress.sh

# Apple Silicon/macOS 27 Release build, platform checks, and every suite above
scripts/test-all.sh
```

To keep the development server running for manual testing:

```sh
scripts/dev-server.sh up
scripts/dev-server.sh status
scripts/dev-server.sh logs
scripts/dev-server.sh down
```

## Local endpoints

| Protocol | Host and port | Remote path | TLS verification |
|---|---|---|---|
| FTP | `127.0.0.1:2121` | `/` | N/A |
| Explicit FTPS | `127.0.0.1:2121` | `/` | Disable for the self-signed dev certificate |
| Implicit FTPS | `127.0.0.1:2990` | `/` | Disable for the self-signed dev certificate |
| SFTP | `127.0.0.1:2222` | `/data` | Either setting; the key is recreated with the container |

## Automated coverage

| Feature | Coverage |
|---|---|
| FTP, explicit FTPS, implicit FTPS | Live list, upload, download, rename, delete, and folder operations |
| SFTP password and private key | Live authentication and full operation matrix |
| Finder drive | Real sparse APFS attach under `/Volumes`, write-back upload, and detach |
| Mount cancellation | Stalled FTP/SFTP connections, cancellation before launch, duplicate requests, disk cleanup, and remount |
| Connection validation | Live good/bad credentials, TLS verification failure, and diagnostic mapping |
| Timeouts | Process timeout termination, prompt helper cancellation, and user-facing timeout error |
| Three retries | Exact retry count, final status, and attempt-level messages |
| Transfers and logs | Record lifecycle, cancelled transfers without retries/notifications, persistence, replacement, ordering, and retention limit |
| Notifications | Failed/recovered transition detection and duplicate suppression |
| FileZilla import | FTP/FTPS/SFTP mapping, base64 passwords, remote paths, keys, and warnings |
| Sync | Initial pull, upload, move, delete, external remote refresh, and read-only behavior |
| Credentials | Keychain write/read/delete round trip |
| Connection management | Add, update, ordering, persistence, reload, and delete |
| Compatibility and safety | Legacy JSON decoding, safe volume names, path normalization, listing safety |
| Platform | Both Info.plist and Mach-O enforce macOS 27; the executable has only an arm64 slice |
| Parallel indexing | Serial/parallel equality, six-worker bound, cancellation drainage, incomplete-tree errors, ignored system folders |
| Parallel downloads | Four-worker bound, SFTP batches of up to 32 files, full content, cached-file reuse on remount, failed batches preserving existing destinations |
| Large in-memory trees | 100,000 files in one folder; 10,000 subfolders containing 100,000 files; 512 levels of nesting |
| Large metadata | 20,000 MLSD entries with dates and sizes; 8 TiB file-size metadata without truncation |
| Live Docker stress | FTP and SFTP: 128 MiB SHA-256 round trips, rename/overwrite/delete, cancellation preserving original content and removing partials |
| Live large folders | FTP and SFTP: 10,000 files, 2,048 wide subfolders, 128 nested levels, cold sync and zero-download warm remount |
| Resource retention | 100 completed helpers release descriptors before long timeouts; 10,000 history updates coalesce into bounded persistence |
| SFTP transport reuse | 24 concurrent listings reuse the same SSH master process; explicit close tears it down |

The synthetic indexing benchmark uses a fixed 40 ms per listing to compare serial and concurrent scheduling. It is not a promised speedup for every remote server. Large transfer tests hash files in 1 MiB chunks so test memory does not scale with file size. Stress fixtures live only in the disposable development container and temporary test directories; the stress script removes its container afterward.

macOS owns notification presentation and permission UI. Tests cover the app's notification decisions; final banner presentation is verified by the operating system after the user grants permission.
