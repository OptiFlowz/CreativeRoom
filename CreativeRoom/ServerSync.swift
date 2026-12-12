import AppKit
import CryptoKit

/// Each server owns a separate set of explicit file links. Never infer membership
/// from a folder name or from the presence of other files in the same directory.
@MainActor final class ServerSync: ObservableObject {
    static let shared = ServerSync()
    struct Link: Codable {
        var path: String
        var revision: Int?
        var digest: Data?
        var modified: Date?
        var url: URL { URL(fileURLWithPath: path) }
    }
    private struct Index: Codable {
        var folders = [String: Link]()
        var files = [String: Link]()
    }
    private let library: ProjectLibrary
    private var index = Index()
    private var indexURL: URL?
    private var started = false
    private var busy = false
    private var again = false
    private var ticker: Task<Void, Never>?
    private var writes = [UUID: Task<Void, Never>]()
    private var revisions = [UUID: Int]()
    private var requested: String?
    private let documents = NSHashTable<RoomDocument>.weakObjects()
    @Published private(set) var server: ProjectServer?
    @Published private(set) var online = false
    @Published private(set) var publicAddress: URL?
    @Published private(set) var waitingForTunnel = false
    var shareAddress: URL? {
        guard online, !waitingForTunnel else { return nil }
        return publicAddress ?? server?.address
    }
    @Published private(set) var changes = 0
    @Published private(set) var error: String?
    @Published private(set) var activeTransfer: (id: String, title: String, action: String)?
    @Published private var pending = Set<String>()

    init(library: ProjectLibrary = ProjectLibrary()) { self.library = library }
    private func path(_ url: URL) -> String { url.standardizedFileURL.path }
    private func id(_ url: URL, folder: Bool = false) -> String? {
        (folder ? index.folders : index.files).first { $0.value.path == path(url) }?.key
    }
    func status(_ url: URL) -> String? {
        guard let key = id(url) ?? id(url, folder: true) else { return nil }
        if !online { return "Offline" }
        if let activeTransfer, activeTransfer.id == key { return activeTransfer.action + "…" }
        if let room = document(key)?.room {
            if !room.transfers.receiving.isEmpty || room.phase == .joining { return "Downloading…" }
            if room.savingToServer { return "Uploading…" }
        }
        if pending.contains(key) || (index.files[key] ?? index.folders[key])?.revision == nil { return "Sync pending" }
        return "Synced up"
    }
    func link(_ url: URL) -> String? {
        guard let key = id(url), index.files[key]?.revision != nil, let shareAddress else { return nil }
        return shareAddress.absoluteString + "/#" + key
    }
    func openLink(_ url: URL) throws {
        start()
        let parts = url.pathComponents
        guard parts.count == 3, let source = UUID(uuidString: parts[1]),
              source == server?.libraryID, UUID(uuidString: parts[2]) != nil else {
            DocumentTabs.shared.showSettings()
            throw ServerFailure("Connect to this document’s server in Settings first.")
        }
        requested = parts[2]
        refresh()
    }
    func start() {
        guard !started, NSClassFromString("XCTestCase") == nil else { return }
        started = true
        do {
            if let saved = try ProjectServer.saved() {
                if saved.libraryID != nil { try activate(saved) }
                else { Task { do { try await connect(saved) } catch { self.error = error.localizedDescription } } }
            }
        } catch { self.error = error.localizedDescription }
        ticker = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(8))
                self?.refresh()
            }
        }
    }
    func connect(_ candidate: ProjectServer, remember: Bool = true) async throws {
        var connection = candidate
        connection.libraryID = try await candidate.library().serverID
        if remember { try connection.remember() }
        try activate(connection)
    }
    private func activate(_ connection: ProjectServer) throws {
        guard let libraryID = connection.libraryID else { return }
        let file = library.root.appending(path: ".server-" + libraryID.uuidString + ".json")
        _ = try library.folders()
        index = FileManager.default.fileExists(atPath: file.path) ? try JSONDecoder().decode(Index.self, from: Data(contentsOf: file)) : Index()
        indexURL = file
        server = connection
        for doc in NSDocumentController.shared.documents.compactMap({ $0 as? RoomDocument }) { attach(doc) }
        refresh()
    }
    func disconnect() throws {
        try ProjectServer.forget()
        for doc in documents.allObjects {
            flush(doc)
            if doc.room.serverSession != nil { doc.room.stop() }
            doc.serverSync = nil
        }
        documents.removeAllObjects()
        requested = nil
        activeTransfer = nil
        server = nil
        publicAddress = nil
        waitingForTunnel = false
        online = false
        index = Index()
        indexURL = nil
        pending.removeAll()
        error = nil
        changes += 1
    }
    private func persist() {
        guard let indexURL else { return }
        do { try JSONEncoder().encode(index).write(to: indexURL, options: .atomic) }
        catch { self.error = error.localizedDescription }
    }
    func share(_ url: URL, folder: Bool = false) {
        guard server != nil else { return }
        if folder {
            if id(url, folder: true) == nil { index.folders[UUID().uuidString.lowercased()] = Link(path: path(url)) }
            do {
                for file in try library.files(in: url) where id(file) == nil && file.resolvingSymlinksInPath().path == url.resolvingSymlinksInPath().appending(path: file.lastPathComponent).path {
                    index.files[UUID().uuidString.lowercased()] = Link(path: path(file))
                }
            } catch { self.error = error.localizedDescription }
        } else if id(url) == nil {
            index.files[UUID().uuidString.lowercased()] = Link(path: path(url))
        }
        persist()
        changes += 1
        for doc in NSDocumentController.shared.documents.compactMap({ $0 as? RoomDocument }) { attach(doc) }
        refresh()
    }
    func trashed(_ item: URL) {
        let prefix = path(item)
        index.files = index.files.filter { $0.value.path != prefix && !$0.value.path.hasPrefix(prefix + "/") }
        index.folders = index.folders.filter { $0.value.path != prefix }
        persist()
    }
    func moved(_ item: URL, to target: URL) {
        guard server != nil else { return }
        let old = path(item), new = path(target)
        if let key = id(item, folder: true) { index.folders[key]?.path = new }
        for (key, link) in index.files where link.path == old || link.path.hasPrefix(old + "/") {
            index.files[key]?.path = new + link.path.dropFirst(old.count)
        }
        persist()
        changes += 1
    }
    func newDraft(_ design: Design) throws -> URL {
        let folder = library.root.appending(path: "Drafts", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let url = try create("Untitled", design, folder)
        share(url)
        return url
    }
    private func create(_ name: String, _ design: Design, _ folder: URL) throws -> URL {
        for n in 1...10000 {
            do { return try library.createDesign(n == 1 ? name : name + " \(n)", in: folder, design: design) }
            catch let error as CocoaError where error.code == .fileWriteFileExists { continue }
        }
        throw CocoaError(.fileWriteFileExists)
    }
    func attach(_ doc: RoomDocument) {
        guard let url = doc.fileURL, id(url) != nil, doc.serverSync == nil, !doc.room.running else { return }
        documents.add(doc)
        doc.serverSync = self
        if doc.isDocumentEdited { changed(doc, revision: nil); flush(doc) }
        refresh()
    }
    func close(_ doc: RoomDocument) {
        flush(doc)
        documents.remove(doc)
        doc.serverSync = nil
    }
    private func document(_ key: String) -> RoomDocument? {
        documents.allObjects.first { $0.fileURL.flatMap { id($0) } == key }
    }
    func retry(_ doc: RoomDocument) {
        if let url = doc.fileURL, let key = id(url) { pending.insert(key) }
        online = false
    }
    // Coalesce continuous drags, but always flush the latest state before closing.
    func changed(_ doc: RoomDocument, revision: Int?) {
        guard let url = doc.fileURL, let key = id(url) else { return }
        pending.insert(key)
        revisions[doc.session] = revision
        guard writes[doc.session] == nil else { return }
        writes[doc.session] = Task { [weak doc] in
            try? await Task.sleep(for: .milliseconds(200))
            if let doc, !Task.isCancelled { self.flush(doc) }
        }
    }
    func flush(_ doc: RoomDocument) {
        guard let task = writes.removeValue(forKey: doc.session) else { return }
        task.cancel()
        let revision = revisions.removeValue(forKey: doc.session)
        guard let url = doc.fileURL, let key = id(url) else { return }
        do {
            let bytes = try doc.design.encoded()
            try write(bytes, to: url, doc: doc)
            if let revision { acknowledge(key, revision, bytes) }
        } catch {
            doc.room.notice = "Local save failed. " + error.localizedDescription
            self.error = doc.room.notice
            doc.updateChangeCount(.changeDone)
        }
    }
    private func write(_ bytes: Data, to url: URL, doc: RoomDocument?) throws {
        try bytes.write(to: url, options: .atomic)
        if let doc {
            doc.fileModificationDate = try url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
            doc.updateChangeCount(.changeCleared)
        }
    }
    private func acknowledge(_ key: String, _ revision: Int, _ bytes: Data) {
        index.files[key]?.revision = revision
        index.files[key]?.digest = Data(SHA256.hash(data: bytes))
        if let url = index.files[key]?.url {
            index.files[key]?.modified = try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
        }
        pending.remove(key)
        persist()
        changes += 1
    }

    func refresh() {
        guard let server else { return }
        if busy { again = true; return }
        busy = true
        Task {
            defer {
                busy = false
                if again { again = false; refresh() }
            }
            do {
                let list = try await server.library()
                guard self.server?.libraryID == list.serverID else { return }
                publicAddress = list.publicOrigin
                waitingForTunnel = list.publicStatus != nil && list.publicStatus != "local" && publicAddress == nil
                online = true
                error = nil
                try await syncFolders(list, server)
                let projects = Dictionary(list.projects.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
                let ids = Set(index.files.keys).union(projects.keys)
                // Mark queued revisions before waiting for the first download.
                for project in list.projects {
                    if let link = index.files[project.id], link.revision != project.revision,
                       document(project.id)?.room.running != true { pending.insert(project.id) }
                }
                let openID = requested
                for key in ids {
                    guard self.server?.libraryID == list.serverID else { return }
                    do { try await sync(key, projects[key], server) }
                    catch {
                        guard self.server?.libraryID == list.serverID else { return }
                        pending.insert(key)
                        self.error = error.localizedDescription
                    }
                }
                if let openID, requested == openID, self.server?.libraryID == list.serverID {
                    requested = nil
                    if projects[openID] != nil, let url = index.files[openID]?.url {
                        do { try await DocumentTabs.shared.open(url) } catch { NSApp.presentError(error) }
                    } else { NSApp.presentError(ServerFailure("This document is unavailable.")) }
                }
            } catch {
                guard self.server?.libraryID == server.libraryID else { return }
                online = false
                publicAddress = nil
                self.error = error.localizedDescription
            }
        }
    }
    private func safe(_ name: String) -> String {
        let value = name.components(separatedBy: CharacterSet(charactersIn: "/:").union(.controlCharacters)).joined(separator: "-")
            .trimmingCharacters(in: .whitespacesAndNewlines.union(CharacterSet(charactersIn: ".")))
        return value.isEmpty ? "Untitled" : String(value.prefix(60))
    }
    private func syncFolders(_ list: ServerLibrary, _ server: ProjectServer) async throws {
        for folder in list.folders where index.folders[folder.id] == nil {
            let base = safe(folder.title)
            var title = base, n = 1
            while FileManager.default.fileExists(atPath: library.root.appending(path: title).path) {
                n += 1
                title = base + " \(n)"
            }
            index.folders[folder.id] = Link(path: path(try library.createProject(title)), revision: 0)
            persist()
            changes += 1
        }
        for (key, link) in index.folders where link.revision == nil {
            try await server.folder(ServerFolder(id: key, title: String(link.url.lastPathComponent.prefix(100))))
            guard self.server?.libraryID == list.serverID else { return }
            index.folders[key]?.revision = 0
            persist()
            changes += 1
        }
    }
    private func sync(_ key: String, _ remote: ServerProject?, _ server: ProjectServer) async throws {
        defer { if activeTransfer?.id == key { activeTransfer = nil } }
        let doc = document(key)
        if let doc, doc.room.running || writes[doc.session] != nil || doc.isDocumentEdited { return }
        guard let link = index.files[key] else {
            guard let remote else { return }
            activeTransfer = (key, remote.title, "Downloading")
            let design = try await server.download(key)
            guard self.server?.libraryID == server.libraryID else { return }
            let folder = remote.folderID.flatMap { index.folders[$0]?.url } ?? library.root.appending(path: "Server", directoryHint: .isDirectory)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            guard folder.resolvingSymlinksInPath().deletingLastPathComponent().path == library.root.resolvingSymlinksInPath().path else { throw CocoaError(.fileWriteNoPermission) }
            let url = try create(safe(remote.title), design, folder)
            index.files[key] = Link(path: path(url))
            acknowledge(key, remote.revision, try Data(contentsOf: url))
            return
        }
        let url = link.url
        let attributes = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .contentModificationDateKey])
        guard attributes.isRegularFile == true, attributes.isSymbolicLink != true else { throw CocoaError(.fileReadNoPermission) }
        if doc == nil, let remote, link.revision == remote.revision, link.modified != nil,
           attributes.contentModificationDate == link.modified, !pending.contains(key) { return }
        let bytes = try Data(contentsOf: url, options: .mappedIfSafe)
        let dirty = link.digest != Data(SHA256.hash(data: bytes))
        func unchanged() throws -> Bool {
            guard self.server?.libraryID == server.libraryID, index.files[key]?.path == link.path,
                  document(key) === doc, doc?.room.running != true, doc?.isDocumentEdited != true else { return false }
            if let doc, writes[doc.session] != nil { return false }
            return try Data(contentsOf: url) == bytes
        }
        let project: ServerProject
        if let remote {
            project = remote
        } else if link.revision == nil {
            let folder = id(url.deletingLastPathComponent(), folder: true)
            activeTransfer = (key, url.deletingPathExtension().lastPathComponent, "Uploading")
            project = try await server.create(String(url.deletingPathExtension().lastPathComponent.prefix(100)),
                                              design: Design.decode(bytes), id: key, folderID: folder)
            guard self.server?.libraryID == server.libraryID, index.files[key]?.path == link.path else { return }
            if try !unchanged() {
                index.files[key]?.revision = project.revision
                index.files[key]?.digest = Data(SHA256.hash(data: bytes))
                pending.insert(key)
                persist()
                again = true
                return
            }
            acknowledge(key, project.revision, bytes)
        } else {
            // A teammate removed this document. Keep the Mac copy, never resurrect it.
            index.files[key] = nil
            doc?.serverSync = nil
            persist()
            changes += 1
            return
        }
        if remote != nil && (project.revision != link.revision || dirty) {
            pending.insert(key)
            if dirty && project.revision == link.revision {
                if let doc {
                    try doc.room.open(server: server, project: project, replay: doc.design)
                    return
                }
                activeTransfer = (key, project.title, "Uploading")
                let saved = try await server.replace(project, design: Design.decode(bytes))
                guard try unchanged() else { return }
                acknowledge(key, saved.revision, bytes)
            } else {
                activeTransfer = (key, project.title, "Downloading")
                let incoming = try await server.download(key)
                guard try unchanged() else { return }
                if dirty, try Design.decode(bytes) != incoming {
                    // Preserve both sides when another person edited the offline base.
                    let copy = try create(safe(url.deletingPathExtension().lastPathComponent) + " (offline copy)",
                                          Design.decode(bytes), url.deletingLastPathComponent())
                    share(copy)
                    error = "Concurrent changes preserved in " + copy.lastPathComponent
                }
                let updated = try incoming.encoded()
                try write(updated, to: url, doc: doc)
                doc?.loadTemplate(incoming)
                acknowledge(key, project.revision, updated)
            }
        }
        if pending.contains(key) { pending.remove(key) }
        if let doc, !doc.room.running { try doc.room.open(server: server, project: project) }
    }
}
