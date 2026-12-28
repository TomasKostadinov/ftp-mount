import FileProvider
import UniformTypeIdentifiers

final class ProviderItemAdapter: NSObject, NSFileProviderItem {
    let value: ProviderItem
    let readOnly: Bool
    init(_ value: ProviderItem, readOnly: Bool) { self.value = value; self.readOnly = readOnly }
    var itemIdentifier: NSFileProviderItemIdentifier { Self.identifier(value.id) }
    var parentItemIdentifier: NSFileProviderItemIdentifier { Self.identifier(value.parentID) }
    var filename: String { value.name }
    var contentType: UTType { value.isDirectory ? .folder : (UTType(filenameExtension: (value.name as NSString).pathExtension) ?? .data) }
    var documentSize: NSNumber? { NSNumber(value: value.size) }
    var contentModificationDate: Date? { value.modified }
    var itemVersion: NSFileProviderItemVersion {
        NSFileProviderItemVersion(contentVersion: value.contentVersion, metadataVersion: value.metadataVersion)
    }
    var capabilities: NSFileProviderItemCapabilities {
        var result: NSFileProviderItemCapabilities = value.isDirectory ? [.allowsContentEnumerating, .allowsReading] : [.allowsReading]
        if !readOnly {
            if value.isDirectory { result.insert(.allowsAddingSubItems) } else { result.insert(.allowsWriting) }
            if value.id != ProviderItem.rootID { result.formUnion([.allowsRenaming, .allowsReparenting, .allowsDeleting]) }
        }
        return result
    }
    static func identifier(_ id: String) -> NSFileProviderItemIdentifier {
        id == ProviderItem.rootID ? .rootContainer : NSFileProviderItemIdentifier(id)
    }
    static func key(_ id: NSFileProviderItemIdentifier) -> String { id == .rootContainer ? ProviderItem.rootID : id.rawValue }
}

func providerError(_ error: Error) -> Error {
    if error is CancellationError { return CocoaError(.userCancelled) }
    if let error = error as? ProviderError {
        let code: NSFileProviderError.Code
        switch error {
        case .noSuchItem: code = .noSuchItem
        case .conflict: code = .cannotSynchronize
        case .collision: code = .filenameCollision
        case .notEmpty: code = .directoryNotEmpty
        case .invalidAnchor: code = .syncAnchorExpired
        case .readOnly: return CocoaError(.fileWriteNoPermission)
        case .invalidName: return CocoaError(.fileWriteInvalidFileName)
        case .unsupported: return CocoaError(.featureUnsupported)
        }
        return NSError(domain: NSFileProviderErrorDomain, code: code.rawValue)
    }
    if case ProcessRunnerError.nonZeroExit(_, let status, let message) = error {
        if status == 67 || message.localizedCaseInsensitiveContains("permission denied") {
            return NSError(domain: NSFileProviderErrorDomain, code: NSFileProviderError.notAuthenticated.rawValue)
        }
    }
    return NSError(domain: NSFileProviderErrorDomain, code: NSFileProviderError.serverUnreachable.rawValue,
                   userInfo: [NSUnderlyingErrorKey: error, NSLocalizedDescriptionKey: error.localizedDescription])
}
