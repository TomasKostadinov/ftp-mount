import FileProvider

final class ProviderEnumerator: NSObject, NSFileProviderEnumerator {
    private let identifier: NSFileProviderItemIdentifier
    private let backend: ProviderBackend
    private let readOnly: Bool
    private var task: Task<Void, Never>?
    private var pages: [ProviderItem] = []
    private let pageSize = 200

    init(identifier: NSFileProviderItemIdentifier, backend: ProviderBackend, readOnly: Bool) {
        self.identifier = identifier; self.backend = backend; self.readOnly = readOnly
    }
    func invalidate() { task?.cancel() }

    func enumerateItems(for observer: NSFileProviderEnumerationObserver, startingAt page: NSFileProviderPage) {
        task = Task {
            do {
                let initial = page.rawValue == NSFileProviderPage.initialPageSortedByDate as Data || page.rawValue == NSFileProviderPage.initialPageSortedByName as Data
                let offset: Int
                if initial {
                    if identifier == .workingSet { pages = await backend.workingSet() }
                    else {
                        let key = ProviderItemAdapter.key(identifier)
                        if try await backend.item(key).isDirectory { pages = try await backend.children(of: key) }
                        else { pages = [try await backend.item(key)] }
                    }
                    offset = 0
                } else {
                    guard let parsed = Int(String(decoding: page.rawValue, as: UTF8.self)), parsed >= 0, parsed <= pages.count else {
                        throw ProviderError.invalidAnchor
                    }
                    offset = parsed
                }
                try Task.checkCancellation()
                let end = min(offset + pageSize, pages.count)
                observer.didEnumerate(pages[offset..<end].map { ProviderItemAdapter($0, readOnly: readOnly) })
                observer.finishEnumerating(upTo: end < pages.count ? NSFileProviderPage(Data(String(end).utf8)) : nil)
            } catch { observer.finishEnumeratingWithError(providerError(error)) }
        }
    }

    func enumerateChanges(for observer: NSFileProviderChangeObserver, from anchor: NSFileProviderSyncAnchor) {
        task = Task {
            do {
                guard let revision = Int(String(decoding: anchor.rawValue, as: UTF8.self)) else { throw ProviderError.invalidAnchor }
                if identifier == .workingSet { try await backend.refreshWorkingSet() }
                else {
                    let key = ProviderItemAdapter.key(identifier)
                    let item = try await backend.item(key)
                    _ = try await backend.children(of: item.isDirectory ? key : item.parentID, refresh: true)
                }
                let changes = try await backend.changes(since: revision)
                observer.didUpdate(changes.updated.filter {
                    identifier == .workingSet || $0.parentID == ProviderItemAdapter.key(identifier) || $0.id == ProviderItemAdapter.key(identifier)
                }.map { ProviderItemAdapter($0, readOnly: readOnly) })
                observer.didDeleteItems(withIdentifiers: changes.deleted.map(ProviderItemAdapter.identifier))
                observer.finishEnumeratingChanges(upTo: NSFileProviderSyncAnchor(Data(String(changes.anchor).utf8)), moreComing: false)
            } catch { observer.finishEnumeratingWithError(providerError(error)) }
        }
    }

    func currentSyncAnchor(completionHandler: @escaping (NSFileProviderSyncAnchor?) -> Void) {
        Task { completionHandler(NSFileProviderSyncAnchor(Data(String(await backend.anchor).utf8))) }
    }
}
