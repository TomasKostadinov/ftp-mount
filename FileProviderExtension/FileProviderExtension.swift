import FileProvider
import UniformTypeIdentifiers

final class FileProviderExtension: NSObject, NSFileProviderReplicatedExtension {
    private let domain: NSFileProviderDomain
    private let backend: ProviderBackend?
    private let setupError: Error?
    private let readOnly: Bool
    private var refreshTask: Task<Void, Never>?

    required init(domain: NSFileProviderDomain) {
        self.domain = domain
        do {
            guard let id = UUID(uuidString: domain.identifier.rawValue) else { throw ProviderError.noSuchItem }
            let connection = try ProviderShared.configuration(id)
            FTPCommandLogStore.shared.configurePersistence(root: try ProviderShared.root())
            let loadedBackend = try ProviderBackend(connection: connection,
                remote: RemoteClient(connection: connection, password: ProviderShared.password(id)),
                stateURL: ProviderShared.directory(id).appendingPathComponent("metadata.json"), event: { ProviderShared.record($0) })
            backend = loadedBackend
            readOnly = connection.readOnly
            setupError = nil
            super.init()
            refreshTask = Task { [weak self] in
                while !Task.isCancelled {
                    do { try await Task.sleep(for: .seconds(max(5, connection.refreshInterval))) }
                    catch { return }
                    guard let self else { return }
                    try? await NSFileProviderManager(for: self.domain)?.signalEnumerator(for: .workingSet)
                }
            }
        } catch {
            backend = nil; readOnly = true; setupError = error
            super.init()
        }
    }

    func invalidate() {
        refreshTask?.cancel()
        if let backend { Task { await backend.close() } }
    }

    private func requireBackend() throws -> ProviderBackend {
        guard let backend else { throw setupError ?? ProviderError.noSuchItem }
        return backend
    }

    func item(for identifier: NSFileProviderItemIdentifier, request: NSFileProviderRequest,
              completionHandler: @escaping (NSFileProviderItem?, Error?) -> Void) -> Progress {
        operation {
            do { completionHandler(ProviderItemAdapter(try await self.requireBackend().item(ProviderItemAdapter.key(identifier)), readOnly: self.readOnly), nil) }
            catch { completionHandler(nil, providerError(error)) }
        }
    }

    func fetchContents(for itemIdentifier: NSFileProviderItemIdentifier, version requestedVersion: NSFileProviderItemVersion?,
                       request: NSFileProviderRequest,
                       completionHandler: @escaping (URL?, NSFileProviderItem?, Error?) -> Void) -> Progress {
        operation {
            var temporary: URL?
            do {
                guard let manager = NSFileProviderManager(for: self.domain) else { throw ProviderError.noSuchItem }
                let url = try manager.temporaryDirectoryURL().appendingPathComponent(UUID().uuidString)
                temporary = url
                let value = try await self.requireBackend().fetch(ProviderItemAdapter.key(itemIdentifier), version: requestedVersion?.contentVersion, to: url)
                completionHandler(url, ProviderItemAdapter(value, readOnly: self.readOnly), nil)
            } catch {
                if let temporary { try? FileManager.default.removeItem(at: temporary) }
                completionHandler(nil, nil, providerError(error))
            }
        }
    }

    func createItem(basedOn itemTemplate: NSFileProviderItem, fields: NSFileProviderItemFields, contents url: URL?,
                    options: NSFileProviderCreateItemOptions, request: NSFileProviderRequest,
                    completionHandler: @escaping (NSFileProviderItem?, NSFileProviderItemFields, Bool, Error?) -> Void) -> Progress {
        operation {
            do {
                let directory = itemTemplate.contentType == .folder
                guard directory || itemTemplate.contentType != .symbolicLink else { throw ProviderError.unsupported }
                let value = try await self.requireBackend().create(parentID: ProviderItemAdapter.key(itemTemplate.parentItemIdentifier),
                    name: itemTemplate.filename, directory: directory, contents: url,
                    requestID: itemTemplate.itemIdentifier.rawValue, mayAlreadyExist: options.contains(.mayAlreadyExist))
                completionHandler(ProviderItemAdapter(value, readOnly: self.readOnly), [], false, nil)
                self.signalChanges()
            } catch { completionHandler(nil, [], false, providerError(error)) }
        }
    }

    func modifyItem(_ item: NSFileProviderItem, baseVersion version: NSFileProviderItemVersion,
                    changedFields: NSFileProviderItemFields, contents newContents: URL?,
                    options: NSFileProviderModifyItemOptions, request: NSFileProviderRequest,
                    completionHandler: @escaping (NSFileProviderItem?, NSFileProviderItemFields, Bool, Error?) -> Void) -> Progress {
        operation {
            do {
                if changedFields.contains(.contents) && newContents == nil { throw ProviderError.unsupported }
                let value = try await self.requireBackend().modify(ProviderItemAdapter.key(item.itemIdentifier), baseVersion: version.contentVersion,
                    parentID: changedFields.contains(.parentItemIdentifier) ? ProviderItemAdapter.key(item.parentItemIdentifier) : nil,
                    name: changedFields.contains(.filename) ? item.filename : nil,
                    contents: changedFields.contains(.contents) ? newContents : nil)
                completionHandler(ProviderItemAdapter(value, readOnly: self.readOnly), [], false, nil)
                self.signalChanges()
            } catch { completionHandler(nil, [], false, providerError(error)) }
        }
    }

    func deleteItem(identifier: NSFileProviderItemIdentifier, baseVersion version: NSFileProviderItemVersion,
                    options: NSFileProviderDeleteItemOptions, request: NSFileProviderRequest,
                    completionHandler: @escaping (Error?) -> Void) -> Progress {
        operation {
            do {
                try await self.requireBackend().delete(ProviderItemAdapter.key(identifier), baseVersion: version.contentVersion,
                                                       recursive: options.contains(.recursive))
                completionHandler(nil)
                self.signalChanges()
            } catch { completionHandler(providerError(error)) }
        }
    }

    func enumerator(for containerItemIdentifier: NSFileProviderItemIdentifier, request: NSFileProviderRequest) throws -> NSFileProviderEnumerator {
        guard containerItemIdentifier != .trashContainer else { throw CocoaError(.featureUnsupported) }
        return ProviderEnumerator(identifier: containerItemIdentifier, backend: try requireBackend(), readOnly: readOnly)
    }

    private func signalChanges() { NSFileProviderManager(for: domain)?.signalEnumerator(for: .workingSet) { _ in } }

    private func operation(_ body: @escaping () async -> Void) -> Progress {
        let progress = Progress(totalUnitCount: 1)
        let task = Task { await body(); progress.completedUnitCount = 1 }
        progress.cancellationHandler = { task.cancel() }
        return progress
    }
}
