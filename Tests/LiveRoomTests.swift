import XCTest
@testable import CreativeRoom

final class LiveRoomTests: XCTestCase {

    @MainActor func testPeerEditingTrace() async throws {
        guard CanvasPerformanceTests.enabled else { throw XCTSkip("Opt-in peer benchmark") }
        let host = RoomDocument(), guest = RoomDocument()
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let suite = UUID().uuidString, prefs = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer {
            guest.room.stop(); host.room.stop()
            prefs.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: directory)
        }
        for doc in [host, guest] {
            doc.room.connections = SharedRoomLibrary(directory: directory.appendingPathComponent(doc.session.uuidString))
            doc.room.profile = StudioProfile(defaults: prefs, system: StudioIdentity(name: "Test", username: "test", photo: nil))
        }
        func waitFor(_ condition: () -> Bool) async throws {
            let end = CACurrentMediaTime() + 25
            while !condition() {
                guard CACurrentMediaTime() < end else { throw CocoaError(.coderInvalidValue) }
                try await Task.sleep(for: .microseconds(200))
            }
        }
        var initial = Design()
        initial.boards[0].layers = (0..<480).map { i in
            Layer(kind: .rectangle, name: "Item \(i)", x: Double(i), y: 0, width: 40, height: 30)
        }
        host.loadTemplate(initial); host.room.start()
        try await waitFor { host.room.invite != nil }
        guest.room.start(invitation: try XCTUnwrap(host.room.invite.flatMap(RoomInvitation.init)))
        try await waitFor { guest.design == initial }
        for mode in ["move", "resize", "style"] {
            var times = [Double]()
            for i in 1...32 {
                var next = guest.design
                switch mode {
                case "move": next.boards[0].layers[479].y = Double(i)
                case "resize": next.boards[0].layers[479].width = 40 + Double(i)
                default: next.boards[0].layers[479].opacity = Double(i) / 40
                }
                let start = CACurrentMediaTime()
                guest.replace(with: next)
                try await waitFor { host.design.boards[0].layers[479] == next.boards[0].layers[479] }
                times.append((CACurrentMediaTime() - start) * 1000)
            }
            let warm = times.dropFirst(2).sorted()
            print("PEER_TRACE \(mode) median=\(warm[15]) p95=\(warm[28]) ms")
            XCTAssertEqual(host.design, guest.design)
        }
    }

    func testQueuedMotionRetainsDraftAndFinalPosition() throws {
        let page = UUID(), id = UUID()
        var draft = RoomDraft()
        draft.updates = [.pose(id, CGRect(x: 25, y: 35, width: 50, height: 60), nil)]
        let waiting = PeerProcess.PendingCursor(RoomPointer(page: page, point: .zero, draft: draft))
        let last = CGPoint(x: 50, y: 80)
        XCTAssertTrue(waiting.replace(with: RoomPointer(page: page, point: last, selection: [id])))
        XCTAssertFalse(waiting.replace(with: RoomPointer(page: UUID(), point: nil)))
        let sample = try XCTUnwrap(waiting.take())
        XCTAssertEqual(sample.point, last)
        XCTAssertEqual(sample.selection, [id])
        XCTAssertEqual(sample.draft?.updates.count, 1)
        XCTAssertFalse(waiting.replace(with: sample))
        let clearing = PeerProcess.PendingCursor(sample)
        XCTAssertTrue(clearing.replace(with: RoomPointer(page: page, point: nil, draft: RoomDraft())))
        XCTAssertTrue(clearing.take()?.draft?.updates.isEmpty == true)
    }

    func testBatchedGeometryAndLayerDiffMatchSnapshot() throws {
        var original = Design()
        original.boards[0].layers = (0..<24).map { i in
            Layer(kind: .rectangle, name: "Layer", x: Double(i), y: 10, width: 50, height: 25, rotation: 15)
        }
        let base = try LiveValue.tree(original)
        var moved = original
        for i in moved.boards[0].layers.indices {
            moved.boards[0].layers[i].x += 12
            moved.boards[0].layers[i].width += 5
            moved.boards[0].layers[i].rotation = nil
        }
        let patch = try XCTUnwrap(LiveEdits.movement(original, moved))
        XCTAssertEqual(try patch.applied(to: base), try LiveValue.tree(moved))
        XCTAssertEqual(patch.applyingIncremental(to: original), moved)
        let draft = try RoomDraft(from: original.boards[0], to: moved.boards[0])
        XCTAssertEqual(draft.applying(to: original.boards[0]), moved.boards[0])
        var invalid = moved
        invalid.boards[0].layers[0].width = -1
        XCTAssertNil(try RoomDraft(from: original.boards[0], to: invalid.boards[0]).applying(to: original.boards[0]))
        XCTAssertNil(LiveEdits.movement(original, invalid)?.applyingIncremental(to: original))

        moved.boards[0].layers[4].setFills([LayerPaint("FA8072")])
        let paint = try XCTUnwrap(LiveEdits.layerChanges(original, moved))
        let updated = try paint.applied(to: base)
        XCTAssertEqual(updated, try LiveValue.tree(moved))
        XCTAssertEqual(paint.applyingIncremental(to: original, updated: updated), moved)
        moved.boards[0].layers.reverse()
        moved.boards[0].layers.removeLast()
        moved.boards[0].layers.append(Layer(kind: .ellipse, name: "New", x: 0, y: 0, width: 10, height: 10))
        let structural = try XCTUnwrap(LiveEdits.layerChanges(original, moved))
        XCTAssertEqual(try structural.applied(to: base), try LiveValue.tree(moved))
        moved.boards[0].name += " changed"
        XCTAssertNil(try LiveEdits.layerChanges(original, moved))
    }

    func testEditsAndSelectiveUndoPreserveIndependentChanges() throws {
        var base = Design()
        let a = Layer(kind:.rectangle,name:"Card",x:10,y:20,width:30,height:40)
        let b = Layer(kind:.rectangle,name:"Title",x:0,y:0,width:40,height:20)
        base.boards[0].layers = [a,b]
        var left = base, right = base
        left.boards[0].layers[0].name = "Portrait"
        left.boards[0].layers.reverse()
        right.boards[0].layers[0].x = 75
        let extra = Layer(kind:.rectangle,name:"New",x:0,y:0,width:20,height:20)
        right.boards[0].layers.append(extra)
        let old = try LiveValue.tree(base), l = try LiveValue.tree(left), r = try LiveValue.tree(right)
        let merged = try LiveEdits(old,l).applied(to:r)
        let layers = try merged.design().boards[0].layers
        XCTAssertEqual(layers.map(\.id),[b.id,a.id,extra.id])
        XCTAssertEqual(layers[1].x,75); XCTAssertEqual(layers[1].name,"Portrait")
        let undone = try LiveEdits(l,old).applied(to:merged,matching:l).design()
        XCTAssertEqual(undone,right)
        var deleted = base; deleted.boards[0].layers.removeFirst()
        XCTAssertEqual(try LiveEdits(old,l).applied(to:LiveValue.tree(deleted)).design(),deleted)
    }

    func testRichTypingSendsOnlyChangedLayerFieldsAndKeepsCharacterColors() throws {
        let layer = Layer(kind: .text, name: "Title", x: 0, y: 0, width: 80, height: 40, text: "A")
        var base = Design()
        base.boards[0].layers = [layer]
        var edited = base
        edited.boards[0].layers[0].readRichText(NSAttributedString(string: "AB", attributes: [.foregroundColor: NSColor.red]))
        let patch = try XCTUnwrap(LiveEdits.typing(base, edited))
        XCTAssertEqual(patch.changes.map { $0.path.last }, [.field("text"), .field("textRuns")])
        XCTAssertEqual(patch.applyingTyping(to: base), edited)
        XCTAssertEqual(try patch.applied(to: LiveValue.tree(base)).design(), edited)
    }

    func testConcurrentFirstCommentsMergeByID() throws {
        let initial = Design()
        func adding(_ body: String) -> Design {
            var next = initial
            var thread = CanvasThread(at:.zero,scene:initial.boards[0].scene)
            _ = thread.post(body)
            _ = next.boards[0].saveComment(thread)
            return next
        }
        let base = try LiveValue.tree(initial)
        let left = try LiveValue.tree(adding("First"))
        let right = try LiveValue.tree(adding("Second"))
        let merged = try LiveEdits(base,left).applied(to:right)
        XCTAssertEqual(try merged.design().boards[0].comments?.count,2)
        XCTAssertEqual(try LiveEdits(left,base).applied(to:merged,matching:left),right)
    }

    func testProfileIsLocalAndResetUsesMacDefaults() throws {
        let key = UUID().uuidString, prefs = try XCTUnwrap(UserDefaults(suiteName:key))
        defer { prefs.removePersistentDomain(forName:key) }
        let mac = StudioIdentity(name:"Local Mac",username:"mac",photo:nil)
        let profile = StudioProfile(defaults:prefs,system:mac)
        XCTAssertEqual(profile.identity,mac)
        let other = StudioIdentity(name:"Designer",username:"design",photo:nil)
        profile.save(other)
        XCTAssertEqual(StudioProfile(defaults:prefs,system:mac).identity,other)
        profile.save(mac)
        XCTAssertEqual(StudioProfile(defaults:prefs,system:mac).identity,mac)
        XCTAssertNil(RoomInvitation("https://example.com"))
    }

    @MainActor func testThreeEditorsShareEditsPresenceAndSessionLifetime() async throws {
        func until(_ message: @autoclosure () -> String, _ condition: () -> Bool) async throws {
            let limit = Date().addingTimeInterval(25)
            while !condition() && Date() < limit { try await Task.sleep(for:.milliseconds(25)) }
            if !condition() { XCTFail(message()); throw CocoaError(.coderInvalidValue) }
        }
        let host = RoomDocument(), a = RoomDocument(), b = RoomDocument(), reviewer = RoomDocument()
        let docs = [host,a,b,reviewer]
        let storage = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: storage) }
        for doc in docs { doc.room.connections = SharedRoomLibrary(directory: storage.appendingPathComponent(doc.session.uuidString)) }
        let key = UUID().uuidString, prefs = try XCTUnwrap(UserDefaults(suiteName:key))
        defer { docs.forEach { $0.room.stop() }; prefs.removePersistentDomain(forName:key) }
        for (i,doc) in docs.enumerated() {
            doc.room.profile = StudioProfile(defaults:prefs,system:StudioIdentity(name:"Tester \(i)",username:"user\(i)",photo:nil))
        }
        var initial = Design()
        initial.boards[0].layers = [Layer(kind:.rectangle,name:"Card",x:0,y:0,width:100,height:50)]
        host.loadTemplate(initial); host.room.start()
        try await until("Host invitation not ready: \(host.room.phase), \(host.room.notice ?? "no error")") { host.room.invite != nil }
        let invite = try XCTUnwrap(host.room.invite.flatMap(RoomInvitation.init))
        let commentLink = try XCTUnwrap(host.room.commentInvite.flatMap(RoomInvitation.init))
        XCTAssertNotEqual(invite.secret, commentLink.secret)
        a.room.start(invitation:invite); b.room.start(invitation:invite); reviewer.room.start(invitation:commentLink)
        try await until("Guests did not synchronize: \(a.room.notice ?? "")") {
            docs.allSatisfy { $0.room.members.count == 4 && $0.design == initial }
        }
        XCTAssertEqual(Set(a.room.members.map(\.colorIndex)).count,4)
        XCTAssertTrue(reviewer.room.commentOnly)
        XCTAssertFalse(a.room.commentOnly)
        var forbidden = initial
        forbidden.boards[0].layers.removeAll()
        reviewer.replace(with:forbidden)
        XCTAssertEqual(reviewer.design, initial)
        // Exercise the host check independently of the local editor's guard.
        reviewer.room.local(initial,forbidden)
        try await until("Host did not reject a design change from a commenter") { reviewer.room.notice != nil }
        XCTAssertEqual(host.design,initial)
        var commented = initial
        var thread = CanvasThread(at:CGPoint(x:10,y:10),scene:initial.boards[0].scene)
        XCTAssertTrue(thread.post("Adjust the spacing here"))
        _ = commented.boards[0].saveComment(thread)
        reviewer.replace(with:commented)
        try await until("Review comment not shared") { docs.allSatisfy { $0.design == commented } }
        let voice = try sampleVoiceNote()
        XCTAssertTrue(thread.post("Including on mobile", voiceNote: voice))
        _ = commented.boards[0].saveComment(thread)
        reviewer.replace(with:commented)
        try await until("Reply not shared") { docs.allSatisfy { $0.design == commented } }
        for doc in docs {
            let received = try XCTUnwrap(doc.design.boards[0].comments?.first?.messages.last?.voiceNote)
            XCTAssertEqual(try received.player().duration, voice.duration, accuracy: 0.01)
        }

        var editA = a.design, editB = b.design
        editA.boards[0].layers[0].name = "Guest A"
        editB.boards[0].layers[0].x = 123
        a.replace(with:editA); b.replace(with:editB)
        try await until("Concurrent edits did not converge") {
            docs.allSatisfy { $0.design.boards[0].layers[0].name == "Guest A" && $0.design.boards[0].layers[0].x == 123 }
        }
        // Drive real AppKit gestures. Other peers see the draft, but their saved document
        // remains unchanged until mouse-up. Cancel clears it without a compensating edit.
        let canvas = DrawingView(frame:CGRect(x:0,y:0,width:600,height:400))
        let window = NSWindow(contentRect:canvas.bounds,styleMask:[.borderless],backing:.buffered,defer:false)
        window.contentView = canvas
        canvas.liveRoom = a.room; canvas.board = a.design.boards[0]; canvas.scale = 1; canvas.needsFit = false
        canvas.commit = { board in var design = a.design; design.boards[0] = board; a.replace(with:design) }
        let card = canvas.board.layers[0], page = canvas.board.id
        canvas.selection = [card.id]
        try await until("Selection missing while pointer is stationary") { b.room.pointers[a.room.myID]?.selection == [card.id] }
        func mouse(_ type: NSEvent.EventType, _ x: CGFloat, _ y: CGFloat) throws -> NSEvent {
            try XCTUnwrap(NSEvent.mouseEvent(with:type,location:canvas.convert(CGPoint(x:300+x,y:190+y),to:nil),
                modifierFlags:[],timestamp:0,windowNumber:window.windowNumber,context:nil,eventNumber:1,clickCount:1,pressure:0))
        }
        func arrow(_ code: UInt16, repeats: Int) throws {
            let character = code == 124 ? "\u{F703}" : "\u{F702}"
            for index in 0..<repeats {
                canvas.updateDocumentBoard(a.design.boards[0])
                let event = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
                    windowNumber: window.windowNumber, context: nil, characters: character, charactersIgnoringModifiers: character,
                    isARepeat: index > 0, keyCode: code))
                canvas.keyDown(with: event)
            }
        }
        try arrow(124, repeats: 24)
        try await until("Arrow repeats did not converge") {
            docs.allSatisfy { abs($0.design.boards[0].layers[0].x - card.x - 24 * NudgePreferences.amount(large: false)) < 0.001 }
        }
        try arrow(123, repeats: 24)
        try await until("Reverse movement did not converge") { docs.allSatisfy { $0.design.boards[0].layers[0].x == card.x } }
        canvas.updateDocumentBoard(a.design.boards[0])
        let corner = CGPoint(x:card.x-10,y:card.y-10)
        let turned = corner.applying(Layer.turn(39, about:CGPoint(x:card.rect.midX,y:card.rect.midY)))
        canvas.mouseDown(with:try mouse(.leftMouseDown,corner.x,corner.y))
        canvas.mouseDragged(with:try mouse(.leftMouseDragged,turned.x,turned.y))
        try await until("Rotation not visible until mouse-up") {
            (host.room.preview(on:host.design.boards[0])?.layers[0].angle ?? 0) != 0 &&
            (b.room.preview(on:b.design.boards[0])?.layers[0].angle ?? 0) != 0
        }
        XCTAssertEqual(host.design.boards[0].layers[0].angle,0)
        canvas.cancelGesture()
        try await until("Cancelled gesture still visible") { b.room.preview(on:b.design.boards[0]) == nil }
        canvas.tool = .pencil
        canvas.mouseDown(with:try mouse(.leftMouseDown,-30,-30))
        canvas.mouseDragged(with:try mouse(.leftMouseDragged,-18,-24))
        try await until("Missing unfinished stroke") { b.room.preview(on:b.design.boards[0])?.layers.last?.kind == .pencil }
        canvas.mouseDragged(with:try mouse(.leftMouseDragged,-5,-12))
        canvas.mouseUp(with:try mouse(.leftMouseUp,-5,-12))
        try await until("Stroke not committed") { b.design.boards[0].layers.last?.kind == .pencil && b.room.preview(on:b.design.boards[0]) == nil }
        canvas.board = a.design.boards[0]; canvas.tool = .text
        canvas.mouseDown(with:try mouse(.leftMouseDown,-60,50)); canvas.mouseUp(with:try mouse(.leftMouseUp,-60,50))
        let field = try XCTUnwrap(canvas.inlineText)
        for (key, expected) in [("H","H"),("i","Hi")] {
            field.insertText(key,replacementRange:field.selectedRange())
            try await until("Typing not visible before blur") { b.design.boards[0].layers.last?.text == expected }
            XCTAssertTrue(field === canvas.inlineText)
        }
        window.makeFirstResponder(canvas)
        a.room.select([],page:page)
        try await until("Selection did not clear") { b.room.pointers[a.room.myID]?.selection?.isEmpty == true }
        let marker = CGPoint(x:204,y:304)
        for i in 1...40 { a.room.point(CGPoint(x: i, y: i), page: page) }
        a.room.point(marker,page:initial.boards[0].id)
        try await until("Cursor was not delivered") { b.room.pointers[a.room.myID]?.point == marker }
        a.room.profile.save(StudioIdentity(name:"New name",username:"new",photo:nil))
        try await until("Profile not updated across session") { b.room.members.contains { $0.profile.name == "New name" } }
        var pageChange = host.design
        pageChange.boards.append(Artboard(name:"Second page",background:"000000"))
        host.replace(with:pageChange)
        let camera = RoomCamera(page:initial.boards[0].id,center:marker,zoom:2.25)
        b.room.movedCamera(camera)
        try await until("Missing initial camera") { reviewer.room.pointers[b.room.myID]?.camera == camera }
        var seen: RoomCamera?
        let subscription = reviewer.room.followUpdates.sink { seen = $0 }
        defer { subscription.cancel() }
        let closeWorkspace = makeTestWorkspaceIfNeeded()
        defer { closeWorkspace?() }
        DocumentTabs.shared.present(reviewer)
        defer { reviewer.close() }
        try await until("Reviewer canvas did not open") { reviewer.viewport.current != nil }
        reviewer.room.follow(b.room.myID)
        XCTAssertEqual(seen,camera)
        let finalPan = RoomCamera(page: camera.page, center: CGPoint(x: 150, y: 120), zoom: 1.7)
        for i in 1...30 { b.room.movedCamera(RoomCamera(page: camera.page, center: CGPoint(x: i, y: 0), zoom: 1)) }
        b.room.movedCamera(finalPan)
        try await until("Same-page follow lost the final camera sample") {
            reviewer.viewport.current?.center == finalPan.center && reviewer.viewport.current?.zoom == finalPan.zoom
        }
        let next = RoomCamera(page:pageChange.boards[1].id,center:.zero,zoom:0.4)
        b.room.movedCamera(next)
        try await until("Follow did not change page and zoom") { seen == next }
        try await until("Reviewer canvas did not match the followed page, center and zoom") {
            guard let view = reviewer.viewport.current else { return false }
            return view.page == next.page && view.center == next.center && view.zoom == next.zoom
        }
        reviewer.room.follow(nil)
        b.room.movedCamera(camera)
        try await until("Missing subsequent camera") { reviewer.room.pointers[b.room.myID]?.camera == camera }
        XCTAssertEqual(seen,next)
        reviewer.room.follow(b.room.myID)
        b.room.stop()
        try await until("Departed editor remained on roster") { host.room.members.count == 3 && a.room.members.count == 3 && reviewer.room.following == nil }
        host.room.stop()
        try await until("Session remained open after host left") { !a.room.running }
        try await until("Guest tab remained open after host ended the session") { !DocumentTabs.shared.items.contains { $0.document === reviewer } }
        XCTAssertEqual(a.design.boards[0].layers[0].x,123)
    }
}

extension LiveRoomTests {
    func testMultiLayerMovesMatchWirePatchesWithoutSendingEmbeddedImages() throws {
        var left = Layer(kind: .image, name: "Artwork", x: 0, y: 0, width: 400, height: 240)
        left.imageData = Data(repeating: 42, count: 2 << 20)
        var right = left
        right.id = UUID()
        var original = Design()
        original.boards[0].layers = [left, right]
        var moved = original
        moved.boards[0].layers[0].x += 1
        moved.boards[0].layers[1].y -= 10
        let patch = try XCTUnwrap(LiveEdits.movement(original, moved))
        XCTAssertLessThan(try JSONEncoder().encode(patch).count, 1024)
        XCTAssertEqual(patch.applyingIncremental(to: original), moved)
        var concurrent = original
        concurrent.boards[0].layers[0].name = "Collaborator's name"
        concurrent.boards[0].layers.removeLast()
        XCTAssertEqual(patch.applyingIncremental(to: concurrent), try patch.applied(to: LiveValue.tree(concurrent)).design())
        moved.boards[0].layers[0].fill = "123456"
        XCTAssertNil(LiveEdits.movement(original, moved))
    }
}

extension LiveRoomTests {
    @MainActor func testImagesFromFileAndPasteRemainEditableForCurrentAndLateGuests() async throws {
        let host = RoomDocument(), editor = RoomDocument(), late = RoomDocument()
        let docs = [host, editor, late]
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer {
            docs.forEach { $0.room.stop() }
            try? FileManager.default.removeItem(at: directory)
        }
        for doc in docs {
            doc.room.connections = SharedRoomLibrary(directory: directory.appendingPathComponent(doc.session.uuidString))
        }
        func waitFor(_ description: String, _ ready: () -> Bool) async throws {
            let end = Date().addingTimeInterval(75)
            while !ready(), Date() < end { try await Task.sleep(for: .milliseconds(25)) }
            guard ready() else {
                XCTFail(description + " " + docs.map { $0.room.notice ?? String(describing: $0.room.phase) }.joined(separator: ", "))
                throw CocoaError(.coderInvalidValue)
            }
        }
        var initial = host.design
        var other = Artboard(name: "Other work", background: "FFFFFF")
        other.layers = [Layer(kind: .rectangle, name: "Card", x: 0, y: 0, width: 100, height: 60)]
        initial.boards.append(other)
        host.loadTemplate(initial)
        host.room.start()
        try await waitFor("Host invitation") { host.room.invite != nil }
        let invitation = try XCTUnwrap(host.room.invite.flatMap(RoomInvitation.init))
        editor.room.start(invitation: invitation)
        try await waitFor("First guest") { editor.room.phase == .joined }

        // A lossless bitmap large enough to span more than one full transport queue.
        let bitmap = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 3072, pixelsHigh: 3072,
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
            colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 32))
        memset(try XCTUnwrap(bitmap.bitmapData), 255, bitmap.bytesPerRow * bitmap.pixelsHigh)
        let tiff = try XCTUnwrap(bitmap.tiffRepresentation(using: .none, factor: 1))
        XCTAssertGreaterThan(tiff.count, 32 << 20)
        let file = directory.appendingPathComponent("Artwork.tiff")
        try tiff.write(to: file)
        var design = host.design
        let artwork = try MediaImport.imageLayer(file)
        design.boards[0].layers.append(artwork)
        let started = Date()
        var firstPreview: TimeInterval?
        let observe = editor.room.draftChanges.sink {
            guard firstPreview == nil, editor.design.boards[0].layers.isEmpty,
                  let preview = editor.room.preview(on: editor.design.boards[0])?.layers.first,
                  let data = preview.paint?.imageData, data.count < 512 * 1024, NSImage(data: data) != nil else { return }
            firstPreview = Date().timeIntervalSince(started)
            var concurrent = editor.design
            concurrent.boards[1].layers[0].x = 91
            editor.replace(with: concurrent)
        }
        defer { observe.cancel() }
        host.replace(with: design)
        design.boards[1].layers[0].x = 91
        try await waitFor("Original image and concurrent guest move converged") { editor.design == design && host.design == design }
        let elapsed = Date().timeIntervalSince(started)
        let first = try XCTUnwrap(firstPreview)
        XCTAssertLessThan(first, elapsed)
        print("Shared TIFF, \(tiff.count) bytes: preview \(first)s, original and concurrent move \(elapsed)s")
        try FileManager.default.removeItem(at: file)

        let pasteboard = NSPasteboard.withUniqueName()
        defer { pasteboard.releaseGlobally() }
        let png = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
        XCTAssertTrue(pasteboard.setData(png, forType: .png))
        let canvas = DrawingView(frame: CGRect(x: 0, y: 0, width: 800, height: 600))
        canvas.board = editor.design.boards[0]
        canvas.liveRoom = editor.room
        canvas.commit = { board in
            var edited = editor.design
            edited.boards[0] = board
            editor.replace(with: edited)
        }
        canvas.pasteLayers(.normal, from: pasteboard)
        try await waitFor("Guest paste reached the host") {
            host.design.boards[0].layers.count == 2 && host.design == editor.design
        }
        XCTAssertEqual(host.design.boards[0].layers[1].paint?.imageData, png)
        // Original crop pixels and visible fill together exceed the former 64 MiB message size.
        design = host.design
        design.boards[0].layers[0].paint?.originalImageData = tiff
        host.replace(with: design)
        var sawJoiningPreview = false
        let joining = late.room.$joiningPreview.compactMap { $0 }.sink { preview in
            sawJoiningPreview = preview.boards.first?.layers.first?.paint?.imageData.flatMap(NSImage.init(data:)) != nil
        }
        defer { joining.cancel() }
        late.room.start(invitation: invitation)
        try await waitFor("Late guest received the full canvas") { docs.allSatisfy { $0.design == design && $0.room.connected } }
        XCTAssertTrue(sawJoiningPreview)
        let paint = try XCTUnwrap(late.design.boards[0].layers[0].paint)
        XCTAssertEqual(paint.renderedImage?.size, artwork.rect.size)
        XCTAssertEqual(paint.originalImageData, tiff)
        var moved = late.design
        moved.boards[0].layers[0].x += 15
        moved.boards[0].layers[1].paint?.imagePlacement = CGRect(x: 0.1, y: 0.2, width: 0.8, height: 0.8)
        late.replace(with: moved)
        try await waitFor("Remote image edits converged") { docs.allSatisfy { $0.design == moved } }

        var upload = artwork
        upload.id = UUID()
        upload.name = "Guest artwork"
        var sawGuestPreview = Set<UUID>()
        let subscriptions = [editor, host].map { recipient in
            recipient.room.draftChanges.sink {
                let board = recipient.design.boards[0]
                if !board.layers.contains(where: { $0.id == upload.id }),
                   recipient.room.preview(on: board)?.layers.contains(where: { $0.id == upload.id }) == true {
                    sawGuestPreview.insert(recipient.session)
                }
            }
        }
        defer { subscriptions.forEach { $0.cancel() } }
        moved.boards[0].layers.append(upload)
        late.replace(with: moved)
        try await waitFor("Guest upload reached the host and the other editor") { docs.allSatisfy { $0.design == moved } }
        XCTAssertEqual(sawGuestPreview, [editor.session, host.session])
        try await waitFor("All peers applied the original") { late.room.transfers.waiting.isEmpty }
        XCTAssertTrue(docs.allSatisfy { $0.room.transfers.receiving.isEmpty })
        XCTAssertEqual(late.room.transfers.capable.count, 2)

        var partial = false
        var loaded = moved
        let pages = try transferPages()
        let observer = editor.$design.sink { value in
            if value.boards[0].layers.last?.id == pages[1].id {
                partial = true
                XCTAssertTrue(value.hasReadableStructure)
                XCTAssertFalse(value.boards[0].layers.contains { $0.id == pages[2].id })
            }
        }
        defer { observer.cancel() }
        loaded.boards[0].layers += pages
        late.replace(with: loaded)
        try await waitFor("Partial pages reached the host and other editor") {
            docs.allSatisfy { $0.design == loaded && $0.room.transfers.receiving.isEmpty } && late.room.transfers.waiting.isEmpty
        }
        XCTAssertTrue(partial)
    }
}

extension LiveRoomTests {
    func testNoisyTransparentImageIsVisibleBeforeTheOriginalBlocks() throws {
        let rep = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 1024, pixelsHigh: 1024,
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
            bitmapFormat: .alphaNonpremultiplied, bytesPerRow: 0, bitsPerPixel: 32))
        let pixels = try XCTUnwrap(rep.bitmapData)
        arc4random_buf(pixels, rep.bytesPerRow * rep.pixelsHigh)
        let png = try XCTUnwrap(rep.representation(using: .png, properties: [:]))
        let original = RoomPacket.edit(UUID(), LiveEdits(.null, .bytes(png)))
        let packet = PeerIO(kind: "send", id: "peer", packet: original)
        var wireSize = 0, firstSize = 0
        var preview: Data?, final: Data?
        let reader = RoomMessageReader()
        try RoomMessageWriter.write(packet, streamMedia: true, fastMedia: true) { line in
            wireSize += line.count
            var incoming = try XCTUnwrap(JSONSerialization.jsonObject(with: line) as? [String: Any])
            incoming["kind"] = "message"
            let event = try reader.message(JSONSerialization.data(withJSONObject: incoming))
            switch event.packet {
            case let .mediaPreview(.edit(_, edits)):
                if case let .bytes(image)? = edits.changes.first?.value { preview = image }
                firstSize = wireSize
            case let .edit(_, edits):
                if case let .bytes(image)? = edits.changes.first?.value { final = image }
            default: break
            }
        }
        XCTAssertNotNil(try NSImage(data: XCTUnwrap(preview)))
        XCTAssertGreaterThan(firstSize, 0)
        XCTAssertLessThan(firstSize, png.count / 12)
        XCTAssertEqual(final, png)
    }

    func testLosslessPackingAndInvalidMediaBlocks() throws {
        let raw = Data(repeating: 45, count: RoomMediaBlock.chunkSize)
        let block = RoomMediaBlock(index: 0, offset: 0, total: raw.count, data: raw)
        let compressed = block.packed()
        XCTAssertLessThan(compressed.data.count, raw.count / 8)
        XCTAssertEqual(try compressed.unpacked(), raw)
        var invalid = compressed
        invalid.expandedSize = raw.count + 1
        XCTAssertThrowsError(try invalid.unpacked())
        invalid.expandedSize = 2
        XCTAssertThrowsError(try invalid.unpacked())
    }

    func testLegacyRoomMediaAndIncompleteTransfers() throws {
        enum LegacyGreeting: Codable { case hello(StudioIdentity) }
        let user = StudioIdentity(name: "Alex", username: "alex", photo: nil)
        let decoder = JSONDecoder(), encoder = JSONEncoder()
        let oldHello = try encoder.encode(LegacyGreeting.hello(user))
        guard case let .hello(identity, capability, _) = try decoder.decode(RoomPacket.self, from: oldHello) else { return XCTFail() }
        XCTAssertEqual(identity, user)
        XCTAssertNil(capability)
        let newHello = try encoder.encode(RoomPacket.hello(user, streamsMedia: true))
        guard case let .hello(legacyIdentity) = try decoder.decode(LegacyGreeting.self, from: newHello) else { return XCTFail() }
        XCTAssertEqual(legacyIdentity, user)

        var design = Design()
        design.boards[0].layers = [Layer(kind: .image, name: "Inline", x: 0, y: 0, width: 2, height: 2,
                                        paint: LayerPaint(image: Data([0, 1, 2])))]
        let tree = try LiveValue.tree(design)
        let inline = try decoder.decode(LiveValue.self, from: encoder.encode(tree))
        XCTAssertEqual(try inline.design(), design)
        var inbox = RoomMediaInbox()
        let chunk = Data(repeating: 2, count: RoomMediaBlock.chunkSize)
        let start = RoomMediaBlock(index: 0, offset: 0, total: chunk.count + 1, data: chunk)
        try inbox.append(start)
        XCTAssertThrowsError(try inbox.finish())
        XCTAssertThrowsError(try inbox.append(start))
        try inbox.append(RoomMediaBlock(index: 0, offset: chunk.count, total: chunk.count + 1, data: Data([3])))
        XCTAssertEqual(try inbox.finish().assets, [chunk + Data([3])])
    }
}
