import XCTest
@testable import CreativeRoom

final class ProjectServerTests: XCTestCase {
    func testConnectionValidation() throws {
        let key = UUID().uuidString
        func advertised(_ address: String) -> URL? {
            ServerLibrary(serverID: UUID(), folders: [], projects: [], publicURL: address, publicStatus: "online").publicOrigin
        }
        XCTAssertEqual(advertised("https://studio.example.test/")?.absoluteString, "https://studio.example.test")
        XCTAssertNil(advertised("https://user:secret@studio.example.test"))
        XCTAssertNil(advertised("https://studio.example.test/path"))
        XCTAssertNil(advertised("http://127.0.0.1"))
        for url in ["http://example.test", "https://user@example.test", "https://example.test/key",
                    "https://example.test?key=test", "file:///tmp", "http://localhost.example.test"] {
            XCTAssertThrowsError(try ProjectServer(address: url, token: key))
        }
        XCTAssertThrowsError(try ProjectServer(address: "https://example.test", token: key + "\nheader"))
        XCTAssertEqual(try ProjectServer(address: "https://example.test/", token: key).address.absoluteString, "https://example.test")
    }

    @MainActor func testServerEditingAndRecovery() async throws {
        let directory = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().appending(path: "Server")
        let node = ["/usr/local/bin/node", "/opt/homebrew/bin/node"].first { FileManager.default.isExecutableFile(atPath: $0) }
        guard let node, FileManager.default.fileExists(atPath: directory.appending(path: "node_modules/ws").path) else {
            throw XCTSkip("Install Node 24+ and run npm ci in Server to test the live server.")
        }
        let temp = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        let key = UUID().uuidString
        func launch(_ port: Int) throws -> (Process, Int) {
            let task = Process(), pipe = Pipe()
            task.executableURL = URL(fileURLWithPath: node)
            task.arguments = ["server.js"]
            task.currentDirectoryURL = directory
            task.environment = ["CR_DATA": temp.path, "CR_TOKENS": key, "PORT": String(port), "CR_PUBLIC_URL": "https://studio.example.test"]
            task.standardOutput = pipe
            try task.run()
            let line = String(decoding: pipe.fileHandleForReading.availableData, as: UTF8.self)
            guard let number = line.split(whereSeparator: \.isWhitespace).last.flatMap({ Int($0) }) else {
                if task.isRunning { task.terminate() }
                throw ServerFailure("Test server failed to start.")
            }
            return (task, number)
        }
        var (task, port) = try launch(0)
        let a = RoomDocument(), b = RoomDocument(), c = RoomDocument()
        defer {
            for doc in [a,b,c] { doc.room.stop() }
            if task.isRunning { task.terminate() }
            task.waitUntilExit()
            try? FileManager.default.removeItem(at: temp)
        }
        let address = "http://127.0.0.1:\(port)"
        let server = try ProjectServer(address: address, token: key)
        do {
            _ = try await ProjectServer(address: address, token: UUID().uuidString).projects()
            XCTFail("Accepted a different key")
        } catch is ServerFailure {}
        let initial = DesignWorkspace.slides.newDocument()
        let project = try await server.create("Deck", design: initial)
        let listed = try await server.projects()
        XCTAssertEqual(listed.first?.workspace, .slides)
        func wait(_ description: String, _ condition: () -> Bool) async throws {
            let deadline = Date().addingTimeInterval(8)
            while !condition() {
                guard Date() < deadline else {
                    throw ServerFailure(description + " " + [a,b,c].compactMap { $0.room.notice }.joined())
                }
                try await Task.sleep(for: .milliseconds(15))
            }
        }
        for doc in [a,b,c] {
            doc.room.profile = StudioProfile(defaults: UserDefaults(suiteName: key)!, system: .init(name: "Test", username: "test", photo: nil))
        }
        try a.room.open(server: server, project: project)
        try b.room.open(server: server, project: project)
        try await wait("Join") { a.room.members.count == 2 && b.room.members.count == 2 }
        XCTAssertEqual(a.design, initial)
        XCTAssertFalse(a.isDocumentEdited)
        var first = a.design, second = b.design
        first.boards[0].layers[1].x += 23
        second.boards[0].name = "Team"
        a.replace(with: first)
        b.replace(with: second)
        try await wait("Merge") {
            !a.room.savingToServer && !b.room.savingToServer && a.design == b.design &&
            a.design.boards[0].name == "Team" && a.design.boards[0].layers[1].x == first.boards[0].layers[1].x
        }
        a.room.point(CGPoint(x: 15, y: 20), page: initial.boards[0].id)
        try await wait("Presence") { b.room.pointers[a.room.myID]?.point?.x == 15 }
        var annotated = a.design
        var thread = CanvasThread(at: .zero, scene: annotated.boards[0].scene)
        let voice = VoiceNote(audio: Data(repeating: 57, count: 120_000), duration: 6)
        XCTAssertTrue(thread.post("Listen", voiceNote: voice))
        annotated.boards[0].comments = [thread]
        a.replace(with: annotated)
        try await wait("Voice comment") { !a.room.savingToServer && b.design == annotated }
        try await wait("Peer feedback") { a.room.transfers.capable.contains(b.room.myID) }
        let pages = try transferPages()
        var full = annotated
        full.boards[0].layers += pages
        var announced = false, partial = false, preview = false
        let activity = b.room.$transfers.sink { state in
            if state.receiving.count == 2 && b.design == annotated {
                let frames = state.receiving.values.flatMap { $0 }.map(\.rect)
                announced = frames.contains(pages[0].rect) && frames.contains(pages[2].rect)
            }
        }
        let layers = b.$design.sink { design in
            if design.boards[0].layers.last?.id == pages[1].id {
                partial = true
                XCTAssertTrue(design.hasReadableStructure)
            }
        }
        let thumbnails = b.room.draftChanges.sink {
            if let board = b.room.preview(on: b.design.boards[0]),
               let bytes = board.layers.first(where: { $0.id == pages[1].id })?.paint?.imageData,
               bytes.count < (pages[1].paint?.imageData?.count ?? 0), NSImage(data: bytes) != nil { preview = true }
        }
        defer { activity.cancel(); layers.cancel(); thumbnails.cancel() }
        a.replace(with: full)
        XCTAssertEqual(a.room.transfers.waiting.count, 2)
        try await wait("Both pages applied") {
            !a.room.savingToServer && a.room.transfers.waiting.isEmpty && b.room.transfers.receiving.isEmpty && b.design == full
        }
        XCTAssertTrue(announced)
        XCTAssertTrue(preview)
        XCTAssertTrue(partial)
        let original = try await server.download(project.id)
        XCTAssertEqual(original.boards[0].layers, full.boards[0].layers)
        // Drop the sender between the announcement and the next page.
        let incomplete = RoomTransferPart(tag: UUID(), boxes: [.init(page: full.boards[0].id, rect: pages[0].rect)])
        let signal = RoomPointer(page: full.boards[0].id, transfer: .begin([incomplete]))
        a.room.serverSession?.send(.cursor(a.room.myID, signal))
        try await wait("Interrupted page announced") { b.room.transfers.receiving.count == 1 }
        a.room.stop()
        try await wait("Departure") { b.room.members.count == 1 }
        XCTAssertTrue(b.room.transfers.receiving.isEmpty)
        XCTAssertNotNil(b.room.notice)
        XCTAssertEqual(b.design, full)
        var next = b.design
        next.boards[0].addSlide()
        b.replace(with: next)
        try await wait("Save") { !b.room.savingToServer }
        b.room.stop()
        try c.room.open(server: server, project: project)
        try await wait("Reopen") { c.room.connected }
        XCTAssertEqual(c.design, next)
        let previousID = c.room.myID
        task.terminate()
        task.waitUntilExit()
        task = try launch(port).0
        try await wait("Reconnect") { c.room.connected && c.room.myID != previousID }
        XCTAssertEqual(c.design, next)
        task.terminate()
        // Make another edit before the reader can deliver the disconnect.
        next.boards[0].name = "Unsynced"
        c.replace(with: next)
        try await wait("Recovery") { !c.room.running }
        XCTAssertTrue(c.isDocumentEdited)
        XCTAssertEqual(c.design, next)
        task.waitUntilExit()
        task = try launch(port).0
        let firstMac = ProjectLibrary(root: temp.appending(path: "First"))
        let secondMac = ProjectLibrary(root: temp.appending(path: "Second"))
        let privateFolder = try firstMac.createProject("Private")
        _ = try firstMac.createDesign("Old", in: privateFolder)
        let one = ServerSync(library: firstMac), two = ServerSync(library: secondMac)
        try await one.connect(server, remember: false)
        let team = try firstMac.createProject("Studio")
        one.share(team, folder: true)
        try await wait("Empty folder") { one.status(team) == "Synced up" }
        let file = try firstMac.createDesign("Poster", in: team)
        one.share(file)
        try await wait("Upload") { one.status(file) == "Synced up" }
        let catalog = try await server.library()
        XCTAssertEqual(catalog.folders.map(\.title), ["Studio"])
        XCTAssertEqual(catalog.projects.count, 2)
        XCTAssertFalse(catalog.projects.contains { $0.title == "Old" })
        let poster = try XCTUnwrap(catalog.projects.first { $0.title == "Poster" })
        XCTAssertEqual(poster.folderID, catalog.folders.first?.id)
        try await two.connect(server, remember: false)
        let other = secondMac.root.appending(path: "Studio/Poster.creativeroom")
        try await wait("Download") { two.status(other) == "Synced up" }
        let left = RoomDocument(), right = RoomDocument()
        defer {
            one.close(left); two.close(right)
            left.room.stop(); right.room.stop()
        }
        for (document, url, sync) in [(left, file, one), (right, other, two)] {
            document.room.profile = a.room.profile
            document.fileType = document.design.nativeType.identifier
            document.fileURL = url
            document.loadTemplate(try Design.decode(Data(contentsOf: url)))
            sync.attach(document)
        }
        try await wait("Two linked editors") { left.room.members.count == 2 && right.room.members.count == 2 }
        var edited = left.design
        edited.boards[0].name = "Together"
        left.replace(with: edited)
        XCTAssertNotEqual(one.status(file), "Synced up")
        try await wait("Local mirrors") {
            one.status(file) == "Synced up" && two.status(other) == "Synced up" && right.design == edited
        }
        for url in [file, other] { XCTAssertEqual(try Design.decode(Data(contentsOf: url)), edited) }
        let teamCopy = try await server.download(poster.id)
        XCTAssertEqual(teamCopy, edited)
        task.terminate()
        task.waitUntilExit()
        try await wait("Offline") { !left.room.running && !right.room.running }
        edited.boards[0].name = "Offline"
        left.replace(with: edited)
        one.flush(left)
        XCTAssertEqual(try Design.decode(Data(contentsOf: file)), edited)
        XCTAssertNotEqual(one.status(file), "Synced up")
        task = try launch(port).0
        one.refresh()
        try await wait("Offline save") { one.status(file) == "Synced up" && left.room.connected }
        two.refresh()
        try await wait("Offline pull") { right.room.connected && right.design == edited }
        let saved = try await server.download(poster.id)
        XCTAssertEqual(saved, edited)
        // Simulate a divergent edit on a closed Mac while the other keeps editing.
        two.close(right)
        right.room.stop()
        var isolated = edited
        isolated.boards[0].name = "Keep this too"
        try isolated.encoded().write(to: other, options: .atomic)
        edited.boards[0].name = "Newer team version"
        left.replace(with: edited)
        try await wait("Online change") { !left.room.savingToServer && one.status(file) == "Synced up" }
        two.refresh()
        let alternate = other.deletingLastPathComponent().appending(path: "Poster (offline copy).creativeroom")
        try await wait("Divergent copies") { two.status(alternate) == "Synced up" && two.status(other) == "Synced up" }
        XCTAssertEqual(try Design.decode(Data(contentsOf: alternate)), isolated)
        XCTAssertEqual(try Design.decode(Data(contentsOf: other)), edited)
        XCTAssertFalse(try XCTUnwrap(two.link(other)).contains(key))
        XCTAssertEqual(two.link(other), "https://studio.example.test/#" + poster.id)
        XCTAssertEqual(two.server?.address.absoluteString, address)
        let restored = ServerSync(library: secondMac)
        try await restored.connect(server, remember: false)
        try await wait("Reload index") { restored.status(other) == "Synced up" }
        XCTAssertEqual(try secondMac.files(in: other.deletingLastPathComponent()).count, 2)
    }
}


// Two independent imported pages. Neither may arrive without its child.
func transferPages() throws -> [Layer] {
    let bitmap = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 512, pixelsHigh: 512,
        bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
        colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 32))
    memset(try XCTUnwrap(bitmap.bitmapData), 255, bitmap.bytesPerRow * bitmap.pixelsHigh)
    let tiff = try XCTUnwrap(bitmap.tiffRepresentation(using: .none, factor: 1))
    var pages = [Layer]()
    for x in [100.0, 700.0] {
        let page = Layer(kind: .frame, name: "Page", x: x, y: 42, width: 550, height: 800)
        var image = Layer(kind: .image, name: "Illustration", x: 10, y: 20, width: 400, height: 400)
        image.parentID = page.id
        image.imageData = tiff
        image.migrateImageFill()
        pages += [page, image]
    }
    return pages
}
