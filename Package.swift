// swift-tools-version: 6.0
import PackageDescription

#if !arch(arm64)
#error("FTP Mount requires Apple Silicon.")
#endif

let package = Package(
    name: "FTPMount",
    platforms: [.macOS("27.0")],
    products: [
        .library(name: "FTPMountCore", targets: ["FTPMountCore"])
    ],
    targets: [
        .target(
            name: "FTPMountCore",
            path: "FTPMount",
            exclude: [
                "AppIcon.icon", "Assets.xcassets", "ContentView.swift", "ConnectionEditor.swift", "FTPMount.entitlements", "FTPMountApp.swift",
                "LegacyMountController.swift", "TransferNotifier.swift", "FTPCommandLogView.swift"
            ],
            sources: [
                "BoundedWork.swift",
                "CommandLogLayout.swift",
                "ConnectionStore.swift",
                "FTPClient.swift",
                "FTPCommandLog.swift",
                "ProviderBackend.swift",
                "ProviderShared.swift",
                "ProviderDomainManager.swift",
                "MountController.swift",
                "FTPConnection.swift",
                "FTPSyncEngine.swift",
                "FileZillaImporter.swift",
                "KeychainStore.swift",
                "ProcessRunner.swift",
                "RemoteClient.swift",
                "RemoteTreeIndexer.swift",
                "ServerToolbarLayout.swift",
                "TransferHistoryStore.swift",
                "TransferNotificationDecision.swift",
                "TransferRecord.swift"
            ],
            linkerSettings: [.linkedFramework("Security")]
        ),
        .testTarget(
            name: "FTPMountCoreTests",
            dependencies: ["FTPMountCore"],
            path: "Tests/FTPMountCoreTests"
        )
    ]
)
