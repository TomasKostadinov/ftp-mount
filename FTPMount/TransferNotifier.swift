import Foundation
import UserNotifications

@MainActor
final class TransferNotifier: NSObject, @preconcurrency UNUserNotificationCenterDelegate {
    static let shared = TransferNotifier()

    private let center = UNUserNotificationCenter.current()
    private var prepared = false

    private override init() { super.init() }

    func prepare() {
        guard !prepared else { return }
        prepared = true
        center.delegate = self
        Task { _ = try? await center.requestAuthorization(options: [.alert, .sound]) }
    }

    func transferFailed(_ record: TransferRecord, serverName: String) {
        let content = UNMutableNotificationContent()
        content.title = "Transfer failed"
        content.subtitle = serverName
        content.body = "\(record.operation.title) failed for \(displayName(for: record)). \(record.errorMessage ?? "Open FTP Mount for details.")"
        content.sound = .default
        deliver(content, record: record, suffix: "failed")
    }

    func transferRecovered(_ record: TransferRecord, serverName: String) {
        let retries = max(1, record.attempt - 1)
        let content = UNMutableNotificationContent()
        content.title = "Transfer recovered"
        content.subtitle = serverName
        content.body = "\(record.operation.title) succeeded for \(displayName(for: record)) after \(retries) retr\(retries == 1 ? "y" : "ies")."
        content.sound = .default
        deliver(content, record: record, suffix: "recovered")
    }

    func userNotificationCenter(_ center: UNUserNotificationCenter,
                                willPresent notification: UNNotification,
                                withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
        completionHandler([.banner, .sound])
    }

    private func displayName(for record: TransferRecord) -> String {
        let target = record.destination ?? record.path
        let name = URL(fileURLWithPath: target).lastPathComponent
        return name.isEmpty ? target : name
    }

    private func deliver(_ content: UNMutableNotificationContent, record: TransferRecord, suffix: String) {
        content.threadIdentifier = record.connectionID.uuidString
        let request = UNNotificationRequest(identifier: "\(record.id.uuidString)-\(suffix)",
                                            content: content, trigger: nil)
        Task { try? await center.add(request) }
    }
}
