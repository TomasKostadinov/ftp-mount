import Darwin
import Foundation
import Network

@main
@MainActor
struct MountIntegration {
    static func main() async throws {
        guard ProcessInfo.processInfo.environment["RUN_MOUNT_TESTS"] == "1" else {
            print("Mount integration skipped; set RUN_MOUNT_TESTS=1")
            return
        }

        let scratch = FileManager.default.temporaryDirectory.appendingPathComponent("FTPMountTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
        var connection = FTPConnection()
        connection.id = UUID()
        connection.name = "FTP Mount Test \(connection.id.uuidString.prefix(6))"
        connection.host = ProcessInfo.processInfo.environment["FTP_TEST_HOST"] ?? "127.0.0.1"
        connection.port = Int(ProcessInfo.processInfo.environment["FTP_TEST_PORT"] ?? "") ?? 2121
        connection.username = "ftpuser"
        connection.security = .none
        connection.connectionTimeout = 5
        connection.transferTimeout = 30
        try KeychainStore.setPassword("ftppass", for: connection.id)

        let controller = LegacyMountController(historyRootURL: scratch.appendingPathComponent("Logs"),
                                         applicationSupportURL: scratch,
                                         openInFinder: false)
        let fileName = "mount-\(connection.id.uuidString).txt"
        let client = RemoteClient(connection: connection, password: "ftppass")
        do {
            try await controller.validate(connection, password: "ftppass")
            await controller.mount(connection)
            guard case .mounted(let mountURL) = controller.state(for: connection) else {
                throw MountTestError(message: "Mount failed: \(controller.state(for: connection).label)")
            }
            guard mountURL.path.hasPrefix("/Volumes/") else {
                throw MountTestError(message: "Expected a /Volumes mount, got \(mountURL.path)")
            }
            var fs = statfs()
            guard statfs(mountURL.path, &fs) == 0 else { throw MountTestError(message: "statfs failed") }
            let fileSystemType = withUnsafePointer(to: &fs.f_fstypename) {
                $0.withMemoryRebound(to: CChar.self, capacity: 16) { String(cString: $0) }
            }
            guard fileSystemType == "apfs" else { throw MountTestError(message: "Expected APFS, got \(fileSystemType)") }

            try Data("written through mounted disk\n".utf8).write(to: mountURL.appendingPathComponent(fileName))
            try await Task.sleep(for: .seconds(4))
            let downloaded = scratch.appendingPathComponent("downloaded.txt")
            try await client.download(remotePath: "/" + fileName, to: downloaded)
            guard try String(contentsOf: downloaded, encoding: .utf8) == "written through mounted disk\n" else {
                throw MountTestError(message: "Mounted write did not reach FTP")
            }

            await controller.unmount(connection)
            guard controller.state(for: connection) == .unmounted else { throw MountTestError(message: "Unmount failed") }
            try await client.removeFile(path: "/" + fileName)

            // Accept TCP but never send an FTP greeting: cancellation must beat the 60s timeout.
            let listener = try NWListener(using: .tcp, on: .any)
            var stalledClients: [NWConnection] = []
            listener.newConnectionHandler = { client in
                Task { @MainActor in
                    stalledClients.append(client)
                    client.start(queue: .main)
                }
            }
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                listener.stateUpdateHandler = { state in
                    switch state {
                    case .ready: continuation.resume()
                    case .failed(let error): continuation.resume(throwing: error)
                    default: break
                    }
                }
                listener.start(queue: .main)
            }
            defer {
                listener.cancel()
                for client in stalledClients { client.cancel() }
            }
            for protocolKind in [RemoteProtocol.ftp, .sftp] {
                let priorClientCount = stalledClients.count
                var stalled = connection
                stalled.protocolKind = protocolKind
                stalled.verifyHostKey = false
                stalled.port = Int(listener.port!.rawValue)
                stalled.connectionTimeout = 60
                stalled.transferTimeout = 60
                let mounting = Task { await controller.mount(stalled) }
                let deadline = Date().addingTimeInterval(15)
                while stalledClients.count == priorClientCount && Date() < deadline {
                    try await Task.sleep(for: .milliseconds(50))
                }
                guard stalledClients.count > priorClientCount, controller.canCancelMount(stalled), controller.hasActiveMounts else {
                    controller.cancelMount(stalled)
                    await mounting.value
                    throw MountTestError(message: "Mount never reached the stalled connection")
                }
                // A second click must not start a competing mount or replace the cancellable task.
                await controller.mount(stalled)
                let cancelledAt = Date()
                controller.cancelMount(stalled)
                controller.cancelMount(stalled)
                await mounting.value
                guard Date().timeIntervalSince(cancelledAt) < 5,
                      controller.state(for: stalled) == .unmounted,
                      !controller.hasActiveMounts, !controller.canCancelMount(stalled) else {
                    throw MountTestError(message: "Cancellation did not finish promptly and reset mount state")
                }
                let info = try await ProcessRunner().checked("/usr/bin/hdiutil", arguments: ["info", "-plist"])
                guard !info.stdoutString.contains(connection.id.uuidString + ".sparsebundle") else {
                    throw MountTestError(message: "Cancelled mount left its disk attached")
                }
            }
            let immediate = Task {
                withUnsafeCurrentTask { $0?.cancel() }
                await controller.mount(connection)
            }
            await immediate.value
            guard controller.state(for: connection) == .unmounted, !controller.hasActiveMounts else {
                throw MountTestError(message: "Cancellation before mount started did not reset state")
            }
            await controller.mount(connection)
            guard controller.state(for: connection).isMounted else {
                throw MountTestError(message: "Could not mount again after cancellation")
            }
            await controller.unmount(connection)
        } catch {
            await controller.unmount(connection)
            try? await client.removeFile(path: "/" + fileName)
            KeychainStore.deletePassword(for: connection.id)
            throw error
        }
        KeychainStore.deletePassword(for: connection.id)
        try FileManager.default.removeItem(at: scratch)
        print("Native /Volumes APFS mount, write-back, validation, cancellation, cleanup, remount, and detach passed")
    }
}

private struct MountTestError: LocalizedError {
    let message: String
    var errorDescription: String? { message }
}
