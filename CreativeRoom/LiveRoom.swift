import AppKit
import Combine

struct RoomInvitation: Codable {
    var endpointID: String? {
        (try? JSONSerialization.jsonObject(with: Data(route.utf8)) as? [String: Any])?["id"] as? String
    }
    let route: String
    let secret: String
    var link: String {
        let address = Data(route.utf8).base64EncodedString().replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "=", with: "")
        return "creativeroom://join/" + address + "#" + secret
    }
    init(route: String, secret: String) { self.route = route; self.secret = secret }
    init?(_ text: String) {
        guard text.utf8.count < 16384, let u = URLComponents(string: text.trimmingCharacters(in: .whitespacesAndNewlines)),
              u.scheme?.lowercased() == "creativeroom", u.host == "join", u.port == nil, u.user == nil,
              u.query == nil, let secret = u.fragment, secret.utf8.count == 32, secret.allSatisfy(\.isHexDigit) else { return nil }
        var encoded = String(u.path.dropFirst()).replacingOccurrences(of:"_",with:"/").replacingOccurrences(of:"-",with:"+")
        encoded += String(repeating: "=", count: (4 - encoded.count % 4) % 4)
        guard let raw = Data(base64Encoded: encoded), let route = String(data: raw, encoding: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: raw) as? [String:Any], obj["id"] != nil, obj["addrs"] != nil else { return nil }
        self.init(route: route, secret: secret)
    }
}

enum RoomAccess: String, Codable { case edit, comment }

struct RoomCamera: Codable, Equatable {
    let page: UUID
    let center: CGPoint
    let zoom: Double
    var valid: Bool { abs(center.x) < 1e10 && abs(center.y) < 1e10 && (0.005...12).contains(zoom) }
}

struct RoomMember: Codable, Equatable, Identifiable {
    var id: String
    var profile: StudioIdentity
    var colorIndex: Int
    var access: RoomAccess?
    var color: NSColor {
        let palette = ["9570FF","F97373","37BB9F","E99F40","498FFF","DB65B0","71B744","36ACC7"]
        if palette.indices.contains(colorIndex) { return NSColor(hex:palette[colorIndex]) }
        return NSColor(calibratedHue: (Double(colorIndex) * 0.61803398875).truncatingRemainder(dividingBy:1), saturation:0.65, brightness:0.87, alpha:1)
    }
}
struct RoomPointer: Codable { var page: UUID; var point: CGPoint?; var camera: RoomCamera?; var selection: Set<UUID>?; var draft: RoomDraft?; var transfer: RoomTransferSignal? }
enum RoomPacket: Codable {
    case hello(StudioIdentity, streamsMedia: Bool? = nil, fastMedia: Bool? = nil), profile(StudioIdentity), roster([RoomMember])
    case welcome(String, String, LiveValue, [RoomMember], streamsMedia: Bool? = nil, fastMedia: Bool? = nil, revision: Int? = nil) // guest ID, document title, snapshot, roster
    case edit(UUID, LiveEdits), commit(String, UUID, LiveEdits), rejected(UUID)
    case mediaBlock(RoomMediaBlock)
    indirect case mediaPreview(RoomPacket)
    case previewDone(String, UUID), accepted(UUID)
    case cursor(String, RoomPointer)
}

struct PeerIO: Codable {
    var kind: String
    var id: String?
    var route: String?
    var secret: String?
    var commentSecret: String?
    var identityKey: String?
    var online: Bool?
    var commenter: Bool?
    var packet: RoomPacket?
    var detail: String?
    var relay: Bool?
    var binaryMedia: Bool?
}

final class PeerProcess {
    private let process = Process(), input = Pipe(), output = Pipe()
    private let writer = DispatchQueue(label:"studio.creativeroom.peer.writer")
    private var recipients: [String: DispatchQueue] = [:]
    // Keep at most one waiting cursor per sender and recipient between
    // transactions. Slow media writes must not leave seconds of stale motion.
    final class PendingCursor {
        private let lock = NSLock()
        private var latest: RoomPointer?
        init(_ pointer: RoomPointer) { latest = pointer }

        func replace(with pointer: RoomPointer) -> Bool {
            lock.lock(); defer { lock.unlock() }
            guard let old = latest, old.page == pointer.page, old.transfer == nil, pointer.transfer == nil else { return false }
            var next = pointer
            // A nil draft leaves the previous draft visible. An empty one clears it.
            if next.draft == nil { next.draft = old.draft }
            latest = next
            return true
        }

        func take() -> RoomPointer? {
            lock.lock(); defer { lock.unlock() }
            defer { latest = nil }
            return latest
        }
    }
    private var waiting: [String: [String: PendingCursor]] = [:]
    func disconnected(_ id: String) { recipients[id] = nil; waiting[id] = nil }
    private let pipeLock = NSLock()
    private let reader = DispatchQueue(label:"studio.creativeroom.peer.reader")
    private var event: (PeerIO) -> Void
    init(event: @escaping (PeerIO) -> Void) { self.event = event }
    func start(_ setup: PeerIO) throws {
        process.executableURL = Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/creativeroom-peer")
        process.standardInput = input; process.standardOutput = output; process.standardError = FileHandle.nullDevice
        _ = fcntl(input.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)
        try process.run()
        let stream = output.fileHandleForReading, deliver = event
        reader.async {
            var buffer = Data()
            let messages = RoomMessageReader()
            do {
                // Pipe reads must return a partial line immediately (a cursor or invite is tiny).
                var chunk = [UInt8](repeating:0,count:65536)
                while true {
                    let n = Darwin.read(stream.fileDescriptor,&chunk,65536)
                    if n < 0 && errno == EINTR { continue }
                    guard n > 0 else { break }
                    let part = Data(chunk.prefix(n))
                    var begin = part.startIndex
                    while let newline = part[begin...].firstIndex(of:10) {
                        buffer.append(part[begin..<newline]); begin = part.index(after:newline)
                        guard buffer.count < 65 << 20 else { throw CocoaError(.fileReadTooLarge) }
                        let msg: PeerIO
                        do { msg = try messages.message(buffer) }
                        catch {
                            guard let raw = try JSONSerialization.jsonObject(with: buffer) as? [String:Any],
                                  raw["kind"] as? String == "message", let id = raw["id"] as? String else { throw error }
                            msg = PeerIO(kind:"malformed",id:id)
                        }
                        DispatchQueue.main.async { deliver(msg) }; buffer.removeAll(keepingCapacity:false)
                    }
                    buffer.append(part[begin...])
                    guard buffer.count < 65 << 20 else { throw CocoaError(.fileReadTooLarge) }
                }
            } catch {}
            DispatchQueue.main.async { deliver(PeerIO(kind:"ended")) }
        }
        send(setup)
    }
    func send(_ cmd: PeerIO, streamMedia: Bool = false, fastMedia: Bool = false) {
        let handle = input.fileHandleForWriting, deliver = event
        // Each peer has independent ordered media batches. A slow encoder for one
        // guest must not postpone sending previews to everyone else.
        let queue: DispatchQueue
        var cursor: PendingCursor?
        if let peer = cmd.id, cmd.kind == "send" {
            queue = recipients[peer] ?? DispatchQueue(label: "studio.creativeroom.peer.recipient", qos: .userInitiated)
            recipients[peer] = queue
            if case let .cursor(sender, pointer) = cmd.packet {
                if waiting[peer]?[sender]?.replace(with: pointer) == true { return }
                cursor = PendingCursor(pointer)
                waiting[peer, default: [:]][sender] = cursor
            } else {
                // Commits, roster changes and all other packets are ordering barriers.
                waiting[peer] = nil
            }
        } else { queue = writer }
        queue.async { [pipeLock, cursor] in
            var message = cmd
            if let pointer = cursor?.take(), case let .cursor(sender, _) = cmd.packet {
                message.packet = .cursor(sender, pointer)
            }
            do {
                try RoomMessageWriter.write(message, streamMedia: streamMedia, fastMedia: fastMedia) { data in
                    var bytes = data
                    bytes.append(10)
                    pipeLock.lock()
                    defer { pipeLock.unlock() }
                    try handle.write(contentsOf: bytes)
                }
            } catch let error as CocoaError where error.code == .fileReadTooLarge && cmd.id != nil {
                DispatchQueue.main.async { deliver(PeerIO(kind: "oversized", id: cmd.id)) }
            } catch { DispatchQueue.main.async { deliver(PeerIO(kind:"error", detail:"Could not send the update. The local document is still available.")) } }
        }
    }
    func stop() {
        // EOF lets iroh send a QUIC close immediately, including when there are no more edits.
        writer.async { [input] in try? input.fileHandleForWriting.close() }
        DispatchQueue.global().asyncAfter(deadline:.now()+2) { [process] in if process.isRunning { process.terminate() } }
    }
}

@MainActor final class LiveRoom: ObservableObject {
    enum Phase { case offline, starting, hosting, joining, joined }
    weak var document: RoomDocument?
    var profile = StudioProfile.shared
    var connections = SharedRoomLibrary.shared
    private(set) var joinedInvitation: RoomInvitation?
    @Published private(set) var phase = Phase.offline
    @Published private(set) var members: [RoomMember] = []
    @Published private(set) var invite: String?
    @Published private(set) var commentInvite: String?
    @Published private(set) var following: String?
    let followUpdates = PassthroughSubject<RoomCamera,Never>()
    var commentOnly: Bool { phase == .joined && members.first { $0.id == myID }?.access == .comment }
    @Published private(set) var joiningPreview: Design?
    private var fastPeers = Set<String>()
    private struct MediaPreview {
        var author: String
        var tag: UUID
        var boards: [UUID: RoomDraft]
    }
    private var mediaPreviews: [MediaPreview] = []
    private var streamingPeers = Set<String>()
    private var peerAccess: [String:RoomAccess] = [:]
    private var commentSecret = ""
    private var localCamera: RoomCamera?
    private var presenceTimer: Timer?
    private var lastPresence: CFTimeInterval = 0
    @Published var notice: String?
    private(set) var pointers: [String:RoomPointer] = [:]
    private var selectionPage: UUID?
    private var selected = Set<UUID>()
    private(set) var drafts: [String: (UUID, RoomDraft)] = [:]
    let draftChanges = PassthroughSubject<Void,Never>()
    let redraw = PassthroughSubject<Void,Never>()
    private(set) var myID = ""
    private var hostID = "", secret = "", generation = UUID()
    private var bridge: PeerProcess?
    @Published private(set) var serverSession: ServerSession?
    @Published private(set) var transfers = RoomTransfers() {
        didSet {
            if oldValue.receiving.isEmpty != transfers.receiving.isEmpty {
                document?.serverSync?.objectWillChange.send()
            }
        }
    }
    @Published private(set) var savingToServer = false

    private(set) var reconnecting = false
    private var nextColor = 1
    private var canonical: LiveValue?
    private var joinedDesign: Design?
    private var sizeEstimate = 0
    private var pending: [(UUID,LiveEdits)] = []
    private var profileChanges: AnyCancellable?
    private var lastSetupActivity = Date()
    private var setupTimeout: Task<Void,Never>?
    var running: Bool { phase != .offline }
    var connected: Bool { phase == .hosting || phase == .joined }
    private var hosting: Bool { phase == .hosting || phase == .starting }

    func open(server: ProjectServer, project: ServerProject, replay: Design? = nil) throws {
        guard !running, document != nil else { return }
        try connect(server, project: project, replay: replay)
    }

    private var serverRevision = 0
    private func connect(_ server: ProjectServer, project: ServerProject, replay: Design? = nil) throws {
        let token = UUID()
        let session = try ServerSession(server: server, project: project) { [weak self] in
            guard let self, self.generation == token else { return }
            self.serverFailed()
        }
        generation = token
        joinedInvitation = nil
        phase = .joining
        notice = nil
        serverSession = session
        hostID = "server"
        var offline = replay
        session.start { [weak self] packet in
            guard let self, self.generation == token else { return }
            if offline != nil, case let .welcome(_, _, _, _, _, _, revision) = packet, revision != project.revision {
                // Another writer won between polling and joining. Keep our disk copy intact.
                throw ServerFailure("The server changed while reconnecting.")
            }
            try self.handle(packet, from: self.hostID)
            switch packet {
            case .welcome(_, _, _, _, _, _, let revision):
                self.serverRevision = revision ?? project.revision
                self.setupTimeout?.cancel()
                self.reconnecting = false
                if let value = offline, let doc = self.document {
                    offline = nil
                    let before = doc.design
                    doc.receiveShared(value)
                    self.local(before, value)
                    guard self.generation == token else { return }
                }
            case .commit:
                self.serverRevision += 1
                if self.pending.isEmpty && self.savingToServer { self.savingToServer = false }
            default: return
            }
            if self.phase == .joined, let doc = self.document, let sync = doc.serverSync {
                sync.changed(doc, revision: self.savingToServer ? nil : self.serverRevision)
            } else if self.phase == .joined && !self.savingToServer && self.document?.fileURL == nil {
                self.document?.updateChangeCount(.changeCleared)
            }
        }
        session.send(.hello(profile.identity))
        profileChanges = profile.$identity.dropFirst().sink { [weak self] value in self?.profileChanged(value) }
        setupTimeout = Task { [weak self] in
            try? await Task.sleep(for: .seconds(60))
            guard !Task.isCancelled, let self, self.generation == token, self.phase == .joining else { return }
            self.serverFailed()
        }
    }

    private func serverFailed(allowRetry: Bool = true) {
        if let document, let sync = document.serverSync {
            sync.flush(document)
            stop("Working locally. CreativeRoom will retry automatically.")
            sync.retry(document)
            return
        }
        // Never replace an unacknowledged edit with a fresh server snapshot.
        if allowRetry, phase == .joined, pending.isEmpty, let session = serverSession {
            stop()
            reconnecting = true
            phase = .joining
            serverSession = session
            setupTimeout = Task { [weak self] in
                try? await Task.sleep(for: .seconds(1))
                guard !Task.isCancelled, let self, self.reconnecting else { return }
                do { try self.connect(session.server, project: session.project) }
                catch { self.serverFailed(allowRetry: false) }
            }
            return
        }
        let hasCopy = phase == .joined || reconnecting
        let name = serverSession?.project.title ?? "Design"
        stop(hasCopy ? "Server connection lost. This tab is now a local copy. Save it before reopening the project from All designs."
                     : "Could not open the server project. Check your connection and access key, then try again from Settings.")
        if let document {
            document.displayName = hasCopy ? name + " (local copy)" : "Untitled"
            if hasCopy { document.updateChangeCount(.changeDone) }
            DocumentTabs.shared.refreshTitle(document)
        }
    }

    func start(invitation: RoomInvitation? = nil) {
        guard !running, let document else { return }
        do {
            generation = UUID(); let token = generation
            let identity = try invitation == nil ? connections.identity(for: document.chatIdentity.id) : nil
            joinedInvitation = invitation
            self.secret = invitation?.secret ?? identity!.editSecret
            if invitation == nil {
                let tree = try LiveValue.tree(document.design)
                sizeEstimate = try RoomMedia().encoder().encode(tree).count
                guard sizeEstimate < 60 << 20 else { throw CocoaError(.fileReadTooLarge) }
                commentSecret = identity!.commentSecret
                canonical = tree
                myID = "host"; members = [RoomMember(id:myID, profile:self.profile.identity,colorIndex:0)]
            }
            phase = invitation == nil ? .starting : .joining
            notice = nil
            let proc = PeerProcess { [weak self] msg in
                guard let self, self.generation == token else { return }
                self.receive(msg)
            }
            bridge = proc
            try proc.start(PeerIO(kind:invitation == nil ? "host" : "join",route:invitation?.route,secret:secret,commentSecret:invitation == nil ? commentSecret : nil,identityKey:identity?.identityKey))
            profileChanges = self.profile.$identity.dropFirst().sink { [weak self] profile in self?.profileChanged(profile) }
            lastSetupActivity = Date()
            setupTimeout = Task { [weak self] in
                while !Task.isCancelled {
                    try? await Task.sleep(for: .seconds(50))
                    guard !Task.isCancelled, let self, self.generation == token, !self.connected else { return }
                    if Date().timeIntervalSince(self.lastSetupActivity) >= 50 {
                        self.connectionFailed("Connection timed out. Check that the host has started the session, then try again from Home.")
                        return
                    }
                }
            }
        } catch { connectionFailed("Could not start this session: " + error.localizedDescription) }
    }
    private func connectionFailed(_ reason: String) {
        let bookmark = joinedInvitation?.endpointID.flatMap { id in connections.bookmarks.first { $0.id == id } }
        let failedSavedJoin = phase == .joining && bookmark != nil
        stop(reason)
        if failedSavedJoin, let bookmark, let document {
            connections.connectionFailed(bookmark.id, message: reason)
            let wasActive = DocumentTabs.shared.active == document.session
            document.close()
            if wasActive { DocumentTabs.shared.libraryLocation = document.design.workspace == .slides ? .slides : document.design.workspace == .vector ? .vector : .all; DocumentTabs.shared.showHome() }
        }
    }
    func stop(_ reason: String? = nil) {
        if phase == .joined, let id = joinedInvitation?.endpointID, let document {
            connections.updatePreview(id, design: document.design)
        }
        reconnecting = false
        serverSession?.stop()
        serverSession = nil
        savingToServer = false
        generation = UUID(); setupTimeout?.cancel(); setupTimeout = nil; bridge?.stop(); bridge = nil
        transfers = RoomTransfers()
        mediaPreviews.removeAll()
        drafts.removeAll(); draftChanges.send(); profileChanges = nil; phase = .offline; members = []; invite = nil; pointers = [:]; pending = []
        presenceTimer?.invalidate(); presenceTimer = nil; lastPresence = 0
        following = nil; peerAccess = [:]; streamingPeers.removeAll(); fastPeers.removeAll(); joiningPreview = nil
        commentInvite = nil; commentSecret = ""; joinedDesign = nil; sizeEstimate = 0; canonical = nil; secret = ""; myID = ""; hostID = ""; nextColor = 1; notice = reason; redraw.send()
    }
    func leaveSession() {
        if serverSession != nil, let document {
            DocumentTabs.shared.close(document.session)
            return
        }
        if phase == .joined {
            let needsSave = !pending.isEmpty || document?.fileURL != nil
            stop()
            if let document {
                if needsSave { DocumentTabs.shared.close(document.session) } else { document.close() }
            }
        } else { stop() }
    }
    private func hostDisconnected() {
        let joined = phase == .joined
        let needsSave = !pending.isEmpty || document?.fileURL != nil
        if let id = joinedInvitation?.endpointID { connections.setAvailability(.offline, for: id) }
        stop("The host ended the connection. Rejoin from Home when they are online.")
        if joined, let document {
            if !needsSave {
                let wasActive = DocumentTabs.shared.active == document.session
                document.close()
                if wasActive { DocumentTabs.shared.libraryLocation = document.design.workspace == .slides ? .slides : document.design.workspace == .vector ? .vector : .all; DocumentTabs.shared.showHome() }
            } else { DocumentTabs.shared.close(document.session) }
        }
    }
    private func send(_ p: RoomPacket, _ recipient: String) {
        if let serverSession {
            if case .edit = p, !savingToServer { savingToServer = true }
            serverSession.send(p)
            return
        }
        bridge?.send(PeerIO(kind:"send",id:recipient,packet:p), streamMedia: streamingPeers.contains(recipient), fastMedia: fastPeers.contains(recipient))
    }
    private func broadcast(_ p: RoomPacket, except: String? = nil) {
        for member in members where member.id != myID && member.id != except { send(p,member.id) }
    }
    private func receive(_ msg: PeerIO) {
        switch msg.kind {
        case "ready":
            guard hosting, let route = msg.route else { return }
            phase = .hosting; invite = RoomInvitation(route: route,secret:secret).link
            commentInvite = RoomInvitation(route:route, secret:commentSecret).link
            broadcastCamera()
            if msg.relay == false { notice = "Internet relay unavailable. This invite may work only on reachable networks." }
        case "up":
            if hosting, let id = msg.id, let commenter = msg.commenter { peerAccess[id] = commenter ? .comment : .edit }
            if phase == .joining, let id = msg.id { hostID = id; lastSetupActivity = Date(); send(.hello(self.profile.identity, streamsMedia: true, fastMedia: true),id) }
        case "progress":
            if phase == .joining, msg.id == hostID { lastSetupActivity = Date() }
        case "oversized":
            let reason = "The shared update is too large for this connection. Make sure both editors have the latest CreativeRoom update."
            if hosting, let id = msg.id { notice = reason; bridge?.send(PeerIO(kind: "drop", id: id)) }
            else { stop(reason) }
        case "down":
            guard let id = msg.id else { return }
            bridge?.disconnected(id)
            streamingPeers.remove(id); fastPeers.remove(id)
            mediaPreviews.removeAll { $0.author == id }
            if hosting {
                drafts[id] = nil; draftChanges.send(); peerAccess[id] = nil; if following == id { following = nil }; members.removeAll { $0.id == id }; updateRecipients(members); pointers[id] = nil; broadcast(.roster(members)); redraw.send()
            } else if id == hostID { hostDisconnected() }
        case "malformed":
            if hosting, let id = msg.id { bridge?.send(PeerIO(kind:"drop",id:id)) }
            else { stop("Invalid update from the host. Your local copy was kept.") }
        case "error", "ended":
            if phase == .joined { hostDisconnected() } else { connectionFailed(msg.detail ?? "Session ended.") }
        case "message":
            guard let id = msg.id, let packet = msg.packet else { return }
            do { try handle(packet, from:id) } catch {
                if hosting { bridge?.send(PeerIO(kind:"drop",id:id)) }
                else { stop("Could not apply the shared document. Your local copy was kept.") }
            }
        default: break
        }
    }
    private func handle(_ packet: RoomPacket, from id: String) throws {
        guard let doc = document else { return }
        if hosting {
            if case let .hello(profile, streamsMedia, fastMedia) = packet {
                guard let access = peerAccess[id], profile.valid, !members.contains(where: { $0.id == id }), let canonical else { return }
                if streamsMedia == true { streamingPeers.insert(id); if fastMedia == true { fastPeers.insert(id) } }
                members.append(RoomMember(id:id, profile:profile, colorIndex:nextColor, access:access)); nextColor += 1
                send(.welcome(id,doc.tabTitle,canonical,members, streamsMedia: true, fastMedia: true),id)
                broadcast(.roster(members),except:id)
                signal(.ready)
                for (peer,var p) in pointers { p.draft = drafts[peer]?.1; send(.cursor(peer,p),id) }
                return
            }
            guard let idx = members.firstIndex(where:{ $0.id == id }) else { return }
            switch packet {
            case let .profile(p) where p.valid: members[idx].profile = p; broadcast(.roster(members))
            case let .mediaPreview(.edit(tag, edits)) where fastPeers.contains(id) && members[idx].access != .comment:
                guard try displayPreview(edits, author: id, tag: tag) else { return }
                for peer in fastPeers where peer != id { send(.mediaPreview(.commit(id, tag, edits)), peer) }
            case let .edit(tag,edits):
                defer { finishPreview(author: id, tag: tag) }
                guard let base = canonical else { return }
                guard members[idx].access != .comment || edits.onlyComments else { send(.rejected(tag),id); return }
                do {
                    let updated = try edits.applied(to:base)
                    if let incremental = edits.applyingIncremental(to: doc.design, updated: streamingPeers.contains(id) ? updated : nil) {
                        try checkSize(updated, increment:edits)
                        canonical = updated; doc.receiveShared(incremental); commit(edits, submitted: edits, author: id, tag: tag)
                        break
                    }
                    let design = try updated.design()
                    // Older editors send inline pixels. Restore binary leaves before
                    // saving the host snapshot or forwarding it to newer editors.
                    let snapshot = streamingPeers.contains(id) ? updated : try LiveValue.tree(design)
                    try checkSize(snapshot)
                    canonical = snapshot; doc.receiveShared(design); commit(LiveEdits(base,snapshot), submitted: edits, author: id, tag: tag)
                } catch {
                    send(.rejected(tag),id)
                    for peer in fastPeers where peer != id { send(.previewDone(id, tag), peer) }
                }
            case let .cursor(_,p) where validPointer(p) && (p.draft == nil || members[idx].access != .comment):
                receivePointer(p, from:id); broadcast(.cursor(id,p),except:id)
            default: break
            }
        } else if id == hostID {
            switch packet {
            case let .mediaPreview(.welcome(_, _, tree, _, _, _, _)) where phase == .joining:
                lastSetupActivity = Date()
                joiningPreview = try? tree.design()
            case let .mediaPreview(.commit(author, tag, edits)) where phase == .joined && fastPeers.contains(id):
                if author != myID { _ = try displayPreview(edits, author: author, tag: tag) }
            case let .previewDone(author, tag):
                finishPreview(author: author, tag: tag)
            case let .accepted(tag) where phase == .joined && fastPeers.contains(id):
                if let patch = pending.first(where: { $0.0 == tag })?.1 {
                    try handle(.commit(myID, tag, patch), from: id)
                }
            case let .welcome(assigned,title,tree,roster,streamsMedia,fastMedia,_) where phase == .joining:
                let design = try tree.design()
                let libraryPreview = joiningPreview ?? design
                guard roster.allSatisfy({ $0.profile.valid && $0.colorIndex >= 0 }), roster.contains(where: { $0.id == assigned }) else { throw CocoaError(.fileReadCorruptFile) }
                if streamsMedia == true { streamingPeers.insert(id); if fastMedia == true { fastPeers.insert(id) } }
                canonical = tree; joinedDesign = design; myID = assigned; members = roster; doc.receiveShared(design); doc.displayName = String(title.prefix(100)) + (serverSession == nil ? " (shared)" : " (server)"); phase = .joined; joiningPreview = nil
                if let invitation = joinedInvitation, let host = roster.first(where: { $0.id == "host" }) {
                    connections.remember(invitation, title: title, host: host.profile, workspace: design.workspace ?? .design,
                                         access: roster.first(where: { $0.id == assigned })?.access ?? .edit, design: libraryPreview)
                    if let error = connections.error { notice = error }
                }
                broadcastCamera()
                signal(.ready)
                DocumentTabs.shared.refreshTitle(doc)
            case let .roster(list) where phase == .joined:
                guard list.allSatisfy({ $0.profile.valid && $0.colorIndex >= 0 }), Set(list.map(\.id)).count == list.count else { return }
                if let following, !list.contains(where:{ $0.id == following }) { self.following = nil }
                mediaPreviews.removeAll { preview in !list.contains { $0.id == preview.author } };
                drafts = drafts.filter { key,_ in list.contains { $0.id == key } }; draftChanges.send()
                let added = list.contains { member in !members.contains { $0.id == member.id } }
                updateRecipients(list)
                members = list; pointers = pointers.filter { key,_ in list.contains { $0.id == key } }; redraw.send()
                if added { signal(.ready) }
            case let .commit(author,tag,patch) where phase == .joined:
                defer { finishPreview(author: author, tag: tag) }
                guard let base = canonical else { return }
                let tree = try patch.applied(to:base)
                let incremental = joinedDesign.flatMap { patch.applyingIncremental(to: $0, updated: tree) }
                joinedDesign = try incremental ?? tree.design()
                canonical = tree
                // Our first outstanding patch is already visible, followed by all later local input.
                // A matching acknowledgement only advances the canonical revision.
                if author == myID, incremental != nil, pending.first?.0 == tag, pending.first?.1 == patch {
                    pending.removeFirst()
                } else {
                    if author == myID { pending.removeAll { $0.0 == tag } }
                    try rebase()
                }
                applied(author, tag)
            case let .rejected(tag):
                if transfers.waiting[tag] != nil { transfers.waiting[tag] = nil }
                pending.removeAll { $0.0 == tag }; try rebase(); notice = "An edit conflicted with another change and could not be applied."
            case let .cursor(peer,p) where validPointer(p) && peer != myID: receivePointer(p, from:peer)
            default: break
            }
        }
    }
    private func commit(_ edits: LiveEdits, submitted: LiveEdits, author: String, tag: UUID) {
        applied(author, tag)
        if fastPeers.contains(author), edits == submitted {
            // The sender already has every original byte in this transaction.
            send(.accepted(tag), author)
            broadcast(.commit(author, tag, edits), except: author)
        } else { broadcast(.commit(author, tag, edits)) }
    }

    private func displayPreview(_ edits: LiveEdits, author: String, tag: UUID) throws -> Bool {
        guard let canonical, let base = document?.design,
              mediaPreviews.count < 64, !mediaPreviews.contains(where: { $0.author == author && $0.tag == tag }),
              let next = try? edits.applied(to: canonical).design() else { return false }
        var boards: [UUID: RoomDraft] = [:]
        // Derive only the fields changed by the incoming transaction. Other local
        // edits, including unacknowledged guest moves, stay visible and editable.
        let prior = hosting ? base : try joinedDesign ?? canonical.design()
        for board in next.boards {
            guard let previous = prior.boards.first(where: { $0.id == board.id }), previous != board,
                  base.boards.contains(where: { $0.id == board.id }) else { continue }
            boards[board.id] = try RoomDraft(from: previous, to: board)
        }
        let key = RoomTransfers.Key(author: author, tag: tag)
        if transfers.receiving[key] == nil {
            // An older peer may only have sent a thumbnail.
            transfers.receiving[key] = []
        }
        mediaPreviews.append(MediaPreview(author: author, tag: tag, boards: boards))
        draftChanges.send()
        return true
    }

    private func finishPreview(author: String, tag: UUID) {
        let key = RoomTransfers.Key(author: author, tag: tag)
        if transfers.receiving[key] != nil {
            transfers.receiving[key] = nil
            redraw.send()
        }
        guard mediaPreviews.contains(where: { $0.author == author && $0.tag == tag }) else { return }
        mediaPreviews.removeAll { $0.author == author && $0.tag == tag }
        draftChanges.send()
    }

    private func rebase() throws {
        guard var tree = canonical else { return }
        var visible = try joinedDesign ?? tree.design()
        for (_,op) in pending {
            let candidate = try op.applied(to:tree)
            if let valid = op.applyingIncremental(to: visible, updated: candidate) ?? (try? candidate.design()) { tree = candidate; visible = valid }
        }
        document?.receiveShared(visible)
    }
    private func checkSize(_ tree: LiveValue, increment: LiveEdits? = nil) throws {
        // A patch is an upper bound on the added JSON bytes. Measure the complete
        // snapshot again only near the limit or after a structural change.
        if let increment { sizeEstimate += try RoomMedia().encoder().encode(increment).count }
        if increment == nil || sizeEstimate >= 60 << 20 {
            let actual = try RoomMedia().encoder().encode(tree).count
            guard actual < 60 << 20 else { throw CocoaError(.fileReadTooLarge) }
            sizeEstimate = actual
        }
    }
    func local(_ previous: Design, _ next: Design) {
        guard hosting || phase == .joined else { return }
        do {
            if let base = canonical,
               let patch = try LiveEdits.movement(previous, next) ?? LiveEdits.typing(previous, next)
                    ?? LiveEdits.layerChanges(previous, next) {
                if hosting {
                    let updated = try patch.applied(to:base)
                    try checkSize(updated, increment:patch); canonical = updated
                }
                submit(patch, in: next)
                return
            }
            let after = try LiveValue.tree(next)
            let edits = LiveEdits(try LiveValue.tree(previous),after)
            guard !edits.changes.isEmpty else { return }
            try checkSize(after)
            if hosting { canonical = after }
            submit(edits, in: next)
        } catch {
            if serverSession != nil { serverFailed(allowRetry: false) }
            else { stop("This edit exceeded the session limits. Your changes are still in the local document.") }
        }
    }
    private func submit(_ edits: LiveEdits, in design: Design) {
        guard !hosting || members.count > 1 else { return }
        let parts = edits.transferParts(in: design)
        if !parts.isEmpty {
            var recipients = transfers.capable
            if !hosting { recipients.insert(myID) } // Also wait for the authoritative commit.
            if !recipients.isEmpty {
                let tags = parts.map { $0.0.tag }
                for tag in tags { transfers.waiting[tag] = recipients }
                expireTransfers(tags, from: myID)
            }
            signal(.begin(parts.map { $0.0 }))
        }
        func enqueue(_ tag: UUID, _ patch: LiveEdits) {
            if hosting { broadcast(.commit(myID, tag, patch)) }
            else { pending.append((tag, patch)); send(.edit(tag, patch), hostID) }
        }
        if parts.isEmpty { enqueue(UUID(), edits) }
        else { for (part, patch) in parts { enqueue(part.tag, patch) } }
    }

    private func updateRecipients(_ roster: [RoomMember]) {
        let active = Set(roster.map(\.id))
        let interrupted = transfers.receiving.keys.contains { !active.contains($0.author) }
        transfers.retain(active)
        if interrupted {
            notice = "A teammate disconnected before the transfer finished. Some items may be missing."
        }
    }

    private func signal(_ signal: RoomTransferSignal) {
        guard connected, let board = document?.design.boards.first else { return }
        let pointer = RoomPointer(page: board.id, transfer: signal)
        if hosting { broadcast(.cursor(myID, pointer)) }
        else { send(.cursor(myID, pointer), hostID) }
    }

    private func applied(_ author: String, _ tag: UUID) {
        if author == myID { acknowledge(myID, tag) }
        else if transfers.receiving[.init(author: author, tag: tag)] != nil { signal(.applied(tag)) }
    }

    // A stalled client must not leave an overlay or a delivery receipt alive
    // indefinitely. A timeout only clears transient UI, never a pending edit.
    private func expireTransfers(_ tags: [UUID], from peer: String) {
        let token = generation
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(300))
            guard let self, self.generation == token else { return }
            var expired = false
            for tag in tags {
                if peer == self.myID {
                    guard self.transfers.waiting[tag] != nil else { continue }
                    self.transfers.waiting[tag] = nil
                } else {
                    guard self.transfers.receiving[.init(author: peer, tag: tag)] != nil else { continue }
                    self.finishPreview(author: peer, tag: tag)
                }
                expired = true
            }
            if expired { self.notice = "Transfer still unconfirmed. Check that everyone has the latest changes." }
        }
    }

    private func acknowledge(_ peer: String, _ tag: UUID) {
        guard var waiting = transfers.waiting[tag], waiting.remove(peer) != nil else { return }
        transfers.waiting[tag] = waiting.isEmpty ? nil : waiting
    }

    private func profileChanged(_ p: StudioIdentity) {
        if hosting { if !members.isEmpty { members[0].profile = p }; broadcast(.roster(members)) }
        else if phase == .joined { send(.profile(p),hostID) }
    }
    private func validPointer(_ p: RoomPointer) -> Bool {
        guard p.camera?.valid != false, (p.selection?.count ?? 0) <= 8192, (p.draft?.updates.count ?? 0) <= 8192 else { return false }
        guard let point = p.point else { return true }
        return abs(point.x) < 1e10 && abs(point.y) < 1e10
    }
    private func receivePointer(_ p: RoomPointer, from peer: String) {
        if let signal = p.transfer {
            guard let member = members.first(where: { $0.id == peer }) else { return }
            switch signal {
            case .ready: transfers.capable.insert(peer)
            case .applied(let tag): acknowledge(peer, tag)
            case .begin(let parts) where member.access != .comment:
                guard transfers.begin(parts, from: peer) else { return }
                expireTransfers(parts.map(\.tag), from: peer)
                redraw.send()
            case let .preview(tag, edits) where serverSession != nil && transfers.receiving[.init(author: peer, tag: tag)] != nil:
                _ = try? displayPreview(edits, author: peer, tag: tag)
            default: break
            }
            return
        }
        let prior = pointers[peer]
        let changed = prior?.camera != p.camera
        var pointer = p
        pointer.draft = nil
        pointers[peer] = pointer
        if let draft = p.draft {
            drafts[peer] = draft.updates.isEmpty ? nil : (p.page, draft)
            draftChanges.send()
        } else if let old = drafts[peer], old.0 != p.page {
            drafts[peer] = nil; draftChanges.send()
        }
        if following == peer, changed, let camera = p.camera { followUpdates.send(camera) }
        if prior?.page != p.page || prior?.point != p.point || prior?.selection != p.selection { redraw.send() }
    }
    func follow(_ peer: String?) {
        guard let peer, peer != myID, members.contains(where: { $0.id == peer }) else {
            if following != nil { following = nil }
            return
        }
        following = peer
        if let camera = pointers[peer]?.camera { followUpdates.send(camera) }
    }
    func movedCamera(_ camera: RoomCamera) {
        guard camera.valid, localCamera != camera else { return }
        localCamera = camera
        guard connected else { return }
        let last = pointers[myID]
        schedulePresence(RoomPointer(page: camera.page, point: last?.page == camera.page ? last?.point : nil, camera: camera))
    }
    // Share one 60 Hz budget for mouse and camera motion. Store the latest
    // sample immediately so selections and drag previews can flush it too.
    private func schedulePresence(_ pointer: RoomPointer) {
        var sample = pointer
        if pointers[myID]?.page == pointer.page { sample.selection = pointers[myID]?.selection }
        pointers[myID] = sample
        let remaining = 1.0 / 60 - (CACurrentMediaTime() - lastPresence)
        guard remaining > 0 else { publish(pointer); return }
        guard presenceTimer == nil else { return }
        let timer = Timer(timeInterval: remaining, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.connected, let latest = self.pointers[self.myID] else { return }
                self.publish(latest)
            }
        }
        presenceTimer = timer
        RunLoop.main.add(timer, forMode: .common)
    }
    private func broadcastCamera() {
        guard connected, let camera = localCamera else { return }
        let last = pointers[myID]
        let p = RoomPointer(page:camera.page, point:last?.page == camera.page ? last?.point : nil, camera:camera)
        publish(p)
    }
    func select(_ ids: Set<UUID>, page: UUID) {
        guard selectionPage != page || selected != ids else { return }
        selectionPage = page; selected = ids
        guard connected else { return }
        publish(RoomPointer(page:page, point:pointers[myID].flatMap { $0.page == page ? $0.point : nil }, camera:localCamera))
    }
    func showDraft(_ draft: RoomDraft, page: UUID) {
        guard connected, !commentOnly else { return }
        guard !draft.updates.isEmpty || drafts[myID] != nil else { return }
        drafts[myID] = draft.updates.isEmpty ? nil : (page,draft)
        publish(RoomPointer(page:page, point:pointers[myID].flatMap { $0.page == page ? $0.point : nil }, camera:localCamera, draft:draft))
    }
    func preview(on page: Artboard) -> Artboard? {
        var result: Artboard?
        for preview in mediaPreviews {
            if let draft = preview.boards[page.id], let next = draft.applying(to: result ?? page) { result = next }
        }
        for member in members where member.id != myID {
            if let (id,draft) = drafts[member.id], id == page.id, let next = draft.applying(to:result ?? page) { result = next }
        }
        return result
    }
    private func publish(_ pointer: RoomPointer) {
        presenceTimer?.invalidate(); presenceTimer = nil
        lastPresence = CACurrentMediaTime()
        var p = pointer
        p.selection = p.page == selectionPage ? (selected.count <= 8192 ? selected : Set(selected.prefix(8192))) : nil
        var stored = p; stored.draft = nil; pointers[myID] = stored
        if hosting { broadcast(.cursor(myID,p)) } else { send(.cursor(myID,p),hostID) }
    }
    func point(_ position: CGPoint?, page: UUID) {
        guard connected else { return }
        let last = pointers[myID]
        guard last?.page != page || last?.point != position || last?.camera != localCamera else { return }
        let p = RoomPointer(page: page, point: position, camera: localCamera)
        if position == nil { publish(p) } else { schedulePresence(p) }
    }
}
