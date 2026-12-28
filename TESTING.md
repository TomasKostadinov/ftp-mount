# Testing

Run tests on Apple Silicon with macOS 27 or later. The unit suite uses Swift and XCTest. Integration and stress tests also need Docker and use disposable fixtures with local development credentials (`ftpuser` / `ftppass`).

## Commands

```sh
# Fast tests; Docker protocol and stress cases are excluded
scripts/test-unit.sh

# Builds the local server, exercises all protocols, runs the retained legacy
# APFS regression, and removes the containers afterward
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
| SFTP password and private key | Live authentication and full operation matrix, plus password authentication and listings in a macOS sandbox |
| On-demand browsing | Enumerating a folder lists only that folder and downloads no file contents |
| Hydration | A content request downloads exactly the requested file and validates its content version |
| Provider writes | Empty-file creation, atomic temporary-name uploads, conflict rejection, safe paths, and read-only enforcement |
| Provider metadata | Stable identifiers across restart/move, persisted metadata-only state, and change anchors |
| Provider lifecycle | Domain-backed connect, cancellation, ejection of offline locations, index cleanup, unsynced-file recovery, and locations surviving app quit |
| Legacy APFS regression | Retained sparse-image attach under `/Volumes`, write-back upload, cancellation, and detach; this is not the production connect path |
| Connection validation | Live good/bad credentials, TLS verification failure, and diagnostic mapping |
| Timeouts | Process timeout termination, prompt helper cancellation, and user-facing timeout error |
| Three retries | Exact retry count, final status, and attempt-level messages |
| Transfers and logs | Record lifecycle, cancelled transfers without retries/notifications, persistence, replacement, ordering, and retention limit |
| Command inspector | FTP replies and directory listing payloads, SFTP commands and batch results, credential redaction, and bounded output previews |
| Notifications | Failed/recovered transition detection and duplicate suppression |
| FileZilla import | FTP/FTPS/SFTP mapping, base64 passwords, remote paths, keys, and warnings |
| Legacy sync engine | Initial pull, upload, move, delete, external remote refresh, and read-only behavior |
| Credentials | Keychain write/read/delete round trip |
| Connection management | Add, update, ordering, persistence, reload, and delete |
| Compatibility and safety | Legacy JSON decoding, safe volume names, path normalization, listing safety |
| Platform | Both Info.plist and Mach-O enforce macOS 27; the executable has only an arm64 slice |
| Parallel indexing | Serial/parallel equality, six-worker bound, cancellation drainage, incomplete-tree errors, ignored system folders |
| Finder indexing | Up to six browsed folders refreshed concurrently, stable IDs on unchanged 10,000-item listings, and correct refresh during moves and deletes |
| Parallel downloads | Four-worker bound, SFTP batches of up to 32 files, full content, cached-file reuse on remount, failed batches preserving existing destinations |
| Large in-memory trees | 100,000 files in one folder; 10,000 subfolders containing 100,000 files; 512 levels of nesting |
| Large metadata | 20,000 MLSD entries with dates and sizes; 8 TiB file-size metadata without truncation |
| Live Docker stress | FTP and SFTP: 128 MiB SHA-256 round trips, rename/overwrite/delete, cancellation preserving original content and removing partials |
| Live large folders | FTP and SFTP: 10,000 files, 2,048 wide subfolders, 128 nested levels, cold sync and zero-download warm remount |
| Live File Provider large transfers | FTP and SFTP: 512 MiB create, rename, fetch with a streaming SHA-256 comparison, and delete |
| Live File Provider folder scale | FTP and SFTP: 4,096 sibling folders with selective browsing, stable IDs on restart, 128 levels browsed to a fetched leaf, and exact metadata for a sparse file larger than 5 GiB |
| File Provider recovery at scale | Failed refresh preserves 2,816 indexed items across restart, and replacing a folder with a file emits deletion records for its old descendants |
| Resource retention | 100 completed helpers release descriptors before long timeouts; 10,000 history updates coalesce into bounded persistence |
| SFTP transport reuse | 24 concurrent listings reuse the same SSH master process; explicit close tears it down |

The indexing benchmark simulates 40 ms of latency per listing. Large-file tests stream SHA-256 checks in 1 MiB chunks. The sparse file larger than 5 GiB exercises listing metadata. Allow about 2 GiB of local scratch space for the transfer tests. The stress script removes its container afterward.

Run `scripts/test-stress.sh 'DockerStressTests/test.*Provider'` to focus on the live File Provider backend tests. These drive listing and transfer methods through real protocol clients. Finder's UI and the system File Provider daemon are outside this stress suite.

macOS owns notification presentation and permission UI. Tests cover the app's notification decisions; final banner presentation is verified by the operating system after the user grants permission.

The real Finder/File Provider lifecycle additionally requires an installed, provisioned app and extension with a shared App Group. Unit tests isolate domain management and exercise the provider backend without relying on a signing identity. `FTP_UNSIGNED_BUILD=1 scripts/build.sh` verifies that both targets compile and embed correctly, but an unsigned build cannot register a live File Provider domain.
