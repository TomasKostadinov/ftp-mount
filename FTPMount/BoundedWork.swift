enum BoundedWork {
    static func forEach<Item: Sendable>(_ items: [Item], concurrency: Int,
                                        work: @escaping @Sendable (Item) async throws -> Void) async throws {
        try await withThrowingTaskGroup(of: Void.self) { group in
            var next = items.makeIterator()
            for _ in 0..<max(1, min(concurrency, 8)) {
                guard let item = next.next() else { break }
                group.addTask { try Task.checkCancellation(); try await work(item) }
            }
            while try await group.next() != nil {
                try Task.checkCancellation()
                if let item = next.next() {
                    group.addTask { try Task.checkCancellation(); try await work(item) }
                }
            }
        }
    }
}
