# FTP Mount

Browse FTP, FTPS, and SFTP servers in Finder on Apple Silicon Macs running macOS 27 or later. FTP Mount lists folders on demand and downloads file contents when you open or preview them.

[Download FTP Mount](https://github.com/TomasKostadinov/ftp-mount/releases/latest)

## Getting started

1. Download the ZIP from Releases, unzip it, and move **FTPMount.app** to **Applications**.
2. Open FTP Mount and choose **Add Server** or import a FileZilla Site Manager XML file.
3. Enter your connection details, then choose **Test & Save**.
4. Choose **Connect** and open the server from Finder’s **Locations** sidebar.

FTP Mount supports uploads, downloads, renames, moves, and deletions from Finder. Open **Transfers** to review file operations and expand their attempt details. Open **Logs** to filter FTP, FTPS, and SFTP commands by type or result and inspect requests, replies, and directory listings. Connection passwords are stored in macOS Keychain. Use SFTP or FTPS when your server supports it.

## Screenshots

Screenshots use fictional servers and sample files.

![FTP Mount 1.1 toolbar and the Overview tab for the fictional Studio Archive server](docs/screenshots/overview.png)

![FTP Mount 1.1 Transfers tab showing a sample download, upload, and move](docs/screenshots/transfers.png)

## How Finder access works

FTP Mount uses Apple’s File Provider to list folders on demand. Finder caches files while the server is connected. Use **Eject from Finder** in the toolbar to remove the location and clear the mount cache. The saved connection stays available and starts fresh when you connect again. If macOS recovers unsynced local edits, FTP Mount shows where to find them. Closing the management app leaves Finder locations connected.

## Development

Build with Xcode and the macOS 27 SDK. Source builds that connect to Finder need matching signing profiles for the app and its File Provider extension.

1. Copy [`Configuration/Signing.xcconfig.example`](Configuration/Signing.xcconfig.example) to `Configuration/Signing.xcconfig` and set your Apple Developer team.
2. Open `FTPMount.xcodeproj` and build the **FTPMount** scheme, or run `scripts/build.sh`.
3. See [Testing](TESTING.md) for the Docker servers, protocol checks, and large-file and folder tests.

## Releases

Run `scripts/release-version.sh` to print the release identifier for the current commit. GitHub titles, tags, and ZIP names use the UTC date and short Git commit, such as `2026.12.29-a1b2c3d`. The app and its extension use the numeric date as their bundle version and the Git commit count as their build number.

On an Apple Silicon Mac with Xcode signed into the Apple Developer team and `Configuration/Signing.xcconfig` configured, commit the source and run `scripts/release.sh`. The script builds that commit, submits it to Apple for notarization, and verifies the ZIP under `.context/releases/`.

Run `scripts/release.sh --publish [release-notes.md]` to additionally push the tag to `origin` and publish the verified ZIP and its SHA-256 checksum with GitHub CLI. Authenticate `gh` with write access to the repository first.

## License

[MIT](LICENSE.txt)
