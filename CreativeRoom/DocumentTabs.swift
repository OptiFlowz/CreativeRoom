import SwiftUI
import UniformTypeIdentifiers

enum WorkspaceChrome {
    static let height: CGFloat = 42
    static let leading: CGFloat = 80
    static let libraryWidth: CGFloat = 220

    @MainActor static func alignButtons(_ window: NSWindow) {
        guard !window.styleMask.contains(.fullScreen),
              let first = window.standardWindowButton(.closeButton), !first.isHidden else { return }
        let inset = ((height-first.frame.height)/2).rounded()
        let buttons = [NSWindow.ButtonType.closeButton,.miniaturizeButton,.zoomButton].compactMap { window.standardWindowButton($0) }
        let original = first.convert(first.bounds,to:nil)
        let delta = CGPoint(x:inset-original.minX,y:window.frame.height-height/2-original.midY)
        guard abs(delta.x) > 0.1 || abs(delta.y) > 0.1 else { return }
        for b in buttons {
            guard let parent = b.superview else { continue }
            let r = b.convert(b.bounds,to:nil).offsetBy(dx:delta.x,dy:delta.y)
            b.setFrameOrigin(parent.convert(r,from:nil).origin)
        }
    }
}

/// Each editor keeps its own document, undo manager and hosting view. Only the selected
/// editor is visible in the workspace window; switching tabs never orders a window.
@objc(RoomDocument) final class RoomDocument: NSDocument, ObservableObject {
    override init() {
        super.init()
        // Design replacements are complete edit transactions. Continuous controls open their own group.
        undoManager?.groupsByEvent = false
    }
    weak var serverSync: ServerSync?
    var tabTitle:String { fileURL?.deletingPathExtension().lastPathComponent ?? displayName }
    let session = UUID()
    private(set) var chatIdentity = DesignChatDocumentIdentity()
    let viewport = DocumentViewportStore()
    lazy var room: LiveRoom = { let room = LiveRoom(); room.document = self; return room }()
    private var hadRemoteEdits = false
    private var lastCheckpoint = Date.distantPast
    private func checkpoint(_ value: Design, name: String, force: Bool = false) {
        guard force || Date().timeIntervalSince(lastCheckpoint) > 120 else { return }
        do {
            try VersionArchive(document:chatIdentity.id).save(value,name:name)
            lastCheckpoint = Date()
        } catch { NSLog("Version snapshot failed: %@", error.localizedDescription) }
    }
    func receiveShared(_ incoming: Design) {
        var value = incoming
        value.refreshSlideNumbers()
        guard design != value else { return }
        hadRemoteEdits = true
        design = value
        updateChangeCount(.changeDone)
    }
    @Published private(set) var design = Design()
    override var isDocumentEdited: Bool {
        if room.serverSession != nil && fileURL == nil { return room.savingToServer }
        return super.isDocumentEdited
    }
    override class var autosavesInPlace: Bool { true }
    override var windowForSheet: NSWindow? { DocumentTabs.shared.workspaceWindow }
    override func read(from data: Data, ofType typeName: String) throws {
        design = try Design.decode(data)
        if typeName == UTType.creativeVector.identifier { design.workspace = .vector }
        if typeName == UTType.creativeSlides.identifier { design.workspace = .slides }
    }
    override func writableTypes(for saveOperation: NSDocument.SaveOperationType) -> [String] {
        if saveOperation == .saveAsOperation || fileURL == nil { return [design.nativeType.identifier] }
        return [fileType ?? design.nativeType.identifier]
    }
    override func data(ofType typeName: String) throws -> Data { try design.encoded() }
    override func makeWindowControllers() { }
    override func showWindows() { DocumentTabs.shared.present(self) }
    override func close() { checkpoint(design,name:"Before closing",force:true); viewport.flush(); serverSync?.close(self); room.stop(); DocumentTabs.shared.remove(self); super.close() }
    override var fileURL: URL? {
        didSet {
            let url = fileURL
            if let url { chatIdentity.attach(url) }
            viewport.attach(url)
            Task { @MainActor in
                guard self.fileURL == url else { return }
                DocumentTabs.shared.refreshTitle(self)
                ProjectLibrary.remember(url)
            }
        }
    }
    func loadTemplate(_ value:Design) { design = value }
    static let assistantReplyKey = UndoManager.UserInfoKey("studio.creativeroom.assistant-reply")

    func applyAssistantChange(_ next: Design, reply: UUID) -> Bool {
        guard design != next, !room.commentOnly, room.phase != .joining,
              let manager = undoManager, manager.isUndoRegistrationEnabled,
              !manager.isUndoing, !manager.isRedoing else { return false }
        guard manager.groupingLevel == 0 else { return false }
        let original = design
        replace(with: next, assistantReply: reply)
        return design != original
    }

    func replace(with proposal: Design, assistantReply: UUID? = nil) {
        var numbered = proposal
        numbered.refreshSlideNumbers()
        let next = numbered
        guard room.phase != .joining, design != next else { return }
        if room.commentOnly {
            var allowed = design
            guard allowed.boards.count == next.boards.count else { return }
            for i in allowed.boards.indices { allowed.boards[i].comments = next.boards[i].comments }
            guard allowed == next else { return }
        }
        let previous = design
        checkpoint(previous,name:"Automatic checkpoint")
        let manager = undoManager
        let ownsGroup = manager.map { !$0.groupsByEvent && $0.groupingLevel == 0 && !$0.isUndoing && !$0.isRedoing } ?? false
        if ownsGroup { manager?.beginUndoGrouping() }
        defer { if ownsGroup { manager?.endUndoGrouping() } }
        manager?.registerUndo(withTarget:self) { doc in
            if doc.hadRemoteEdits, doc.design != next {
                // Undo only properties that still match this local edit, keeping remote work.
                guard let from = try? LiveValue.tree(next), let to = try? LiveValue.tree(previous),
                      let current = try? LiveValue.tree(doc.design),
                      let merged = try? LiveEdits(from,to).applied(to:current,matching:from).design() else { return }
                doc.replace(with:merged, assistantReply: assistantReply)
            } else { doc.replace(with:previous, assistantReply: assistantReply) }
        }
        if let assistantReply {
            undoManager?.setActionName("AI edit")
            undoManager?.setActionUserInfoValue(assistantReply, forKey: Self.assistantReplyKey)
        }
        design = next
        room.local(previous,next)
        serverSync?.changed(self, revision: nil)
    }
}
@MainActor final class DocumentTabs: NSObject, ObservableObject {
    static let shared = DocumentTabs()
    struct Tab: Identifiable {
        var id: UUID { document.session }
        var title: String
        let document: RoomDocument
        let host: NSView
    }
    @Published private(set) var items: [Tab] = []
    @Published private(set) var active: UUID?
    @Published var libraryLocation: LibraryLocation = .all
    func showSettings() {
        showHome()
        if homeActive { libraryLocation = .settings }
    }
    var homeActive: Bool { active == nil }
    var current: Tab? { items.first { $0.id == active } }
    weak var workspaceWindow: NSWindow?
    var openLibrary: (() -> Void)?
    func attachHome(_ window: NSWindow) {
        guard workspaceWindow !== window else { return }
        workspaceWindow = window
        // AppKit otherwise starts a title-bar drag underneath the document tab's drag gesture.
        window.isMovableByWindowBackground = false
        window.isMovable = false
        if let screen = window.screen ?? NSScreen.main { window.setFrame(screen.visibleFrame, display:true) }
    }
    func present(_ doc:RoomDocument) {
        ServerSync.shared.start()
        ServerSync.shared.attach(doc)
        if !items.contains(where:{ $0.document === doc }) {
            let host = NSHostingView(rootView: RoomEditor(document:doc).modifier(StudioAppearance()))
            items.append(Tab(title:doc.tabTitle,document:doc,host:host))
        }
        select(doc.session)
        if let workspaceWindow {
            if !workspaceWindow.isVisible { workspaceWindow.makeKeyAndOrderFront(nil) }
        } else { openLibrary?() }
    }
    func refreshTitle(_ doc:RoomDocument) {
        if let i = items.firstIndex(where:{ $0.document === doc }), items[i].title != doc.tabTitle { items[i].title = doc.tabTitle }
    }
    func new(_ design:Design = Design()) {
        do {
            ServerSync.shared.start()
            if ServerSync.shared.server != nil {
                let url = try ServerSync.shared.newDraft(design)
                Task { do { try await open(url) } catch { NSApp.presentError(error) } }
                return
            }
            let doc = try RoomDocument(type: design.nativeType.identifier)
            NSDocumentController.shared.addDocument(doc)
            doc.loadTemplate(design)
            present(doc)
        } catch { NSApp.presentError(error) }
    }
    func open(_ url:URL) async throws {
        if CanvasDocumentImport.supports(url) {
            if let workspaceWindow { workspaceWindow.makeKeyAndOrderFront(nil) } else { openLibrary?() }
            let layers = try await CanvasDocumentImport.layers(from: url)
            let name = url.deletingPathExtension().lastPathComponent
            var design = Design()
            design.workspace = CanvasDocumentImport.isPresentation(url) ? .slides : nil
            design.boards = [Artboard(name: name, layers: layers)]
            let doc = try RoomDocument(type: design.nativeType.identifier)
            doc.displayName = name
            doc.loadTemplate(design)
            doc.updateChangeCount(.changeDone)
            NSDocumentController.shared.addDocument(doc)
            present(doc)
            return
        }
        let (document,_) = try await NSDocumentController.shared.openDocument(withContentsOf:url,display:false)
        guard let doc = document as? RoomDocument else { throw CocoaError(.fileReadUnknown) }
        present(doc)
        ProjectLibrary.remember(url)
    }
    func select(_ id:UUID) {
        guard active != id, items.contains(where:{ $0.id == id }), workspaceWindow?.makeFirstResponder(nil) != false else { return }
        active = id
    }
    func showHome() {
        guard workspaceWindow?.makeFirstResponder(nil) != false else { return }
        active = nil
    }
    @discardableResult func move(_ source: UUID, to target: UUID) -> Bool {
        guard source != target, let from = items.firstIndex(where: { $0.id == source }),
              let to = items.firstIndex(where: { $0.id == target }) else { return false }
        var reordered = items
        reordered.insert(reordered.remove(at: from), at: to)
        items = reordered
        return true
    }
    func cycle(_ step:Int) {
        guard !items.isEmpty else { return }
        let i = items.firstIndex(where:{ $0.id == active }) ?? (step > 0 ? -1 : 0)
        select(items[(i+step+items.count)%items.count].id)
    }
    func close(_ id:UUID) {
        guard let doc = items.first(where:{ $0.id == id })?.document else { return }
        select(id)
        guard workspaceWindow?.makeFirstResponder(nil) != false else { return }
        doc.canClose(withDelegate:self,shouldClose:#selector(decided(_:shouldClose:contextInfo:)),contextInfo:nil)
    }
    @objc private func decided(_ document:NSDocument, shouldClose:Bool, contextInfo:UnsafeMutableRawPointer?) {
        if shouldClose { document.close() }
    }
    func remove(_ doc:RoomDocument) {
        guard let i = items.firstIndex(where:{ $0.document === doc }) else { return }
        let wasActive = active == doc.session
        items.remove(at:i)
        actionsByTab.removeValue(forKey:doc.session)
        if wasActive { active = items.isEmpty ? nil : items[min(i,items.count-1)].id }
    }
    private var actionsByTab = [UUID:EditorActions]()
    var currentActions: EditorActions? { active.flatMap { actionsByTab[$0] } }
    func handleQuickCommands(_ event: NSEvent) -> Bool {
        guard event.window === workspaceWindow, workspaceWindow?.attachedSheet == nil,
              event.modifierFlags.intersection([.command,.option,.control,.shift]) == .command,
              event.charactersIgnoringModifiers?.lowercased() == "k", let actions = currentActions else { return false }
        actions.quickCommands()
        return true
    }
    func updateActions(_ actions:EditorActions, for id:UUID) {
        guard items.contains(where:{ $0.id == id }) else { return }
        let changed = actionsByTab[id]?.availability != actions.availability
        actionsByTab[id] = actions
        if changed && active == id { objectWillChange.send() }
    }
}
private struct RoomEditor: View {
    @ObservedObject var document:RoomDocument
    @ObservedObject private var room: LiveRoom
    init(document: RoomDocument) { self.document = document; self.room = document.room }
    var body:some View {
        Editor(document:Binding(get:{room.joiningPreview ?? document.design},set:{document.replace(with:$0)}),
               title:document.displayName,documentSession:document.session, chatDocumentID: document.chatIdentity.id, viewport:document.viewport, room:document.room, commentOnly:room.commentOnly)
            .environment(\.roomUndo,document.undoManager)
            .disabled(room.phase == .joining)
            .overlay {
                if room.phase == .joining {
                    ZStack(alignment: room.joiningPreview == nil ? .center : .bottom) {
                        if room.joiningPreview == nil { Color(nsColor: .windowBackgroundColor) }
                        HStack(spacing: 12) {
                            ProgressView().controlSize(.small)
                            Text(room.reconnecting ? "Reconnecting to server…" : room.serverSession != nil ? "Downloading the latest server version…" : room.joiningPreview == nil ? "Receiving shared document…" : "Loading original media…")
                            Button("Cancel") { room.stop(); DocumentTabs.shared.close(document.session) }
                        }
                        .padding(12).background(.regularMaterial, in: RoundedRectangle(cornerRadius: 10))
                        .padding()
                    }
                }
            }
    }
}
struct EditorMenuBridge:NSViewRepresentable {
    let id:UUID
    let actions:EditorActions
    final class Host:NSView { var latest:EditorActions?; var pending = false }
    func makeNSView(context:Context)->Host { Host() }
    func updateNSView(_ v:Host, context:Context) {
        v.latest = actions
        guard !v.pending else { return }
        v.pending = true
        DispatchQueue.main.async { [weak v] in
            guard let v, let actions = v.latest else { return }
            v.pending = false
            DocumentTabs.shared.updateActions(actions,for:id)
        }
    }
}
struct DocumentTabHost: NSViewRepresentable {
    func makeNSView(context: Context) -> Host { Host() }
    func updateNSView(_ v: Host, context: Context) {
        v.schedule()
    }
    final class Host: NSView {
        var attach: ((NSWindow) -> Void)?
        private var tokens: [NSObjectProtocol] = []
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            for token in tokens { NotificationCenter.default.removeObserver(token) }
            tokens.removeAll()
            guard let window else { return }
            for n in [NSWindow.didResizeNotification,NSWindow.didBecomeKeyNotification,NSWindow.didExitFullScreenNotification] {
                tokens.append(NotificationCenter.default.addObserver(forName:n,object:window,queue:.main) { [weak window] _ in
                    DispatchQueue.main.async { if let window { WorkspaceChrome.alignButtons(window) } }
                })
            }
            schedule()
        }
        deinit { for token in tokens { NotificationCenter.default.removeObserver(token) } }
        func schedule() {
            guard let w = window else { return }
            DispatchQueue.main.async { [weak self, weak w] in
                guard let self, let w, self.window === w else { return }
                self.attach?(w)
                WorkspaceChrome.alignButtons(w)
            }
        }
    }
}

// Snapshot the slots at pickup. The moving views are never used to choose the next
// slot, so reversing over a narrow neighbour cannot make the strip oscillate.
@MainActor final class TabStripDrag: ObservableObject {
    struct Slot { let id: UUID; let frame: CGRect }
    struct Motion {
        let token = UUID()
        let slots: [Slot]
        let source: Int
        var target: Int
        var travel: CGFloat = 0
        var settling = false
        var held: UUID { slots[source].id }
        func offset(_ id: UUID) -> CGFloat {
            if id == held { return travel }
            guard let i = slots.firstIndex(where: { $0.id == id }) else { return 0 }
            if source < i && i <= target { return -slots[source].frame.width }
            if target <= i && i < source { return slots[source].frame.width }
            return 0
        }
        mutating func follow(_ distance: CGFloat) {
            let start = slots[source].frame
            travel = min(slots.last!.frame.maxX-start.maxX, max(slots.first!.frame.minX-start.minX, distance))
            target = source
            if travel > 0 {
                for i in slots.indices where i > source && start.maxX+travel >= slots[i].frame.midX { target = i }
            } else if travel < 0 {
                for i in slots.indices.reversed() where i < source && start.minX+travel <= slots[i].frame.midX { target = i }
            }
        }
        var destinationOffset: CGFloat {
            target > source ? slots[target].frame.maxX-slots[source].frame.maxX : slots[target].frame.minX-slots[source].frame.minX
        }
    }
    @Published private(set) var motion: Motion?
    func begin(_ id: UUID, slots: [Slot]) {
        guard let index = slots.firstIndex(where: { $0.id == id }) else { return }
        motion = Motion(slots: slots, source: index, target: index)
    }
    func follow(_ distance: CGFloat) {
        guard var next = motion, !next.settling else { return }
        next.follow(distance)
        if next.travel != motion?.travel { motion = next }
    }
    func cancel() { motion = nil }
    func drop() {
        guard var end = motion, !end.settling else { return }
        end.settling = true
        end.travel = end.destinationOffset
        let token = end.token
        // Keep drawing in the original slots until the held tab lands, while the
        // document/keyboard order can commit immediately on mouse-up.
        withAnimation(NSWorkspace.shared.accessibilityDisplayShouldReduceMotion ? nil : .easeOut(duration: 0.14)) {
            motion = end
        }
        DocumentTabs.shared.move(end.held, to: end.slots[end.target].id)
        DispatchQueue.main.asyncAfter(deadline: .now()+0.15) { [weak self] in
            if self?.motion?.token == token { self?.cancel() }
        }
    }
}

struct TabTitleRegion: NSViewRepresentable {
    let id: UUID
    let drag: TabStripDrag
    func makeNSView(context: Context) -> Marker { Marker() }
    func updateNSView(_ view: Marker, context: Context) { view.tab = id; view.drag = drag }

    final class Marker: NSView {
        static let visibleCandidates = NSHashTable<Marker>.weakObjects()
        var tab: UUID?
        weak var drag: TabStripDrag?
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if window != nil { Self.visibleCandidates.add(self) } else { Self.visibleCandidates.remove(self) }
        }
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
        static func at(_ point: NSPoint, in window: NSWindow) -> Marker? {
            visibleCandidates.allObjects.first { marker in
                let p = marker.convert(point, from: nil)
                return marker.window === window && !marker.isHiddenOrHasHiddenAncestor &&
                    marker.visibleRect.contains(p) && marker.bounds.contains(p) && p.x < marker.bounds.maxX-23
            }
        }
        func slots() -> [TabStripDrag.Slot] {
            Self.visibleCandidates.allObjects.compactMap { marker -> TabStripDrag.Slot? in
                guard marker.drag === drag, let id = marker.tab, marker.window === window,
                      !marker.isHiddenOrHasHiddenAncestor else { return nil }
                return .init(id: id, frame: marker.convert(marker.bounds, to: nil))
            }.sorted { $0.frame.minX < $1.frame.minX }
        }
    }
}

struct DocumentStrip: View {
    @AppStorage(StudioTheme.preference) private var theme = StudioTheme.device
    let id: UUID?
    var columnWidth = WorkspaceChrome.libraryWidth
    @ObservedObject private var tabs = DocumentTabs.shared
    @Environment(\.openWindow) private var openWindow
    @Environment(\.colorScheme) private var colorScheme
    @State private var hoveredTab: UUID?
    @StateObject private var drag = TabStripDrag()
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    private var displayedTabs: [DocumentTabs.Tab] {
        guard let m = drag.motion, m.settling else { return tabs.items }
        let byID = Dictionary(uniqueKeysWithValues: tabs.items.map { ($0.id, $0) })
        guard byID.count == m.slots.count, m.slots.allSatisfy({ byID[$0.id] != nil }) else { return tabs.items }
        return m.slots.compactMap { byID[$0.id] }
    }
    var body: some View {
        HStack(spacing: 0) {
            Button { tabs.showHome() } label: {
                HStack(spacing: 6) {
                    Image(nsImage: NSApp.applicationIconImage).resizable().frame(width: 25,height: 25)
                    Text("CreativeRoom").font(.system(size: 13, weight: .bold))
                }.frame(width:columnWidth-WorkspaceChrome.leading,height:WorkspaceChrome.height).contentShape(Rectangle())
            }.buttonStyle(.plain).frame(height:WorkspaceChrome.height)
                .overlay(alignment:.bottom) { if tabs.homeActive || id == nil { Rectangle().fill(theme.accent ?? Color.purple).frame(height:2) } }
                .help("Projects")
            Divider()
            ScrollViewReader { proxy in
                ScrollView(.horizontal) {
                    HStack(spacing: 0) {
                        ForEach(displayedTabs) { tab in
                            let held = drag.motion?.held == tab.id
                            let offset = drag.motion?.offset(tab.id) ?? 0
                            HStack(spacing: 3) {
                                Button { tabs.select(tab.id) } label: {
                                    HStack(spacing: 7) {
                                        Image(systemName: (tab.document.design.workspace ?? .design).tabIcon).font(.caption)
                                        Text(tab.title).lineLimit(1)
                                    }.padding(.leading, 10).frame(maxHeight: .infinity).contentShape(Rectangle())
                                }.buttonStyle(.plain).accessibilityLabel("Switch to " + tab.title)
                                Button { tabs.close(tab.id) } label: {
                                    Image(systemName: "xmark").font(.system(size: 9)).frame(width: 23, height: 28)
                                }.buttonStyle(.plain).accessibilityLabel("Close " + tab.title)
                            }.frame(maxWidth: 220).frame(height: WorkspaceChrome.height)
                            .foregroundStyle(tab.id == id && !tabs.homeActive ? Color.primary : .secondary)
                            .background(tab.id == id && !tabs.homeActive ? Color.primary.opacity(0.085) : .clear)
                            .background(held ? Color(nsColor: .windowBackgroundColor) : .clear)
                            .overlay { (colorScheme == .dark ? Color.white : Color.black).opacity(hoveredTab == tab.id ? (colorScheme == .dark ? 0.065 : 0.035) : 0).allowsHitTesting(false) }
                            .background {
                                TabPreviewAnchor(document: tab.document, title: tab.title, hovered: hoveredTab == tab.id && drag.motion == nil)
                            }
                            .onHover { inside in
                                if inside { hoveredTab = tab.id } else if hoveredTab == tab.id { hoveredTab = nil }
                            }
                            .overlay(alignment: .bottom) { if tab.id == id && !tabs.homeActive { Rectangle().fill(theme.accent ?? Color(nsColor: NSColor(hex: "997BFF"))).frame(height: 2) } }
                            .overlay(alignment: .trailing) { Rectangle().fill(.quaternary).frame(width: 1) }
                            .contentShape(Rectangle())
                            .background { TabTitleRegion(id: tab.id, drag: drag) }
                            .shadow(color: held ? .black.opacity(0.23) : .clear, radius: 3, x: 0, y: 1)
                            .offset(x: offset)
                            .animation(reduceMotion || drag.motion == nil ? nil : .easeOut(duration: 0.14), value: held ? 0 : offset)
                            .zIndex(held ? 1 : 0)
                            .id(tab.id)
                        }
                        Button { tabs.new() } label: {
                            Image(systemName: "plus").frame(width: 32, height: WorkspaceChrome.height)
                        }.buttonStyle(.plain).accessibilityLabel("New design tab")
                    }
                }.scrollIndicators(.hidden)
                .frame(maxWidth: tabs.items.reduce(CGFloat(34)) { $0 + min(220, ($1.title as NSString).size(withAttributes:[.font:NSFont.systemFont(ofSize:13)]).width+62) })
                .onChange(of: tabs.items.map(\.id), initial: true) { old, new in
                    if (old == new || Set(old) != Set(new)), let id { proxy.scrollTo(id) }
                }
            }
        }
    }
}

enum DocumentTabThumbnail {
    static func page(in document: RoomDocument) -> Artboard? {
        document.design.boards.first { $0.id == document.viewport.current?.page } ?? document.design.boards.first
    }

    static func image(_ page: Artboard, dark: Bool, theme: StudioTheme = .device) -> NSImage? {
        var area = (try? page.exportArea(selection: [])) ?? Artboard(background: page.background)
        area.background = page.canvasBackground(dark: dark, theme: theme)
        let w = 560, h = 320
        guard let cg = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        cg.setFillColor(NSColor(hex: area.background).cgColor)
        cg.fill(CGRect(x: 0, y: 0, width: w, height: h))
        let zoom = min(CGFloat(w-28)/max(1,area.width), CGFloat(h-28)/max(1,area.height))
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(cgContext: cg, flipped: true)
        cg.translateBy(x: (CGFloat(w)-area.width*zoom)/2, y: (CGFloat(h)+area.height*zoom)/2)
        cg.scaleBy(x: zoom, y: -zoom)
        BoardRenderer.draw(area)
        NSGraphicsContext.restoreGraphicsState()
        return cg.makeImage().map { NSImage(cgImage: $0, size: NSSize(width: w/2, height: h/2)) }
    }
}

/// A tooltip window stays outside the tab strip's clipping area without taking
/// keyboard focus or intercepting clicks intended for the document beneath it.
struct TabPreviewAnchor: NSViewRepresentable {
    @AppStorage(StudioTheme.preference) private var theme = StudioTheme.device
    let document: RoomDocument
    let title: String
    let hovered: Bool
    func makeNSView(context: Context) -> Anchor { Anchor() }
    func updateNSView(_ view: Anchor, context: Context) {
        view.document = document
        view.theme = theme
        view.title = title
        view.setHovered(hovered)
    }
    static func dismantleNSView(_ view: Anchor, coordinator: ()) { view.dismiss() }

    final class Anchor: NSView {
        var theme = StudioTheme.device
        weak var document: RoomDocument?
        var title = ""
        private var hovered = false
        private var pending: DispatchWorkItem?
        private(set) var panel: NSPanel?
        private var monitor: Any?
        private var inactive: NSObjectProtocol?
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if window == nil { dismiss() }
        }
        override func viewDidHide() { super.viewDidHide(); dismiss() }

        func setHovered(_ value: Bool) {
            guard hovered != value else { return }
            hovered = value
            dismiss()
            guard value else { return }
            monitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown, .leftMouseDragged, .keyDown, .scrollWheel]) { [weak self] event in
                self?.dismiss()
                return event
            }
            inactive = NotificationCenter.default.addObserver(forName: NSApplication.didResignActiveNotification,
                object: nil, queue: .main) { [weak self] _ in self?.dismiss() }
            let work = DispatchWorkItem { [weak self] in self?.showPreview() }
            pending = work
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.45, execute: work)
        }

        private func showPreview() {
            guard hovered, !isHiddenOrHasHiddenAncestor, let window, window.isKeyWindow,
                  !visibleRect.isEmpty, let document, let page = DocumentTabThumbnail.page(in: document) else { return }
            let dark = effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
            guard let image = DocumentTabThumbnail.image(page, dark: dark, theme: theme) else { return }
            let card = VStack(alignment: .leading, spacing: 7) {
                Image(nsImage: image).resizable().frame(width: 280, height: 160)
                    .clipShape(RoundedRectangle(cornerRadius: 6))
                Text(title).font(.system(size: 12, weight: .medium)).lineLimit(1)
                Text(page.name).font(.system(size: 11)).foregroundStyle(.secondary).lineLimit(1)
            }.padding(8).frame(width: 296, alignment: .leading)
                .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 10))
                .overlay { RoundedRectangle(cornerRadius: 10).strokeBorder(.primary.opacity(0.10)) }
                .environment(\.colorScheme, dark ? .dark : .light)
            let host = NSHostingView(rootView: card)
            let size = host.fittingSize
            let anchor = window.convertToScreen(convert(bounds.intersection(visibleRect), to: nil))
            let screen = window.screen?.visibleFrame ?? anchor.insetBy(dx: -500, dy: -500)
            let frame = NSRect(x: min(max(screen.minX+8, anchor.minX), screen.maxX-size.width-8),
                               y: max(screen.minY+8, anchor.minY-size.height-6), width: size.width, height: size.height)
            let popup = NSPanel(contentRect: frame, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
            popup.isReleasedWhenClosed = false
            popup.isOpaque = false
            popup.backgroundColor = .clear
            popup.hasShadow = true
            popup.ignoresMouseEvents = true
            popup.level = .popUpMenu
            popup.contentView = host
            popup.appearance = effectiveAppearance
            window.addChildWindow(popup, ordered: .above)
            popup.orderFront(nil)
            panel = popup
        }

        func dismiss() {
            pending?.cancel(); pending = nil
            if let panel { panel.parent?.removeChildWindow(panel); panel.orderOut(nil) }
            panel = nil
            if let monitor { NSEvent.removeMonitor(monitor); self.monitor = nil }
            if let inactive { NotificationCenter.default.removeObserver(inactive); self.inactive = nil }
        }
        deinit {
            pending?.cancel()
            if let monitor { NSEvent.removeMonitor(monitor) }
            if let inactive { NotificationCenter.default.removeObserver(inactive) }
        }
    }
}

struct WindowHeaderDrag: NSViewRepresentable {
    func makeNSView(context: Context) -> Handle { Handle() }
    func updateNSView(_ v: Handle, context: Context) {}
    func sizeThatFits(_ proposal: ProposedViewSize, nsView: Handle, context: Context) -> CGSize? {
        CGSize(width:proposal.width ?? 32,height:WorkspaceChrome.height)
    }
    final class Handle: NSView {
        private var restore: NSRect?
        private var down: (pointer: NSPoint, origin: NSPoint)?
        private var monitor: Any?
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if let monitor { NSEvent.removeMonitor(monitor); self.monitor = nil }
            guard window != nil else { return }
            // Full-size SwiftUI title bars can hit-test to AppKit's titlebar container.
            // Route only the blank strip in this window, before that container swallows the click.
            monitor = NSEvent.addLocalMonitorForEvents(matching:[.leftMouseDown,.leftMouseDragged,.leftMouseUp]) { [weak self] e in
                guard let self, let window = self.window, e.window === window else { return e }
                switch e.type {
                case .leftMouseDown where self.owns(e.locationInWindow):
                    self.mouseDown(with:e); return nil
                case .leftMouseDragged where self.down != nil:
                    self.mouseDragged(with:e); return nil
                case .leftMouseUp where self.down != nil:
                    self.down = nil; return nil
                default: return e
                }
            }
        }
        func owns(_ windowPoint: CGPoint) -> Bool {
            !isHiddenOrHasHiddenAncestor && bounds.intersection(visibleRect).contains(convert(windowPoint,from:nil))
        }
        deinit { if let monitor { NSEvent.removeMonitor(monitor) } }
        override var acceptsFirstResponder: Bool { true }
        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
        override var mouseDownCanMoveWindow: Bool { false }
        override func mouseDown(with event: NSEvent) {
            guard let w = window, let screen = w.screen else { return }
            if event.clickCount == 2 {
                guard !w.styleMask.contains(.fullScreen) else { return }
                let full = screen.visibleFrame
                if abs(w.frame.width-full.width)<2 && abs(w.frame.height-full.height)<2 {
                    w.setFrame(restore ?? full.insetBy(dx:full.width*0.09,dy:full.height*0.09), display:true, animate:true)
                } else { restore = w.frame; w.setFrame(full, display:true, animate:true) }
            } else if !w.styleMask.contains(.fullScreen) {
                down = (w.convertPoint(toScreen: event.locationInWindow), w.frame.origin)
            }
        }
        override func mouseDragged(with event: NSEvent) {
            guard let down, let window else { return }
            let pointer = window.convertPoint(toScreen: event.locationInWindow)
            let origin = NSPoint(x: down.origin.x + pointer.x - down.pointer.x,
                                 y: down.origin.y + pointer.y - down.pointer.y)
            window.setFrameOrigin(origin)
        }
        override func mouseUp(with event: NSEvent) { down = nil }
    }
}
struct ProjectsTab: View {
    @ObservedObject private var joins = JoinRequest.shared
    @ObservedObject private var tabs = DocumentTabs.shared
    @Environment(\.openWindow) private var openWindow
    var body:some View {
        ZStack {
            WorkspaceSurface(tabs:tabs.items,active:tabs.active)
                .allowsHitTesting(!tabs.homeActive).accessibilityHidden(tabs.homeActive)
            if tabs.homeActive {
                VStack(spacing:0) {
                    HStack(spacing:0) {
                        DocumentStrip(id:nil)
                        WindowHeaderDrag().frame(height:WorkspaceChrome.height).frame(minWidth:32,maxWidth:.infinity)
                        AvailableUpdateButton().padding(.trailing, 12)
                    }.padding(.leading,WorkspaceChrome.leading).frame(height:WorkspaceChrome.height)
                    Divider()
                    ProjectHome(selected: $tabs.libraryLocation)
                }
            }
        }.overlay(alignment: .top) { DocumentImportIndicator() }
         .frame(minWidth:860,minHeight:540).ignoresSafeArea(.container,edges:.top)
         .background { HomeHost() }
         .sheet(isPresented:$joins.presented) { JoinRoomSheet(joins.suggestion) }
        .onAppear { let open = openWindow; tabs.openLibrary = { open(id:"projects") } }
    }
    private struct HomeHost:NSViewRepresentable {
        func makeNSView(context:Context)->DocumentTabHost.Host { DocumentTabHost.Host() }
        func updateNSView(_ v:DocumentTabHost.Host, context:Context) { v.attach = { DocumentTabs.shared.attachHome($0) }; v.schedule() }
    }
}
private struct WorkspaceSurface:NSViewRepresentable {
    let tabs:[DocumentTabs.Tab]
    let active:UUID?
    final class Surface:NSView {
        var mounted:[UUID:NSView] = [:]
        var selected:UUID?
        private var shortcutMonitor: Any?
        private var pressedTab: (id: UUID, point: NSPoint, scrollX: CGFloat)?
        private weak var marker: TabTitleRegion.Marker?
        private var edgeTimer: Timer?
        private var lastPoint = NSPoint.zero
        private var resign: NSObjectProtocol?
        private func clearTabGesture(cancel: Bool = true) {
            edgeTimer?.invalidate(); edgeTimer = nil
            if cancel { marker?.drag?.cancel() }
            marker = nil
            pressedTab = nil
        }
        private func follow(_ point: NSPoint) {
            guard let press = pressedTab, let marker, let drag = marker.drag else { return }
            let scrollX = marker.enclosingScrollView?.contentView.bounds.minX ?? 0
            drag.follow(point.x - press.point.x + scrollX - press.scrollX)
        }
        private func scrollStep() {
            guard let scroll = marker?.enclosingScrollView, let doc = scroll.documentView else { return }
            let clip = scroll.contentView, box = clip.bounds, p = clip.convert(lastPoint, from: nil)
            guard p.y >= box.minY-16 && p.y <= box.maxY+16 else { return }
            let edge: CGFloat = 28
            let speed = min(1,max(0,(p.x-box.maxX+edge)/edge)) - min(1,max(0,(box.minX+edge-p.x)/edge))
            let x = min(max(0, doc.bounds.width-box.width), max(0, box.minX + 9*speed))
            guard abs(x-box.minX) > 0.1 else { return }
            clip.scroll(to: NSPoint(x:x,y:box.minY)); scroll.reflectScrolledClipView(clip)
            follow(lastPoint)
        }
        private func handle(_ event: NSEvent) -> NSEvent? {
            if event.type == .keyDown {
                if pressedTab != nil && event.keyCode == 53 { clearTabGesture(); return nil }
                return DocumentTabs.shared.handleQuickCommands(event) ? nil : event
            }
            guard let window, event.window === window else { return event }
            let point = event.locationInWindow
            switch event.type {
            case .leftMouseDown:
                clearTabGesture()
                guard let hit = TabTitleRegion.Marker.at(point, in: window), let id = hit.tab else { return event }
                hit.drag?.cancel()
                marker = hit
                pressedTab = (id, point, hit.enclosingScrollView?.contentView.bounds.minX ?? 0)
            case .leftMouseDragged:
                guard let press = pressedTab, let marker, let drag = marker.drag else { return event }
                if drag.motion == nil {
                    guard abs(point.x-press.point.x) >= 4 else { return nil }
                    drag.begin(press.id, slots: marker.slots())
                    let timer = Timer(timeInterval: 1.0/60, repeats: true) { [weak self] _ in self?.scrollStep() }
                    edgeTimer = timer
                    RunLoop.main.add(timer, forMode: .common)
                }
                lastPoint = point
                follow(point)
            case .leftMouseUp:
                guard let press = pressedTab else { return event }
                if let drag = marker?.drag, drag.motion != nil {
                    follow(point)
                    drag.drop()
                } else if TabTitleRegion.Marker.at(point, in: window)?.tab == press.id {
                    DocumentTabs.shared.select(press.id)
                }
                clearTabGesture(cancel: false)
            default: return event
            }
            return nil
        }
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            clearTabGesture()
            if let shortcutMonitor { NSEvent.removeMonitor(shortcutMonitor); self.shortcutMonitor = nil }
            if let resign { NotificationCenter.default.removeObserver(resign); self.resign = nil }
            guard let window else { return }
            resign = NotificationCenter.default.addObserver(forName: NSWindow.didResignKeyNotification, object: window, queue: .main) { [weak self] _ in self?.clearTabGesture() }
            shortcutMonitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .leftMouseDown, .leftMouseDragged, .leftMouseUp]) { [weak self] event in
                guard let self else { return event }
                return self.handle(event)
            }
        }
        deinit {
            edgeTimer?.invalidate()
            if let resign { NotificationCenter.default.removeObserver(resign) }
            if let shortcutMonitor { NSEvent.removeMonitor(shortcutMonitor) }
        }
    }
    func makeNSView(context:Context)->Surface { Surface() }
    func updateNSView(_ container:Surface, context:Context) {
        let ids = Set(tabs.map(\.id))
        for id in container.mounted.keys.filter({ !ids.contains($0) }) {
            container.mounted.removeValue(forKey:id)?.removeFromSuperview()
        }
        for tab in tabs {
            if container.mounted[tab.id] == nil {
                tab.host.frame = container.bounds
                tab.host.autoresizingMask = [.width,.height]
                tab.host.isHidden = true
                container.addSubview(tab.host)
                container.mounted[tab.id] = tab.host
            }
            tab.host.isHidden = active != tab.id
        }
        guard container.selected != active else { return }
        container.selected = active
        guard let active, let host = container.mounted[active] else { return }
        DispatchQueue.main.async { [weak host] in
            guard let host, !host.isHidden, let window = host.window, window.attachedSheet == nil,
                  !(window.firstResponder is NSTextView) else { return }
            func canvas(in v:NSView)->DrawingView? {
                if let draw = v as? DrawingView { return draw }
                return v.subviews.lazy.compactMap(canvas).first
            }
            if let view = canvas(in:host) { window.makeFirstResponder(view) }
        }
    }
}
