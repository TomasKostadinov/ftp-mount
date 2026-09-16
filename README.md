# FTP Mount for macOS

FTP Mount is a native macOS app that presents FTP, FTPS, and SFTP servers as disks in Finder. It combines a SwiftUI connection manager with a sparse APFS volume and a bidirectional write-back cache. It requires no kernel extension, system extension, or third-party filesystem driver.

## What works

- Add and manage multiple FTP, explicit-TLS FTP, implicit-FTPS, and SFTP connections.
- Store passwords in macOS Keychain (never in the connections JSON file or process arguments).
- Mount each connection as a standalone APFS drive under `/Volumes` and open it in Finder; no mount folder is selected or exposed.
- Browse folders and use normal Finder copy, paste, duplicate, rename, move, and delete operations.
- Upload local changes within about two seconds and periodically refresh changes made by other clients.
- Retry transient upload, delete, move, create-folder, and download failures three times after the initial attempt, with backoff.
- Show persistent per-server Transfers and Log views, including successful and failed files plus attempt-level errors.
- Send native macOS notifications when a transfer finally fails or succeeds after an automatic retry.
- Cancel a pending mount with **Cancel Mount** or Escape, without waiting for the connection timeout. Any attached disk is detached before the server returns to "Not mounted".
- Test every connection before saving, with configurable connection/transfer timeouts and actionable error messages.
- Import FTP, FTPS, and SFTP servers from FileZilla `sitemanager.xml` files.
- Mount read-only connections and optionally mount connections when the app opens.
- Handle Unix, IIS/DOS, and modern MLSD directory listings.

## Requirements

- Apple Silicon (arm64) and macOS 27 or newer. Intel and older macOS releases are unsupported.
- Xcode with the macOS 27 SDK recommended. The installed Xcode 26.6/macOS 26.5 SDK can compile the app but warns about the newer deployment target.
- Docker Desktop for the local development server and integration suite.

## Build and run

1. Open `FTPMount.xcodeproj` in Xcode.
2. Build and run the **FTPMount** scheme. A paid Apple Developer account is not required for a local build.
3. In FTP Mount, add a server. **Test & Save** verifies it before storing the connection, then **Mount** attaches its disk.

For an optimized, locally signed Release build:

```sh
./scripts/build.sh
./scripts/test-platform.sh
```

## Local development server

The repository includes a disposable Alpine-based server that exposes FTP, explicit FTPS, implicit FTPS, and SFTP from one shared test filesystem. Start it with:

```sh
scripts/dev-server.sh up
```

Use the local-only credentials `ftpuser` / `ftppass`. Run `scripts/dev-server.sh down` when finished. See [TESTING.md](TESTING.md) for endpoints, the coverage matrix, and the unit/integration commands.

All behavior changes follow the red-green-refactor workflow documented in [AGENTS.md](AGENTS.md).

`scripts/test-all.sh` runs the build, platform checks, unit tests, protocol/mount integration, and the large-file/tree stress suite. Run `scripts/test-unit.sh` for a short feedback cycle.

## Architecture

Each connection gets a sparse, dynamically growing APFS disk image under `~/Library/Application Support/FTPMount/Volumes`. macOS attaches that image as a real volume under `/Volumes`; the backing image is app data, not the user-facing mount point. The app translates filesystem changes to FTP operations using the system `curl` client or to SFTP operations using the system OpenSSH client. A manifest tracks server metadata so remote and local changes can be reconciled.

This split is deliberate: FTP and SFTP do not directly provide all macOS filesystem semantics. A write-back volume gives Finder and applications normal file behavior while remote updates happen as complete transfers.

## Important behavior

- The first mount downloads the complete selected remote tree. Indexing uses up to six concurrent directory listings, followed by four download workers. SFTP reuses an authenticated SSH transport and downloads up to 32 files per helper session, with per-file history. Large servers still require network time and enough local disk space; this is a complete local cache, not on-demand file streaming. The sparse image has a 1 TB logical ceiling but consumes physical space only as files are added.
- Indexing displays folder/item counts; progress and transfer history updates are coalesced to keep the UI responsive. Unchanged cached files are reused on subsequent mounts.
- Local writes are uploaded after a file's size or modification time changes. Remote changes are checked at the configured interval.
- If the same file changes locally and remotely between refreshes, the most recently reconciled side wins. This first version does not create conflict copies.
- FTP servers vary in directory-listing and timestamp support. MLSD is preferred; Unix `LIST` and IIS/DOS listings are supported as fallbacks. SFTP servers need an OpenSSH-compatible Unix-style directory listing.
- Symbolic links, hard links, resource forks, extended attributes, byte-range locking, and Unix ownership cannot be represented faithfully by FTP. Ordinary Finder file and folder workflows are supported.
- Keep the app running while a volume is mounted so changes continue syncing. On normal quit, FTP Mount flushes pending changes and unmounts its active volumes automatically; use **Unmount** before force-quitting or disconnecting from the network.

## Security

The app passes FTP credentials to `/usr/bin/curl` through standard input using curl's config format, rather than putting them in command-line arguments. SFTP passwords are supplied to `/usr/bin/sftp` through a temporary mode-0600 askpass file that is removed after the process exits; SSH-agent and private-key authentication are also supported. Connection metadata, sparse cache volumes, sync manifests, and transfer logs are stored under `~/Library/Application Support/FTPMount`; saved passwords remain in macOS Keychain.
