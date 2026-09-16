enum TransferNotificationEvent: Equatable {
    case failed
    case recovered
}

enum TransferNotificationDecision {
    static func event(previous: TransferRecord?, current: TransferRecord) -> TransferNotificationEvent? {
        if current.status == .failed, previous?.status != .failed {
            return .failed
        }
        if current.status == .successful, current.attempt > 1, previous?.status != .successful {
            return .recovered
        }
        return nil
    }
}
