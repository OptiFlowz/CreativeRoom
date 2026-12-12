import Foundation
import Security

struct ServerProject: Codable, Identifiable {
    let id: String
    let title: String
    let workspace: DesignWorkspace
    let modified: Int64
    let revision: Int
    let folderID: String?
    var linkPath: String { "/#" + id }
}

struct ServerFolder: Codable {
    let id, title: String
}

struct ServerLibrary: Decodable {
    let serverID: UUID
    let folders: [ServerFolder]
    let projects: [ServerProject]
    let publicURL: String?
    let publicStatus: String?

    // Advertised addresses are for sharing only. Keep every authenticated
    // request on the origin the user chose in Settings.
    var publicOrigin: URL? {
        guard let publicURL, var parts = URLComponents(string: publicURL),
              parts.scheme == "https", let host = parts.host, !host.isEmpty,
              !["localhost", "127.0.0.1", "[::1]"].contains(host.lowercased()),
              parts.user == nil, parts.password == nil, parts.query == nil, parts.fragment == nil,
              parts.path.isEmpty || parts.path == "/" else { return nil }
        parts.path = ""
        return parts.url
    }
}

struct ServerFailure: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}

private final class DirectConnection: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

struct ProjectServer {
    let address: URL
    var libraryID: UUID?
    private let token: String
    private static let session = URLSession(configuration: .ephemeral, delegate: DirectConnection(), delegateQueue: nil)
    static let maxSize = 64 << 20

    init(address: String, token: String) throws {
        let text = address.trimmingCharacters(in: .whitespacesAndNewlines)
        guard var parts = URLComponents(string: text), let host = parts.host, !host.isEmpty,
              parts.scheme == "https" || (parts.scheme == "http" && ["127.0.0.1", "localhost", "[::1]"].contains(host)),
              parts.user == nil, parts.password == nil, parts.query == nil, parts.fragment == nil,
              parts.path.isEmpty || parts.path == "/" else {
            throw ServerFailure("Use the HTTPS address of your server, or HTTP on localhost.")
        }
        parts.path = ""
        guard let url = parts.url else { throw ServerFailure("Invalid server address.") }
        let key = token.trimmingCharacters(in: .whitespacesAndNewlines)
        guard (32...256).contains(key.utf8.count), key.utf8.allSatisfy({ (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) || $0 == 45 || $0 == 95 }) else {
            throw ServerFailure("Enter the access key from your server administrator.")
        }
        self.address = url
        self.token = key
    }

    private func request(_ id: String? = nil, live: Bool = false, resource: String = "projects") throws -> URLRequest {
        var url = address.appending(path: "v1/" + resource)
        if let id {
            guard UUID(uuidString: id) != nil else { throw ServerFailure("Invalid project ID.") }
            url.append(path: id)
        }
        if live {
            var parts = URLComponents(url: url.appending(path: "live"), resolvingAgainstBaseURL: false)
            parts?.scheme = address.scheme == "https" ? "wss" : "ws"
            guard let endpoint = parts?.url else { throw ServerFailure("Invalid server address.") }
            url = endpoint
        }
        var req = URLRequest(url: url, timeoutInterval: 60)
        req.setValue("Bearer " + token, forHTTPHeaderField: "Authorization")
        req.setValue(libraryID?.uuidString.lowercased(), forHTTPHeaderField: "X-Library-ID")
        return req
    }
    private func fetch(_ method: String, id: String? = nil, body: Data? = nil, resource: String = "projects") async throws -> Data {
        var req = try request(id, resource: resource)
        req.httpMethod = method
        if let body {
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.httpBody = body
        }
        let (bytes, response) = try await Self.session.data(for: req)
        switch (response as? HTTPURLResponse)?.statusCode ?? 0 {
        case 200, 201: return bytes
        case 401, 403: throw ServerFailure("The server did not accept this access key.")
        case 409: throw ServerFailure("This project is open or has changed. Close all sessions and refresh the list.")
        case 413: throw ServerFailure("The document exceeds the server size limit.")
        case 404: throw ServerFailure("Project or server not found. Check the address and refresh the list.")
        default: throw ServerFailure("The server could not complete this request.")
        }
    }
    func projects() async throws -> [ServerProject] {
        try JSONDecoder().decode([ServerProject].self, from: await fetch("GET"))
    }
    func library() async throws -> ServerLibrary {
        let result = try JSONDecoder().decode(ServerLibrary.self, from: await fetch("GET", resource: "dashboard"))
        guard result.projects.allSatisfy({ UUID(uuidString: $0.id) != nil }),
              result.folders.allSatisfy({ UUID(uuidString: $0.id) != nil }) else { throw CocoaError(.fileReadCorruptFile) }
        return result
    }
    func folder(_ value: ServerFolder) async throws {
        _ = try await fetch("POST", body: JSONEncoder().encode(value), resource: "folders")
    }
    func download(_ id: String) async throws -> Design {
        try Design.decode(await fetch("GET", id: id))
    }
    func replace(_ project: ServerProject, design: Design) async throws -> ServerProject {
        struct Update: Encodable { let revision: Int; let design: Design }
        let body = try JSONEncoder().encode(Update(revision: project.revision, design: design))
        guard body.count <= Self.maxSize else { throw ServerFailure("Document exceeds 64 MiB.") }
        return try JSONDecoder().decode(ServerProject.self, from: await fetch("PUT", id: project.id, body: body))
    }
    func create(_ title: String, design: Design, id: String? = nil, folderID: String? = nil) async throws -> ServerProject {
        struct Upload: Encodable { let title: String; let design: Design; let id, folderID: String? }
        guard design.hasReadableStructure else { throw CocoaError(.fileWriteUnknown) }
        let body = try JSONEncoder().encode(Upload(title: title, design: design, id: id, folderID: folderID))
        guard body.count <= Self.maxSize else { throw ServerFailure("Server documents are limited to 64 MiB including encoded media.") }
        return try JSONDecoder().decode(ServerProject.self, from: await fetch("POST", body: body))
    }
    func rename(_ project: ServerProject, title: String) async throws {
        struct Rename: Encodable { let title: String; let revision: Int }
        let body = try JSONEncoder().encode(Rename(title: title, revision: project.revision))
        _ = try await fetch("PATCH", id: project.id, body: body)
    }
    func delete(_ project: ServerProject) async throws {
        let body = try JSONEncoder().encode(["revision": project.revision])
        _ = try await fetch("DELETE", id: project.id, body: body)
    }
    func socket(_ id: String) throws -> URLSessionWebSocketTask {
        let socket = Self.session.webSocketTask(with: try request(id, live: true))
        socket.maximumMessageSize = Self.maxSize + (1 << 20)
        return socket
    }

    // Keep the address and its credential together. Editing a URL never sends a stored key to another host.
    private struct Login: Codable { let address: String; let key: String; var libraryID: UUID? }
    private static var item: [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: (Bundle.main.bundleIdentifier ?? "studio.creativeroom.editor") + ".project-server",
         kSecAttrAccount as String: "connection"]
    }
    static func saved() throws -> ProjectServer? {
        var query = item
        query[kSecReturnData as String] = true
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let data = result as? Data else { throw ServerFailure("Could not read the server key from Keychain.") }
        let login = try JSONDecoder().decode(Login.self, from: data)
        var server = try Self(address: login.address, token: login.key)
        server.libraryID = login.libraryID
        return server
    }
    func remember() throws {
        let data = try JSONEncoder().encode(Login(address: address.absoluteString, key: token, libraryID: libraryID))
        let values = [kSecValueData as String: data]
        var status = SecItemUpdate(Self.item as CFDictionary, values as CFDictionary)
        if status == errSecItemNotFound {
            status = SecItemAdd(Self.item.merging(values) { _, new in new } as CFDictionary, nil)
        }
        guard status == errSecSuccess else { throw ServerFailure("Could not save this connection to Keychain.") }
    }
    static func forget() throws {
        let status = SecItemDelete(item as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw ServerFailure("Could not remove this connection from Keychain.") }
    }
}

// One reader and one ordered writer per project. Reuse the native room protocol,
// including local optimistic edits, undo, remote selections and draft previews.
@MainActor final class ServerSession {
    let server: ProjectServer
    let project: ServerProject
    private let socket: URLSessionWebSocketTask
    private var reader: Task<Void, Never>?
    private var writer: Task<Void, Never>?
    private let failure: () -> Void
    private var cursor: PeerProcess.PendingCursor?
    init(server: ProjectServer, project: ServerProject, failure: @escaping () -> Void) throws {
        self.server = server
        self.project = project
        self.socket = try server.socket(project.id)
        self.failure = failure
    }

    func start(receive: @escaping (RoomPacket) throws -> Void) {
        socket.resume()
        reader = Task { [socket, failure] in
            do {
                while !Task.isCancelled {
                    let message = try await socket.receive()
                    let packet = try await Self.decode(message)
                    if !Task.isCancelled { try receive(packet) }
                }
            } catch { if !Task.isCancelled { failure() } }
        }
    }
    nonisolated private static func decode(_ message: URLSessionWebSocketTask.Message) async throws -> RoomPacket {
        let bytes: Data
        switch message {
        case .data(let data): bytes = data
        case .string(let text): bytes = Data(text.utf8)
        @unknown default: throw CocoaError(.fileReadCorruptFile)
        }
        return try JSONDecoder().decode(RoomPacket.self, from: bytes)
    }
    nonisolated private static func preview(_ packet: RoomPacket) async -> Data? {
        try? RoomMessageWriter.serverPreview(packet)
    }
    nonisolated private static func encode(_ packet: RoomPacket) async throws -> Data {
        switch packet {
        case .hello(var identity, _, _):
            identity.photo = nil
            return try JSONEncoder().encode(RoomPacket.hello(identity))
        case .profile(var identity):
            identity.photo = nil
            return try JSONEncoder().encode(RoomPacket.profile(identity))
        default: return try JSONEncoder().encode(packet)
        }
    }
    func send(_ packet: RoomPacket) {
        if case .cursor(_, let pointer) = packet {
            if cursor?.replace(with: pointer) == true { return }
            cursor = PeerProcess.PendingCursor(pointer)
        } else { cursor = nil }
        let prior = writer
        writer = Task { [socket, failure, cursor] in
            await prior?.value
            guard !Task.isCancelled, socket.state == .running else { return }
            do {
                var outgoing = packet
                if let pointer = cursor?.take(), case .cursor(let sender, _) = packet {
                    outgoing = .cursor(sender, pointer)
                }
                if case .edit = outgoing, let preview = await Self.preview(outgoing) {
                    try await socket.send(.data(preview))
                }
                let data = try await Self.encode(outgoing)
                if case .cursor = packet, data.count > 1 << 20 { return }
                try await socket.send(.data(data))
            } catch { if !Task.isCancelled { failure() } }
        }
    }
    func stop() {
        reader?.cancel()
        writer?.cancel()
        socket.cancel(with: .goingAway, reason: nil)
    }
}
