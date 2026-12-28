# FTP Mount

Browse FTP, FTPS, and SFTP servers in Finder on Apple Silicon Macs running macOS 27 or later. FTP Mount lists folders on demand and downloads file contents when you open or preview them.

[Download FTP Mount](https://github.com/TomasKostadinov/ftp-mount/releases/latest)

## Getting started

1. Download the ZIP from Releases, unzip it, and move **FTPMount.app** to **Applications**.
2. Open FTP Mount and choose **Add Server** or import a FileZilla Site Manager XML file.
3. Enter your connection details, then choose **Test & Save**.
4. Choose **Connect** and open the server from Finder’s **Locations** sidebar.

FTP Mount supports uploads, downloads, renames, moves, and deletions from Finder. Select a server to open **Overview**, **Transfers**, or **Logs** from the window toolbar. The **Logs → FTP Commands** view lets you filter FTP and FTPS commands and inspect their server replies. Connection passwords are stored in macOS Keychain. Use SFTP or FTPS when your server supports it.

## Screenshots

Screenshots use fictional servers and sample files.

![FTP Mount 1.1 toolbar and the Overview tab for the fictional Studio Archive server](docs/screenshots/overview.png)

![FTP Mount 1.1 Transfers tab showing a sample download, upload, and move](docs/screenshots/transfers.png)

## How Finder access works

FTP Mount uses Apple’s File Provider to list folders on demand. Finder manages the local file cache. The app refreshes folders you’ve already browsed, and **Disconnect** waits for pending changes before disconnecting. File Provider locations can remain available when you close the management app.

## Development

Build with Xcode and the macOS 27 SDK. Source builds that connect to Finder need matching signing profiles for the app and its File Provider extension.

1. Copy [`Configuration/Signing.xcconfig.example`](Configuration/Signing.xcconfig.example) to `Configuration/Signing.xcconfig` and set your Apple Developer team.
2. Open `FTPMount.xcodeproj` and build the **FTPMount** scheme, or run `scripts/build.sh`.
3. See [Testing](TESTING.md) for the Docker servers, protocol checks, and large-file and folder tests.

## License

[MIT](LICENSE.txt)
