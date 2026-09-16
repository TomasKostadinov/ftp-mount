/*
See the LICENSE.txt file for this sample’s licensing information.

Abstract:
The app's top-level SwiftUI body.
*/

import AppKit
import SwiftUI

@MainActor
final class FTPMountAppDelegate: NSObject, NSApplicationDelegate {
    weak var mountController: MountController?
    private var terminationInProgress = false

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard let mountController, mountController.hasActiveMounts else { return .terminateNow }
        guard !terminationInProgress else { return .terminateLater }
        terminationInProgress = true
        Task {
            await mountController.unmountAll()
            sender.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }
}

@main
struct FTPMountApp: App {
    @NSApplicationDelegateAdaptor(FTPMountAppDelegate.self) private var appDelegate
    @StateObject private var store = ConnectionStore()
    @StateObject private var mounts = MountController()

    var body: some Scene {
        WindowGroup {
            ContentView()
                .environmentObject(store)
                .environmentObject(mounts)
                .task {
                    appDelegate.mountController = mounts
                    TransferNotifier.shared.prepare()
                }
        }
        .defaultSize(width: 960, height: 620)

        Settings {
            VStack(alignment: .leading, spacing: 12) {
                Text("FTP Mount").font(.title2.bold())
                Text("Connections are stored locally. Passwords are protected by macOS Keychain.")
                    .foregroundStyle(.secondary)
            }
            .padding(24)
            .frame(width: 460)
        }
    }
}
