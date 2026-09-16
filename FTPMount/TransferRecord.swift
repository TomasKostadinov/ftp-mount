import Foundation

enum TransferOperation: String, Codable, CaseIterable {
    case download
    case upload
    case createDirectory
    case delete
    case move

    var title: String {
        switch self {
        case .download: "Download"
        case .upload: "Upload"
        case .createDirectory: "Create folder"
        case .delete: "Delete"
        case .move: "Move"
        }
    }

    var symbol: String {
        switch self {
        case .download: "arrow.down.circle"
        case .upload: "arrow.up.circle"
        case .createDirectory: "folder.badge.plus"
        case .delete: "trash"
        case .move: "arrow.right.circle"
        }
    }
}

enum TransferStatus: String, Codable {
    case running
    case retrying
    case successful
    case failed
    case cancelled
}

struct TransferRecord: Codable, Identifiable, Equatable {
    let id: UUID
    let connectionID: UUID
    let operation: TransferOperation
    let path: String
    var destination: String?
    var status: TransferStatus
    var attempt: Int
    let maximumAttempts: Int
    let startedAt: Date
    var finishedAt: Date?
    var errorMessage: String?
    var messages: [String]

    init(connectionID: UUID, operation: TransferOperation, path: String, destination: String? = nil) {
        id = UUID()
        self.connectionID = connectionID
        self.operation = operation
        self.path = path
        self.destination = destination
        status = .running
        attempt = 1
        maximumAttempts = 4 // The initial attempt plus three automatic retries.
        startedAt = Date()
        messages = ["Attempt 1 started"]
    }
}
