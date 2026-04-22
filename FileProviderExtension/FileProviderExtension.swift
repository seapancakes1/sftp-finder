import FileProvider
import UniformTypeIdentifiers
import MoorCore

/// The replicated extension instance. One instance per NSFileProviderDomain,
/// which maps 1:1 to a saved ServerConnection (domain.identifier == UUID string).
final class FileProviderExtension: NSObject, NSFileProviderReplicatedExtension {
    let domain: NSFileProviderDomain
    private let setupError: Error?
    private let connection: ServerConnection?
    private let credentials: ResolvedCredentials?
    private let sftpClient: SFTPClientCitadel?
    private let rootPath: String

    required init(domain: NSFileProviderDomain) {
        self.domain = domain
        MoorLog.fileProvider.info("init(domain: \(domain.identifier.rawValue, privacy: .public))")

        // Resolve the connection + credentials from the App Group + Keychain.
        // The main app is the source of truth; we only read here.
        do {
            guard let uuid = UUID(uuidString: domain.identifier.rawValue) else {
                throw NSFileProviderError(.noSuchItem)
            }
            let store = try ConnectionStore()
            guard let connection = try store.load().first(where: { $0.id == uuid }) else {
                throw NSFileProviderError(.noSuchItem)
            }
            let vault = CredentialVault()
            let creds = try vault.resolve(for: connection)
            self.connection = connection
            self.credentials = creds
            self.rootPath = connection.defaultRemotePath.map { RemotePath.normalize($0) } ?? RemotePath.rootPath
            self.sftpClient = SFTPClientCitadel(
                host: connection.host,
                port: connection.port,
                username: connection.username,
                credentials: creds
            )
            self.setupError = nil
        } catch {
            MoorLog.fileProvider.error("Extension setup failed: \(String(describing: error), privacy: .public)")
            self.connection = nil
            self.credentials = nil
            self.sftpClient = nil
            self.rootPath = RemotePath.rootPath
            self.setupError = error
        }

        super.init()
    }

    func invalidate() {
        MoorLog.fileProvider.info("invalidate()")
        if let client = sftpClient {
            Task { await client.disconnect() }
        }
    }

    // MARK: - Required

    func item(
        for identifier: NSFileProviderItemIdentifier,
        request: NSFileProviderRequest,
        completionHandler: @escaping (NSFileProviderItem?, Error?) -> Void
    ) -> Progress {
        if let setupError { completionHandler(nil, FileProviderErrorMapper.map(setupError)); return Progress() }
        let root = rootPath
        let displayName = domain.displayName
        let client = sftpClient
        Task {
            if identifier == .rootContainer || identifier == .workingSet {
                completionHandler(MoorFileProviderItem.rootContainer(displayName: displayName), nil)
                return
            }
            guard let client else {
                completionHandler(nil, NSFileProviderError(.noSuchItem))
                return
            }
            do {
                try await client.connect()
                let path = RemotePath.path(from: identifier, rootPath: root)
                let parent = RemotePath.parent(of: path)
                // We list the parent and match — cheaper than per-file getAttributes
                // and avoids Citadel-specific stat calls from this Phase 3 cut.
                let entries = try await client.listDirectory(at: parent)
                guard let match = entries.first(where: { $0.name == RemotePath.filename(of: path) }) else {
                    completionHandler(nil, NSFileProviderError(.noSuchItem))
                    return
                }
                let parentIdentifier = parent == root
                    ? NSFileProviderItemIdentifier.rootContainer
                    : RemotePath.identifier(for: parent)
                completionHandler(MoorFileProviderItem.forRemote(match, parent: parentIdentifier), nil)
            } catch {
                completionHandler(nil, FileProviderErrorMapper.map(error))
            }
        }
        return Progress()
    }

    func fetchContents(
        for itemIdentifier: NSFileProviderItemIdentifier,
        version requestedVersion: NSFileProviderItemVersion?,
        request: NSFileProviderRequest,
        completionHandler: @escaping (URL?, NSFileProviderItem?, Error?) -> Void
    ) -> Progress {
        if let setupError { completionHandler(nil, nil, FileProviderErrorMapper.map(setupError)); return Progress() }
        let root = rootPath
        let client = sftpClient
        Task {
            guard let client else {
                completionHandler(nil, nil, NSFileProviderError(.noSuchItem))
                return
            }
            do {
                try await client.connect()
                let path = RemotePath.path(from: itemIdentifier, rootPath: root)
                let parent = RemotePath.parent(of: path)
                let entries = try await client.listDirectory(at: parent)
                guard let match = entries.first(where: { $0.name == RemotePath.filename(of: path) }) else {
                    completionHandler(nil, nil, NSFileProviderError(.noSuchItem))
                    return
                }
                let tempURL = FileManager.default.temporaryDirectory
                    .appendingPathComponent(UUID().uuidString)
                    .appendingPathExtension((path as NSString).pathExtension)
                try await client.downloadFile(at: path, to: tempURL)
                let parentIdentifier = parent == root
                    ? NSFileProviderItemIdentifier.rootContainer
                    : RemotePath.identifier(for: parent)
                completionHandler(tempURL,
                                  MoorFileProviderItem.forRemote(match, parent: parentIdentifier),
                                  nil)
            } catch {
                completionHandler(nil, nil, FileProviderErrorMapper.map(error))
            }
        }
        return Progress()
    }

    // MARK: - Create / modify / delete

    func createItem(
        basedOn itemTemplate: NSFileProviderItem,
        fields: NSFileProviderItemFields,
        contents url: URL?,
        options: NSFileProviderCreateItemOptions = [],
        request: NSFileProviderRequest,
        completionHandler: @escaping (NSFileProviderItem?, NSFileProviderItemFields, Bool, Error?) -> Void
    ) -> Progress {
        if let setupError { completionHandler(nil, [], false, FileProviderErrorMapper.map(setupError)); return Progress() }
        let root = rootPath
        let client = sftpClient
        let template = itemTemplate
        let parentID = itemTemplate.parentItemIdentifier
        let filename = itemTemplate.filename
        let isDirectory = itemTemplate.contentType == .folder
        Task {
            guard let client else {
                completionHandler(nil, [], false, NSFileProviderError(.noSuchItem))
                return
            }
            do {
                try await client.connect()
                let parentPath = RemotePath.path(from: parentID, rootPath: root)
                let newPath = RemotePath.appending(filename, to: parentPath)
                if isDirectory {
                    try await client.createDirectory(at: newPath)
                } else {
                    guard let url else {
                        completionHandler(nil, [], false, NSFileProviderError(.noSuchItem))
                        return
                    }
                    try await client.uploadFile(at: url, to: newPath)
                }
                let created = MoorFileProviderItem(
                    itemIdentifier: RemotePath.identifier(for: newPath),
                    parentItemIdentifier: parentID,
                    filename: filename,
                    isDirectory: isDirectory,
                    size: (template.documentSize ?? nil)?.int64Value,
                    modificationDate: Date()
                )
                completionHandler(created, [], false, nil)
            } catch {
                completionHandler(nil, [], false, FileProviderErrorMapper.map(error))
            }
        }
        return Progress()
    }

    func modifyItem(
        _ item: NSFileProviderItem,
        baseVersion version: NSFileProviderItemVersion,
        changedFields: NSFileProviderItemFields,
        contents newContents: URL?,
        options: NSFileProviderModifyItemOptions = [],
        request: NSFileProviderRequest,
        completionHandler: @escaping (NSFileProviderItem?, NSFileProviderItemFields, Bool, Error?) -> Void
    ) -> Progress {
        if let setupError { completionHandler(nil, [], false, FileProviderErrorMapper.map(setupError)); return Progress() }
        let root = rootPath
        let client = sftpClient
        let originalID = item.itemIdentifier
        let newParent = item.parentItemIdentifier
        let newName = item.filename
        let isDirectory = item.contentType == .folder
        Task {
            guard let client else {
                completionHandler(nil, [], false, NSFileProviderError(.noSuchItem))
                return
            }
            do {
                try await client.connect()
                let oldPath = RemotePath.path(from: originalID, rootPath: root)
                let newParentPath = RemotePath.path(from: newParent, rootPath: root)
                let newPath = RemotePath.appending(newName, to: newParentPath)

                // Rename/move if parent or filename changed.
                let pathChanged = changedFields.contains(.parentItemIdentifier) || changedFields.contains(.filename)
                if pathChanged && oldPath != newPath {
                    try await client.rename(from: oldPath, to: newPath)
                }

                // Re-upload contents on content change.
                if changedFields.contains(.contents), let newContents {
                    try await client.uploadFile(at: newContents, to: newPath)
                }

                let modified = MoorFileProviderItem(
                    itemIdentifier: RemotePath.identifier(for: newPath),
                    parentItemIdentifier: newParent,
                    filename: newName,
                    isDirectory: isDirectory,
                    size: (item.documentSize ?? nil)?.int64Value,
                    modificationDate: Date()
                )
                completionHandler(modified, [], false, nil)
            } catch {
                completionHandler(nil, [], false, FileProviderErrorMapper.map(error))
            }
        }
        return Progress()
    }

    func deleteItem(
        identifier: NSFileProviderItemIdentifier,
        baseVersion version: NSFileProviderItemVersion,
        options: NSFileProviderDeleteItemOptions = [],
        request: NSFileProviderRequest,
        completionHandler: @escaping (Error?) -> Void
    ) -> Progress {
        if let setupError { completionHandler(FileProviderErrorMapper.map(setupError)); return Progress() }
        let root = rootPath
        let client = sftpClient
        Task {
            guard let client else {
                completionHandler(NSFileProviderError(.noSuchItem))
                return
            }
            do {
                try await client.connect()
                let path = RemotePath.path(from: identifier, rootPath: root)
                try await client.remove(at: path)
                completionHandler(nil)
            } catch {
                completionHandler(FileProviderErrorMapper.map(error))
            }
        }
        return Progress()
    }

    // MARK: - Enumerator

    func enumerator(
        for containerItemIdentifier: NSFileProviderItemIdentifier,
        request: NSFileProviderRequest
    ) throws -> NSFileProviderEnumerator {
        if let setupError { throw FileProviderErrorMapper.map(setupError) }
        let root = rootPath
        let client = sftpClient
        let path: String
        if containerItemIdentifier == .rootContainer || containerItemIdentifier == .workingSet {
            path = root
        } else {
            path = RemotePath.path(from: containerItemIdentifier, rootPath: root)
        }
        MoorLog.fileProvider.debug("enumerator(\(containerItemIdentifier.rawValue, privacy: .public)) -> \(path, privacy: .public)")
        return MoorEnumerator(
            containerItemIdentifier: containerItemIdentifier,
            remotePath: path,
            connect: {
                guard let client else { throw NSFileProviderError(.noSuchItem) }
                try await client.connect()
                return client
            }
        )
    }
}
