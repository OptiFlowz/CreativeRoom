import SwiftUI
import Combine
import QuartzCore

/// Screen-readable edges of a transformed rectangle. Switch sides at 45° so
/// labels stay upright and follow the geometry, including rotated parents/flips.
struct CanvasLabelEdges {
    struct Edge {
        let start: CGPoint
        let end: CGPoint
        var length: CGFloat { hypot(end.x-start.x, end.y-start.y) }
        var transform: CGAffineTransform {
            let distance = max(length, 0.000001)
            let x = (end.x-start.x)/distance, y = (end.y-start.y)/distance
            return CGAffineTransform(a: x, b: y, c: -y, d: x, tx: start.x, ty: start.y)
        }
        func point(_ x: CGFloat, _ y: CGFloat) -> CGPoint { CGPoint(x: x, y: y).applying(transform) }
    }
    let top: Edge
    let bottom: Edge

    init(rect: CGRect, transform: CGAffineTransform) {
        let points = [CGPoint(x: rect.minX, y: rect.minY), CGPoint(x: rect.maxX, y: rect.minY),
                      CGPoint(x: rect.maxX, y: rect.maxY), CGPoint(x: rect.minX, y: rect.maxY)].map { $0.applying(transform) }
        let edges = (0..<4).map { i -> Edge in
            let a = points[i], b = points[(i+1)%4]
            return a.x <= b.x ? Edge(start: a, end: b) : Edge(start: b, end: a)
        }
        let index = (0..<4).min { a, b in
            let slopeA = abs(edges[a].transform.b), slopeB = abs(edges[b].transform.b)
            if abs(slopeA-slopeB) > 0.000001 { return slopeA < slopeB }
            return edges[a].start.y + edges[a].end.y < edges[b].start.y + edges[b].end.y
        }!
        top = edges[index]
        bottom = edges[(index+2)%4]
    }

    init(_ item: PlacedLayer) { self.init(rect: item.layer.rect, transform: item.toPage) }
}

enum CanvasCommand: String {
    case copy = "Copy", paste = "Paste", pasteHere = "Paste here", pasteOver = "Paste over selection", replace = "Paste to replace", duplicate = "Duplicate", remove = "Delete"
    case group = "Group selection", frame = "Frame selection", ungroup = "Ungroup"
    case layout = "Add auto layout", component = "Create component"
    case front = "Bring to front", back = "Send to back", panels = "Show / hide panels"
    case mask = "Use as mask"
    case rulers = "Show / hide rulers"
    case matching = "Select matching layers", inverse = "Select inverse", tidy = "Tidy up"
    case sameType = "Same type", sameFill = "Same fill", sameStroke = "Same stroke", sameEffects = "Same effects", sameText = "Same text", sameFont = "Same font", sameInstance = "Same instance"
    case forward = "Bring forward", backward = "Send backward"
    case fit = "Zoom to fit", editText = "Edit text", rename = "Rename"
}

struct DesignCanvas: NSViewRepresentable {
    @AppStorage(StudioTheme.preference) private var theme = StudioTheme.device
    var board: Artboard
    var sceneIndex: EditorSceneIndex?
    let vectorToolState: VectorToolState
    @Binding var paintRows: PaintRows?
    @Binding var shaderSelection: UUID?
    @Binding var selection: Set<UUID>
    var marked: Binding<Set<UUID>> = .constant([])
    @Binding var tool: Tool
    let camera: CameraZoom
    var fitRequest: UUID
    var documentSession: UUID
    var viewport: DocumentViewportStore?
    var room: LiveRoom?
    @Binding var crop: ImageCropSession?
    var finishCrop: (Bool) -> Void
    var commentRequest: CommentRequest? = nil
    var didPlaceComment: () -> Void
    var commit: (Artboard) -> Void
    var fitSelection: Bool
    var focusRequest: UUID
    var layerEditRequest: UUID?
    var layerHover: LayerHover
    var renameLayer: (UUID, String) -> Void

    var command: (CanvasCommand) -> Void
    var changeTool: (Tool) -> Void
    var wrapInStack: () -> Void

    var dropMedia: ([URL], CGPoint) -> Void
    var mediaActive: Bool
    var openDesignChat: (() -> Void)? = nil
    var revealLayer: (UUID) -> Void = { _ in }
    var inspecting = false
    var connectPrototype: ((UUID, UUID?) -> Void)? = nil

    var outlineView = false
    var animationPreview: SlideAnimationPreview?
    var textSelectionChanged: (CanvasTextSelection?) -> Void = { _ in }
    var onCanvasReady: ((DrawingView) -> Void)? = nil

    func makeNSView(context: Context) -> DrawingView {
        let view = DrawingView()
        view.vectorTools = vectorToolState
        view.registerForDraggedTypes([.fileURL])
        view.clipsToBounds = true
        view.wantsLayer = true
        view.enableGPUCanvas()
        view.pressureConfiguration = NSPressureConfiguration(pressureBehavior: .primaryDeepClick)
        onCanvasReady?(view)
        return view
    }
    func updateNSView(_ view: DrawingView, context: Context) {
        onCanvasReady?(view)
        view.textSelectionChanged = textSelectionChanged
        view.theme = theme
        let firstLayout = view.lastFit == nil
        let selectionChanged = view.selection != selection
        let reset = view.board.id != board.id || view.lastFit != fitRequest
        if view.board.id != board.id { view.clearPen() }
        let boardChanged = view.board != board
        let zoomRequest = camera.request
        let cameraChanged = zoomRequest?.id != view.lastZoomRequest
        let cursorChanged = view.inspecting != inspecting || view.shaderSelection != shaderSelection || view.crop != crop || view.paintRows != paintRows || reset || boardChanged || cameraChanged || view.selection != selection || view.tool != tool
        let redraw = cursorChanged || view.movies.enabled != mediaActive || view.outlineView != outlineView
        view.outlineView = outlineView
        if boardChanged { view.updateDocumentBoard(board, scene: sceneIndex?.scene(board)) }
        view.crop = crop
        view.editCrop = { crop = $0 }
        view.finishCrop = finishCrop
        view.shaderSelection = shaderSelection
        view.clearShader = { shaderSelection = nil }
        view.paintRows = paintRows
        view.clearPaintRows = { paintRows = nil }
        view.documentSession = documentSession
        if (view.connectPrototype == nil) != (connectPrototype == nil) { view.needsDisplay = true; view.wireEnd = nil }
        view.connectPrototype = connectPrototype
        view.inspecting = inspecting
        view.revealLayer = revealLayer
        view.openDesignChat = openDesignChat
        view.selection = selection
        view.smartMarked = marked.wrappedValue
        view.mark = { marked.wrappedValue = $0 }
        view.updateAnimationPreview(animationPreview, enabled: mediaActive && !reset && !selectionChanged)
        if view.tool == .pen && tool != .pen { view.clearPen() }
        if view.tool != tool || view.board.id != view.commentPage {
            view.closeThread()
            view.commentPage = view.board.id
        }
        view.tool = tool
        if cameraChanged, let zoomRequest {
            view.lastZoomRequest = zoomRequest.id
            view.scale = zoomRequest.scale
        }
        layerHover.canvas = view
        view.sidebarHover = layerHover.sidebarID
        view.hoverChanged = { [weak layerHover] id in layerHover?.setCanvas(id) }
        view.renameLayer = renameLayer
        view.dropMedia = dropMedia
        if view.movies.enabled && !mediaActive { view.liveRoom?.point(nil,page:view.board.id) }
        view.movies.enabled = mediaActive
        view.commit = commit
        view.didPlaceComment = didPlaceComment
        view.select = { selection = $0 }
        view.finishTool = { tool = .select }
        view.zoomChanged = camera.report
        view.fitSelection = fitSelection
        if view.lastFocus != focusRequest {
            view.lastFocus = focusRequest
            DispatchQueue.main.async { [weak view] in
                guard let view, DocumentTabs.shared.active == view.documentSession, !view.isEditingSelection, view.nameField == nil else { return }
                view.window?.makeFirstResponder(view)
            }
        }
        if view.lastLayerEditRequest != layerEditRequest {
            view.lastLayerEditRequest = layerEditRequest
            if let layerEditRequest {
                DispatchQueue.main.async { [weak view] in view?.editSelectedLayer(layerEditRequest, keepingSelection: view?.vectorTools.preserveSelectionOnEntry == true) }
            }
        }
        if view.lastCommentRequest != commentRequest {
            view.lastCommentRequest = commentRequest
            if let request = commentRequest {
                DispatchQueue.main.async { [weak view] in view?.revealThread(request.thread) }
            }
        }
        view.command = command
        view.changeTool = changeTool
        view.wrapInStack = wrapInStack
        view.viewport = viewport
        view.liveRoom = room
        room?.select(selection, page:board.id)
        if firstLayout, let saved = viewport?.current, saved.page == board.id {
            view.pendingViewport = saved
        }
        view.lastFit = fitRequest
        if reset {
            view.cancelGesture()
            view.needsFit = true
            view.needsLayout = true
        }
        let followedCamera = room.flatMap { room in room.following.flatMap { room.pointers[$0]?.camera } }
        if let camera = followedCamera, camera.page == board.id, reset || view.lastFollowCamera != camera {
            view.applyFollowCamera(camera)
        }
        view.lastFollowCamera = followedCamera
        if !reset && (cameraChanged || selectionChanged) { view.rememberViewport() }
        if redraw {
            view.positionEditors()
            view.needsDisplay = true
        }
        if cursorChanged {
            view.window?.invalidateCursorRects(for: view)
            view.scheduleHoverRefresh()
        }
    }
}

final class DrawingView: NSView {
    var revealLayer: (UUID) -> Void = { _ in }
    var inspecting = false {
        didSet {
            if inspecting && !oldValue {
                cancelGesture()
                if vectorID != nil { endVectorEditing() }
                clearPen()
            }
        }
    }
    var connectPrototype: ((UUID, UUID?) -> Void)?
    var wireEnd: CGPoint?
    private var wireSource: PlacedLayer? {
        guard connectPrototype != nil, selection.count == 1, let id = selection.first,
              let item = liveScene.byID[id], item.visible, !item.locked else { return nil }
        return item
    }
    private func wireOrigin(_ item: PlacedLayer) -> CGPoint {
        CGPoint(x: item.rect.maxX + 10/scale, y: item.rect.midY)
    }
    private func drawPrototypeWires(_ graph: PageScene) {
        guard let item = wireSource else { return }
        let start = wireOrigin(item)
        let destinations = item.layer.interactions.compactMap { rule -> CGPoint? in
            guard rule.action.needsDestination, let target = rule.destination, let frame = graph.byID[target], frame.visible else { return nil }
            return CGPoint(x: frame.rect.minX, y: frame.rect.midY)
        }
        let ink = NSColor.systemBlue
        for end in destinations + [wireEnd].compactMap({ $0 }) {
            let handle = min(180/scale, max(30/scale, abs(start.x-end.x)*0.45))
            let path = NSBezierPath()
            path.move(to: start)
            path.curve(to: end, controlPoint1: CGPoint(x: start.x+handle, y: start.y), controlPoint2: CGPoint(x: end.x-handle, y: end.y))
            ink.setStroke(); path.lineWidth = 1.7/scale; path.stroke()
            let arrow = NSBezierPath()
            arrow.move(to: CGPoint(x: end.x-6/scale, y: end.y-4/scale)); arrow.line(to: end)
            arrow.line(to: CGPoint(x: end.x-6/scale, y: end.y+4/scale)); arrow.lineWidth = 2/scale; arrow.stroke()
        }
        let dot = NSBezierPath(ovalIn: CGRect(x: start.x-5/scale, y: start.y-5/scale, width: 10/scale, height: 10/scale))
        NSColor.white.setFill(); dot.fill(); ink.setStroke(); dot.lineWidth = 2/scale; dot.stroke()
    }
    var openDesignChat: (() -> Void)?
    private lazy var chatButton: NSButton = {
        let button = NSButton(image: NSImage(systemSymbolName: "sparkle", accessibilityDescription: nil)!, target: self, action: #selector(showDesignChat))
        button.isBordered = false
        button.imageScaling = .scaleProportionallyDown
        button.contentTintColor = .white
        button.wantsLayer = true
        button.layer?.backgroundColor = NSColor(hex: "7652DA").cgColor
        button.layer?.cornerRadius = 5
        button.toolTip = "Open design chat"
        button.setAccessibilityLabel("Open design chat")
        button.isHidden = true
        addSubview(button)
        return button
    }()
    @objc private func showDesignChat() { openDesignChat?() }

    let movies = MoviePlayback()
    var dropMedia: ([URL], CGPoint) -> Void = { _,_ in }
    private func mediaURLs(_ sender: NSDraggingInfo) -> [URL] {
        let urls = sender.draggingPasteboard.readObjects(forClasses:[NSURL.self],options:[.urlReadingFileURLsOnly:true]) as? [URL] ?? []
        return urls.filter { MediaImport.type($0) != nil || CanvasDocumentImport.supports($0) }
    }
    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation { mediaURLs(sender).isEmpty ? [] : .copy }
    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        let urls = mediaURLs(sender)
        guard !urls.isEmpty else { return false }
        dropMedia(urls,world(convert(sender.draggingLocation,from:nil)))
        return true
    }
    var board = Artboard() {
        didSet {
            surfaceRevision &+= 1
            cachedScene = nil; matchingCache = nil; hitRegions = nil
            if board.id != oldValue.id { textCache.clear() }
            effectsCache.rasters.removeAllObjects()
            refreshPeerDraft()
        }
    }
    private let effectsCache = CanvasEffectCache()
    private let textCache = CanvasTextCache()
    var theme = StudioTheme.device {
        didSet {
            guard theme != oldValue else { return }
            // Glass/effect rasters also depend on the backdrop, not just artwork.
            surfaceRevision &+= 1
            effectsCache.rasters.removeAllObjects()
            needsDisplay = true
        }
    }
    private var darkAppearance: Bool { effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua }
    private var canvasBackground: String { board.canvasBackground(dark: darkAppearance, theme: theme) }
    private var zoomDeadline: CFTimeInterval?
    var lastZoomRequest: UUID?
    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        surfaceRevision &+= 1
        effectsCache.rasters.removeAllObjects()
        textCache.clear()
        needsDisplay = true
    }
    private var cachedScene: PageScene?
    private var liveScene: PageScene {
        if let cachedScene { return cachedScene }
        let scene = board.scene
        cachedScene = scene
        return scene
    }
    private final class PointerOverlay: NSView {
        weak var canvas: DrawingView?
        override var isFlipped: Bool { true }
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
        private var animation: Timer?
        override func draw(_ dirtyRect: NSRect) {
            let visible = canvas?.drawTransfers() == true
            canvas?.drawLivePointers()
            if visible && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion && window != nil {
                guard animation == nil else { return }
                let timer = Timer(timeInterval: 1/20, repeats: true) { [weak self] timer in
                    MainActor.assumeIsolated {
                        guard let self, self.window != nil else { timer.invalidate(); return }
                        self.needsDisplay = true
                    }
                }
                animation = timer
                RunLoop.main.add(timer, forMode: .common)
            } else {
                animation?.invalidate()
                animation = nil
            }
        }
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if window == nil { animation?.invalidate(); animation = nil }
        }
    }
    private lazy var pointerOverlay: PointerOverlay = {
        let overlay = PointerOverlay(frame:bounds)
        overlay.canvas = self; overlay.autoresizingMask = [.width,.height]; overlay.wantsLayer = true
        addSubview(overlay); return overlay
    }()
    private var peerBoard: Artboard?
    private var peerScene: PageScene?
    private var draftSubscription: AnyCancellable?
    private var draftTimer: Timer?
    private func refreshPeerDraft() {
        let base = preview ?? board
        let next = liveRoom?.preview(on:base)
        guard next != peerBoard else { return }
        peerBoard = next; peerScene = next?.scene
        needsDisplay = true; pointerOverlay.needsDisplay = true
    }
    // Sample the latest canvas state, including the trailing event, even during mouse tracking.
    private func queueDraft() {
        guard let room = liveRoom, room.connected, !room.commentOnly else { return }
        let pageID = board.id
        if preview == nil && penNodes.isEmpty && crop == nil {
            draftTimer?.invalidate(); draftTimer = nil
            room.showDraft(RoomDraft(), page:pageID)
            return
        }
        guard draftTimer == nil else { return }
        let timer = Timer(timeInterval:1/60, repeats:false) { [weak self, weak room] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.draftTimer = nil
                guard let room, room.connected, self.board.id == pageID else { return }
                let base = self.previewSource ?? self.board
                var next = self.preview ?? self.crop?.applying(to:self.board) ?? self.board
                if let pen = self.pendingPen(closed:false) { next.place(pen, in:self.penParent) }
                if let draft = try? RoomDraft(from:base, to:next) { room.showDraft(draft, page:pageID) }
            }
        }
        draftTimer = timer; RunLoop.main.add(timer, forMode:.common)
    }
    private var roomUpdates: AnyCancellable?
    private var cameraSubscription: AnyCancellable?
    weak var liveRoom: LiveRoom? {
        didSet {
            guard oldValue !== liveRoom else { return }
            // Camera frames stay in AppKit. SwiftUI only needs to switch pages
            // and update the toolbar percentage when it actually changes.
            cameraSubscription = liveRoom?.followUpdates.sink { [weak self] camera in
                guard let self, camera.page == self.board.id else { return }
                self.lastFollowCamera = camera
                self.applyFollowCamera(camera)
            }
            draftSubscription = liveRoom?.draftChanges.sink { [weak self] in self?.refreshPeerDraft() }
            refreshPeerDraft()
            roomUpdates = liveRoom?.redraw.sink { [weak self] in self?.pointerOverlay.needsDisplay = true }
        }
    }
    // Draw only in the non-interactive presence overlay. Placeholders are
    // never selectable, exported, persisted or included in undo.
    private func drawTransfers() -> Bool {
        guard let room = liveRoom, room.connected, !room.transfers.receiving.isEmpty else { return false }
        let accent = NSColor(hex: "9570FF")
        let angle = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion ? 0 : CACurrentMediaTime().truncatingRemainder(dividingBy: 1) * 360
        var visible = false
        for boxes in room.transfers.receiving.values {
            for box in boxes where box.page == board.id {
                let r = box.rect
                let frame = CGRect(x: origin.x + r.minX * scale, y: origin.y + r.minY * scale,
                                   width: r.width * scale, height: r.height * scale)
                let area = frame.intersection(bounds)
                guard !area.isEmpty else { continue }
                accent.withAlphaComponent(0.12).setFill()
                area.fill()
                let outline = NSBezierPath(rect: frame)
                outline.setLineDash([5, 4], count: 2, phase: 0)
                accent.setStroke()
                outline.lineWidth = 1.5
                outline.stroke()
                let radius = min(15, area.width / 2, area.height / 2)
                guard radius >= 6 else { continue }
                visible = true
                let center = CGPoint(x: area.midX, y: area.midY)
                NSColor.black.withAlphaComponent(0.72).setFill()
                NSBezierPath(ovalIn: CGRect(x: center.x-radius, y: center.y-radius, width: radius*2, height: radius*2)).fill()
                let arc = NSBezierPath()
                arc.appendArc(withCenter: center, radius: radius * 0.54, startAngle: angle, endAngle: angle + 265)
                arc.lineWidth = 2
                arc.lineCapStyle = .round
                NSColor.white.setStroke()
                arc.stroke()
            }
        }
        return visible
    }

    private func drawLivePointers() {
        guard let room = liveRoom, room.connected else { return }
        var labelRows: [UUID:Int] = [:]
        for member in room.members where member.id != room.myID {
            guard let cursor = room.pointers[member.id], cursor.page == board.id else { continue }
            if let ids = cursor.selection, !ids.isEmpty {
                let graph = peerScene ?? liveScene
                NSGraphicsContext.saveGraphicsState()
                let transform = NSAffineTransform()
                transform.translateX(by:origin.x, yBy:origin.y); transform.scale(by:scale); transform.concat()
                member.color.setStroke()
                for id in ids {
                    guard let item = graph.byID[id], item.visible else { continue }
                    let outline = item.inPage(CGPath(rect:item.layer.rect, transform:nil))
                    outline.lineWidth = 2 / scale; outline.stroke()
                }
                NSGraphicsContext.restoreGraphicsState()
                // Keep attribution attached to the selection when the pointer leaves the canvas.
                if let anchor = graph.ordered.first(where:{ $0.visible && ids.contains($0.id) }) {
                    let row = labelRows[anchor.id,default:0]; labelRows[anchor.id] = row + 1
                    let r = anchor.visualRect
                    let pt = CGPoint(x:origin.x+r.minX*scale, y:origin.y+r.minY*scale-17-CGFloat(row)*16)
                    let name = String(member.profile.name.prefix(24)) as NSString
                    let ink = member.color.blended(withFraction:0.35,of:.black) ?? member.color
                    let attrs: [NSAttributedString.Key:Any] = [.font:NSFont.systemFont(ofSize:10,weight:.semibold),
                        .foregroundColor:Self.prefersDarkInk(on:ink) ? NSColor.black : NSColor.white]
                    let badge = CGRect(origin:pt, size:CGSize(width:name.size(withAttributes:attrs).width+8,height:15))
                    ink.setFill(); NSBezierPath(roundedRect:badge,xRadius:3,yRadius:3).fill()
                    name.draw(at:CGPoint(x:pt.x+4,y:pt.y+1),withAttributes:attrs)
                }
            }
            guard let p = cursor.point else { continue }
            let at = CGPoint(x:origin.x + scale*p.x, y:origin.y + scale*p.y)
            guard bounds.insetBy(dx:-120,dy:-40).contains(at) else { continue }
            let path = NSBezierPath()
            path.move(to:at)
            for (x,y) in [(2,17),(6,12),(12,11)] { path.line(to:CGPoint(x:at.x+CGFloat(x),y:at.y+CGFloat(y))) }
            path.close(); member.color.setFill(); path.fill(); NSColor.white.setStroke(); path.lineWidth=1; path.stroke()
            let label = String(member.profile.name.prefix(24)) as NSString
            let backing = member.color.blended(withFraction:0.3,of:.black) ?? member.color
            let attrs: [NSAttributedString.Key:Any] = [.font:NSFont.systemFont(ofSize:10,weight:.semibold), .foregroundColor:Self.prefersDarkInk(on: backing) ? NSColor.black : NSColor.white]
            let labelRect = CGRect(x:at.x+8,y:at.y+14,width:label.size(withAttributes:attrs).width+10,height:17)
            backing.setFill()
            NSBezierPath(roundedRect:labelRect,xRadius:4,yRadius:4).fill()
            label.draw(at:CGPoint(x:labelRect.minX+5,y:labelRect.minY+2),withAttributes:attrs)
        }
    }
    var crop: ImageCropSession? { didSet { if oldValue != crop { queueDraft() } } }
    var editCrop: (ImageCropSession) -> Void = { _ in }
    var finishCrop: (Bool) -> Void = { _ in }
    var shaderSelection: UUID?
    var clearShader: () -> Void = {}
    var paintRows: PaintRows?
    var clearPaintRows: () -> Void = {}
    var smartMarked = Set<UUID>()
    var mark: (Set<UUID>) -> Void = { _ in }
    private var previousPaste: (page: UUID, changeCount: Int, targets: Set<UUID>)?
    var selection: Set<UUID> = [] {
        didSet {
            if selection != oldValue {
                previousPaste = nil
                smartMarked = []
                liveRoom?.select(selection, page:board.id)
                matchingCache = nil
                if let vectorID, !selection.contains(vectorID) { endVectorEditing() }
            }
        }
    }
    private var matchingCache: Set<UUID>?
    private var matching: Set<UUID> {
        if let matchingCache { return matchingCache }
        let ids = selection.reduce(into: Set<UUID>()) { $0.formUnion(liveScene.matchingLayers(for: $1)) }
        matchingCache = ids
        return ids
    }
    private var showingMatches = false
    var outlineView = false
    var tool = Tool.select {
        didSet { if tool != oldValue && ![Tool.select,.direct].contains(tool) && vectorID != nil { endVectorEditing() } }
    }
    var scale = 1.0
    var canvasInsets = NSEdgeInsetsZero {
        didSet {
            if showRulers && (oldValue.left != canvasInsets.left || oldValue.right != canvasInsets.right) {
                pendingOverlayDisplay = true
                artworkOverlay?.needsDisplay = true
            }
        }
    }
    var documentSession = UUID()
    var lastFit: UUID?
    var needsFit = true
    weak var viewport: DocumentViewportStore?
    var lastFollowCamera: RoomCamera?
    func applyFollowCamera(_ camera: RoomCamera) {
        pendingViewport = nil
        needsFit = false
        cameraCenter = camera.center
        offset = .zero
        scale = camera.zoom
        interactiveUpdate()
        rememberViewport(continuous: true)
        positionEditors()
        window?.invalidateCursorRects(for:self)
        needsDisplay = true
    }
    private func publishCamera() {
        let center = CGPoint(x:cameraCenter.x - offset.x / scale, y:cameraCenter.y - offset.y / scale)
        liveRoom?.movedCamera(RoomCamera(page:board.id, center:center, zoom:scale))
    }
    var pendingViewport: DocumentViewport?
    func rememberViewport(continuous: Bool = false) {
        guard !needsFit, bounds.width > 100, bounds.height > 120 else { return }
        let center = CGPoint(x: cameraCenter.x - offset.x / scale, y: cameraCenter.y - offset.y / scale)
        publishCamera()
        viewport?.record(DocumentViewport(page: board.id, selection: selection, center: center, zoom: scale), continuous: continuous && window != nil)
    }
    var commit: (Artboard) -> Void = { _ in }
    var select: (Set<UUID>) -> Void = { _ in }
    var finishTool: () -> Void = {}
    var didPlaceComment: () -> Void = {}
    var zoomChanged: (Double) -> Void = { _ in }
    var fitSelection = false
    var lastFocus: UUID?
    var lastLayerEditRequest: UUID?
    var isEditingSelection: Bool { editingID.map(selection.contains) ?? false }
    var inlineText: CanvasTextView?
    var sidebarHover: UUID? {
        didSet {
            if sidebarHover != oldValue {
                updateHoverOverlay()
                invalidateHighlight(oldValue ?? canvasHover)
                invalidateHighlight(sidebarHover ?? canvasHover)
            }
        }
    }
    private var canvasHover: UUID?
    var hoverChanged: (UUID?) -> Void = { _ in }
    var renameLayer: (UUID, String) -> Void = { _, _ in }
    var nameField: NameField?
    private var nameID: UUID?

    var textSelectionChanged: (CanvasTextSelection?) -> Void = { _ in }
    private var editingID: UUID? { didSet { surfaceRevision &+= 1; effectsCache.rasters.removeAllObjects() } }
    private var vectorID: UUID?
    private var selectedEdge: EditableVector.Index?
    private var handleVertices: Set<EditableVector.Index> { selectedEdge == nil ? selectedVertices : [] }
    private var selectedVertices: Set<EditableVector.Index> = [] {
        didSet { if oldValue != selectedVertices { refreshVectorInspector() } }
    }
    var vectorTools = VectorToolState()
    private var hoverSegment: EditableVector.Index?
    private var hoverRegion: Int?
    private var widthPointID: UUID?
    private var builderRegions: [CGPath] = []
    private var builderResult: UUID?
    private var paintedRegions = Set<Int>()
    private var lastBrushPoint: CGPoint?

    fileprivate func editSelectedLayer(_ id: UUID, keepingSelection: Bool = false) {
        guard let item = liveScene.byID[id], item.layer.kind.supportsPointEditing else { startEditing(id); return }
        guard liveRoom?.commentOnly != true, EditableVector(item) != nil else { return }
        cancelGesture()
        clearPaintRows()
        clearShader()
        if !keepingSelection { choose([id]) }
        vectorTools.preserveSelectionOnEntry = false
        vectorID = id
        selectedEdge = nil
        selectedVertices = []
        widthPointID = nil
        vectorTools.tool = .move
        vectorTools.paint = item.layer.paint ?? LayerPaint(item.layer.fill)
        showVectorTools()
        window?.makeFirstResponder(self)
        needsDisplay = true
    }

    private func endVectorEditing() {
        vectorID = nil
        selectedVertices = []
        refreshVectorInspector()
        hoverSegment = nil
        hoverRegion = nil
        cancelGesture()
    }

    private var penNodes: [PenNode] = [] { didSet { queueDraft() } }
    private var penParent: UUID?
    private var penID = UUID()
    private var guides: [CGRect] = []
    private var gapGuides: [GapGuide] = []
    private var spacePan = false
    private var drawParent: UUID?
    private var dragSource: Artboard?
    private var previewSource: Artboard?
    private var moveBase: Artboard?
    private var moving: Set<UUID> = []
    private var moveSnapBounds = CGRect.null
    private var moveAlignmentTargets: [CGRect] = []
    private var moveGapTargets: [CGRect] = []
    private var cameraCenter = CGPoint.zero

    var changeTool: (Tool) -> Void = { _ in }
    var wrapInStack: () -> Void = {}

    private var offset = CGPoint.zero
    private var origin: CGPoint {
        CGPoint(x: (bounds.width - 2 * cameraCenter.x * scale) / 2 + offset.x,
                y: (bounds.height - 2 * cameraCenter.y * scale) / 2 + offset.y - 10)
    }
    private enum Gesture {
        case vector(EditableVector, EditableVector.Target)
        case vectorSegment(EditableVector, EditableVector.SegmentHit)
        case vectorWidth(StrokeAxis, StrokeWidthPoint, Bool), vectorBuild
        case vectorLasso(Set<EditableVector.Index>), vectorCut(EditableVector), vectorPaint, vectorErase
        case crop(ImageCropSession, ImageCropSession.Target)
        case shader(CanvasShader)
        case gradient(CanvasGradient, CanvasGradient.Target)
        case rotate(pivot: CGPoint, base: Double)
        case guide(CanvasGuide)
        case stackSpacing(CanvasStackSpacing)
        case smartGap(SelectionSpacing, CGAffineTransform), smartMove(UUID, SmartSelection)
        case move, resize(ResizeHandle), draw(ShapeKind), pan, marquee
    }
    private var turnReadout: (point: CGPoint, angle: Double, delta: Double)?
    private var gesture: Gesture?
    private var start = CGPoint.zero
    private var screenStart = CGPoint.zero
    private var originalOffset = CGPoint.zero
    private var animationID: UUID?
    private var animation: SlideAnimationPreview?
    private var animationStart: CFTimeInterval = 0
    private var animationTimer: Timer?

    func updateAnimationPreview(_ request: SlideAnimationPreview?, enabled: Bool) {
        guard enabled, let request, selection.contains(request.layer) else {
            if animation != nil { finishAnimation() }
            animationID = request?.id
            return
        }
        guard request.id != animationID else { return }
        finishAnimation()
        animationID = request.id
        animation = request
        animationStart = CACurrentMediaTime()
        let duration = request.effect.kind.instant ? 0.4 : Double(request.effect.duration) / 1000
        let timer = Timer(timeInterval: 1 / 60, repeats: true) { [weak self] timer in
            guard let self else { timer.invalidate(); return }
            if CACurrentMediaTime() - self.animationStart >= duration || self.window == nil { self.finishAnimation() }
            self.needsDisplay = true
        }
        animationTimer = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    private func finishAnimation() {
        animationTimer?.invalidate()
        animationTimer = nil
        animation = nil
        needsDisplay = true
    }

    private var animatedBoard: Artboard? {
        guard let animation, let index = board.layers.firstIndex(where: { $0.id == animation.layer }) else { return nil }
        let effect = animation.effect
        var result = board
        let elapsed = CACurrentMediaTime() - animationStart
        if effect.kind.instant && elapsed < 0.18 {
            if effect.kind.entrance { result.layers[index].visible = false }
        } else {
            effect.sample(min(1, elapsed * 1000 / Double(effect.length)), base: board.layers[index],
                          size: animation.slideSize, into: &result.layers[index])
        }
        return result
    }

    private var preview: Artboard? { didSet { queueDraft(); if peerBoard != nil { refreshPeerDraft() } } }
    private var initialSelection: Set<UUID> = []
    private var clickSelection: Set<UUID>?
    private var deepMarqueeFromFrame = false
    private var moveStarted = false
    private var marqueeMatches: Set<UUID> = []
    private var marquee: CGRect?
    private var ink: [CGPoint] = []
    private var draftID = UUID()
    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { true }

    override func layout() {
        super.layout()
        if needsFit, bounds.width > 100, bounds.height > 120 {
            needsFit = false
            let rect = liveScene.bounds(of: fitSelection && !selection.isEmpty ? selection : nil)
            let visibleWidth = max(120, bounds.width - canvasInsets.left - canvasInsets.right)
            scale = rect.isNull ? 1 : max(0.005, min(2, (visibleWidth - 66) / max(1, rect.width), (bounds.height - 124) / max(1, rect.height)))
            cameraCenter = rect.isNull ? .zero : CGPoint(x: rect.midX, y: rect.midY)
            if let saved = pendingViewport, saved.page == board.id {
                cameraCenter = saved.center
                scale = saved.zoom
                offset = .zero
            } else {
                offset = CGPoint(x: (canvasInsets.left - canvasInsets.right) / 2, y: 0)
            }
            pendingViewport = nil
            rememberViewport()
            positionEditors()
            DispatchQueue.main.async { [weak self] in
                if let self { zoomChanged(scale) }
            }
            needsDisplay = true
        }
    }

    private func showsChatLauncher(_ item: PlacedLayer) -> Bool {
        selection.count == 1 && selection.contains(item.id) && !item.locked && openDesignChat != nil &&
            tool == .select && gesture == nil && vectorID == nil && editingID == nil && crop == nil
    }

    // Screen points, independent of the current zoom and the length of the frame name.
    private let chatButtonWidth: CGFloat = 20
    private let chatCornerClearance: CGFloat = 10
    private func titleRoom(_ item: PlacedLayer) -> CGFloat {
        max(0, CanvasLabelEdges(item).top.length * scale - chatButtonWidth - chatCornerClearance - 5)
    }

    private func frameTitle(at point: CGPoint, in scene: PageScene) -> PlacedLayer? {
        let font = NSFont.systemFont(ofSize: 11, weight: .medium)
        return scene.titledFrames.last { item in
            guard !item.locked else { return false }
            let local = point.applying(CanvasLabelEdges(item).top.transform.inverted())
            guard (-19 ... -1).contains(local.y * scale) else { return false }
            let width = (item.layer.name as NSString).size(withAttributes: [.font: font]).width
            let fullWidth = width + (item.layer.isSection == true ? 16 : 5)
            let hitWidth = showsChatLauncher(item) ? min(fullWidth, titleRoom(item)) : fullWidth
            return CGRect(x: -2/scale, y: -19/scale,
                          width: hitWidth / scale, height: 18/scale).contains(local)
        }
    }

    private func startRename(_ item: PlacedLayer) {
        guard !item.locked, nameField == nil else { return }
        cancelGesture()
        choose([item.id])
        nameID = item.id
        let field = NameField(name: item.layer.name) { [weak self] value in
            guard let self else { return }
            self.nameField?.removeFromSuperview()
            self.nameField = nil
            self.nameID = nil
            if let value { self.renameLayer(item.id, value) }
            self.needsDisplay = true
        }
        nameField = field
        positionEditors()
        addSubview(field)
    }

    override func pressureChange(with event: NSEvent) {
        let location = convert(event.locationInWindow, from: nil)
        if !inspecting, event.stage == 2, tool == .select, hypot(location.x-screenStart.x, location.y-screenStart.y) < 5,
           let title = frameTitle(at: world(location), in: liveScene) {
            startRename(title)
        } else { super.pressureChange(with: event) }
    }

    override func resetCursorRects() {
        super.resetCursorRects()
        addCursorRect(bounds, cursor: tool == .hand ? .openHand : tool == .select ? .arrow : tool == .text ? .iBeam : .crosshair)
        if let crop, !spacePan {
            let box = crop.imageBox.applying(crop.transform)
            let r = CGRect(x: origin.x + box.minX * scale, y: origin.y + box.minY * scale,
                           width: box.width * scale, height: box.height * scale)
            if r.intersects(bounds) { addCursorRect(r.intersection(bounds), cursor: .openHand) }
            for handle in ResizeHandle.allCases {
                let page = handle.anchor(in: crop.imageBox).applying(crop.transform)
                let p = CGPoint(x:origin.x+page.x*scale,y:origin.y+page.y*scale)
                let box = CGRect(x: p.x-8, y: p.y-8, width: 16, height: 16)
                if box.intersects(bounds) { addCursorRect(box.intersection(bounds), cursor: handle.cursor) }
            }
            return
        }
        if let vectorID, let item = liveScene.byID[vectorID], let vector = EditableVector(item) {
            if vectorTools.tool != .move { addCursorRect(bounds, cursor: .crosshair) }
            for marker in vector.markers(selected: handleVertices) where [.bend, .move].contains(vectorTools.tool) {
                let area = CGRect(x: origin.x+marker.point.x*scale-6, y: origin.y+marker.point.y*scale-6, width: 12, height: 12)
                if area.intersects(bounds) { addCursorRect(area.intersection(bounds), cursor: .openHand) }
            }
            return
        }
        if let geometry = rotationGeometry {
            for spot in geometry.spots(scale: scale) {
                let p = spot.applying(geometry.transform)
                let r = CGRect(x: origin.x+p.x*scale-7, y: origin.y+p.y*scale-7, width: 14, height: 14).intersection(bounds)
                if !r.isEmpty { addCursorRect(r, cursor: Self.turnCursor(at:p, around:geometry.pivot)) }
            }
        }
        guard let item = resizeTarget else { return }
        let screen = CGRect(x: origin.x + item.rect.minX * scale, y: origin.y + item.rect.minY * scale,
                            width: item.rect.width * scale, height: item.rect.height * scale)
        for handle in ResizeHandle.allCases where abs(item.pageAngle) < 0.000001 {
            let area = handle.hitArea(in: screen, tolerance: 6).intersection(bounds)
            if !area.isEmpty { addCursorRect(area, cursor: handle.cursor) }
        }
        if let shader = CanvasShader(shaderSelection,selection:selection,scene:liveScene) {
            let point = shader.center
            let area = CGRect(x:origin.x+point.x*scale-9,y:origin.y+point.y*scale-9,width:18,height:18)
            if area.intersects(bounds) { addCursorRect(area.intersection(bounds),cursor:.openHand) }
        }
        if let gradient = gradient(in: liveScene) {
            for marker in gradient.markers(scale: scale) {
                let p = marker.center
                let box = CGRect(x: origin.x+p.x*scale-9, y: origin.y+p.y*scale-9, width: 18, height: 18)
                if box.intersects(bounds) { addCursorRect(box.intersection(bounds), cursor: .openHand) }
            }
        }
    }

    private func gradient(in scene: PageScene) -> CanvasGradient? {
        guard tool == .select, !spacePan, editingID == nil else { return nil }
        return CanvasGradient(paintRows, selection: selection, scene: scene)
    }

    private static func turnCursor(at point: CGPoint, around center: CGPoint) -> NSCursor {
        let octant = Int((atan2(point.x-center.x, center.y-point.y) * 4 / .pi).rounded())
        return turnCursors[(octant+8)%8]
    }
    // NSCursor has no public rotation preset. Use the system's vector pointer artwork
    // when present, with a scalable SF Symbol on systems that lay out resources differently.
    private static let turnCursors: [NSCursor] = {
        let folder = URL(fileURLWithPath: "/System/Library/PrivateFrameworks/AccessibilitySupport.framework/Frameworks/AccessibilityFoundation.framework/Resources/Cursors", isDirectory: true)
        // From north clockwise. The artwork is named for its arrow tips, not its convex side.
        return ["SouthEastSouthWest", "SouthWest", "NorthWestSouthWest", "NorthWest",
                "NorthEastNorthWest", "NorthEast", "NorthEastSouthEast", "SouthEast"].map { direction in
            func page(_ part: String) -> CGPDFPage? {
                let url = folder.appendingPathComponent("rotate" + direction + "-" + part + ".pdf")
                return CGPDFDocument(url as CFURL)?.page(at: 1)
            }
            guard let fill = page("bottom"), let outline = page("top") else { return fallbackTurnCursor }
            let size = CGSize(width: 40, height: 40) // The 32 pt source page includes transparent margins.
            let image = NSImage(size: size)
            for scale in [1, 2, 3] {
                let pixels = Int(size.width) * scale
                guard let cg = CGContext(data: nil, width: pixels, height: pixels, bitsPerComponent: 8,
                                         bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                         bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { continue }
                let bounds = CGRect(x: 0, y: 0, width: pixels, height: pixels)
                func draw(_ mask: CGPDFPage, color: CGColor) {
                    cg.beginTransparencyLayer(auxiliaryInfo: nil)
                    cg.saveGState()
                    let pageBounds = mask.getBoxRect(.mediaBox)
                    cg.scaleBy(x: bounds.width / pageBounds.width, y: bounds.height / pageBounds.height)
                    cg.translateBy(x: -pageBounds.minX, y: -pageBounds.minY)
                    cg.drawPDFPage(mask)
                    cg.restoreGState()
                    cg.setBlendMode(.sourceIn)
                    cg.setFillColor(color)
                    cg.fill(bounds)
                    cg.endTransparencyLayer()
                }
                draw(fill, color: .black)
                draw(outline, color: .white)
                if let raster = cg.makeImage() {
                    let rep = NSBitmapImageRep(cgImage: raster)
                    rep.size = size
                    image.addRepresentation(rep)
                }
            }
            guard !image.representations.isEmpty else { return fallbackTurnCursor }
            return NSCursor(image: image, hotSpot: CGPoint(x: size.width/2, y: size.height/2))
        }
    }()

    private static let fallbackTurnCursor: NSCursor = {
        guard let symbol = NSImage(systemSymbolName: "arrow.clockwise", accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: 18, weight: .semibold)) else { return .arrow }
        return NSCursor(image: symbol, hotSpot: CGPoint(x: symbol.size.width/2, y: symbol.size.height/2))
    }()

    private struct RotationGeometry {
        let box: CGRect
        let transform: CGAffineTransform
        let base: Double
        var pivot: CGPoint { CGPoint(x: box.midX, y: box.midY).applying(transform) }
        func spots(scale: CGFloat) -> [CGPoint] {
            let outer = box.insetBy(dx: -10/scale, dy: -10/scale)
            return [ResizeHandle.topLeft, .topRight, .bottomLeft, .bottomRight].map { $0.anchor(in: outer) }
        }
        func hits(_ p: CGPoint, scale: CGFloat) -> Bool {
            let local = p.applying(transform.inverted())
            guard !box.insetBy(dx: -6/scale, dy: -6/scale).contains(local) else { return false }
            return spots(scale: scale).contains { abs(local.x-$0.x)*scale <= 8 && abs(local.y-$0.y)*scale <= 8 }
        }
    }
    private var rotationGeometry: RotationGeometry? {
        guard !inspecting, liveRoom?.commentOnly != true, tool == .select, !spacePan, crop == nil,
              vectorID == nil, editingID == nil, !selection.isEmpty else { return nil }
        if let item = resizeTarget { return RotationGeometry(box: item.layer.rect, transform: item.toPage, base: item.layer.angle) }
        guard selection.count > 1 else { return nil }
        let roots = liveScene.roots(of: selection)
        guard roots.allSatisfy({ liveScene.byID[$0].map { $0.visible && !$0.locked } == true }) else { return nil }
        let box = roots.compactMap { liveScene.byID[$0]?.visualRect }.reduce(CGRect.null) { $0.union($1) }
        return box.isNull ? nil : RotationGeometry(box: box, transform: .identity, base: 0)
    }

    private var resizeTarget: PlacedLayer? {
        guard !inspecting, vectorID == nil, [.select, .scale].contains(tool), !spacePan, selection.count == 1, let id = selection.first,
              let item = liveScene.byID[id], item.visible, !item.locked else { return nil }
        return item
    }

    private func world(_ p: CGPoint) -> CGPoint {
        CGPoint(x: (p.x - origin.x) / scale, y: (p.y - origin.y) / scale)
    }

    private func corners(_ r: CGRect) -> [CGPoint] {
        [.init(x: r.minX, y: r.minY), .init(x: r.maxX, y: r.minY),
         .init(x: r.maxX, y: r.maxY), .init(x: r.minX, y: r.maxY)]
    }
    private func box(_ a: CGPoint, _ b: CGPoint) -> CGRect {
        CGRect(x: min(a.x,b.x), y: min(a.y,b.y), width: abs(b.x-a.x), height: abs(b.y-a.y))
    }

    private var modifierMonitor: Any?
    private var hoverTracking: NSTrackingArea?
    private var pointer: CGPoint?
    private var measurementTarget: UUID?
    private var showRulers: Bool { UserDefaults.standard.bool(forKey:"canvasRulers") }
    private var glow: CGPoint?
    private var glowLink: CADisplayLink?
    private var lastGlowTime: CFTimeInterval?
    private var interactionDeadline: CFTimeInterval = 0
    private var lastSoftwareScale: CGFloat?
    private var refineImages = false
    override func viewWillMove(toWindow newWindow: NSWindow?) {
        if newWindow !== window {
            if let modifierMonitor { NSEvent.removeMonitor(modifierMonitor) }
            modifierMonitor = nil
            if let newWindow {
                modifierMonitor = NSEvent.addLocalMonitorForEvents(matching: .flagsChanged) { [weak self, weak newWindow] event in
                    if let self, newWindow?.isKeyWindow == true, let pointer = self.pointer {
                        self.track(pointer, flags: event.modifierFlags)
                    }
                    return event
                }
            }
            viewport?.flush()
            effectsCache.zooming = false
            zoomDeadline = nil
            stopGlow(); pointer = nil; glow = nil; intensity = 0
        }
        super.viewWillMove(toWindow:newWindow)
    }
    private func stopGlow() { glowLink?.invalidate(); glowLink = nil; lastGlowTime = nil }
    private final class GlowTarget: NSObject {
        weak var canvas: DrawingView?
        @objc func step(_ link: CADisplayLink) { canvas?.advanceGlow(link) }
    }
    private var intensity = 0.0
    private var glowRadius: CGFloat { max(38, min(145, 85 * sqrt(scale))) }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let hoverTracking { removeTrackingArea(hoverTracking) }
        let area = NSTrackingArea(rect: .zero, options: [.mouseMoved, .mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect],
                                  owner: self, userInfo: nil)
        addTrackingArea(area)
        hoverTracking = area
    }

    private func invalidateHighlight(_ id: UUID?) {
        guard let id, let item = liveScene.byID[id], item.visible else { return }
        let permanentTitle = item.layer.kind == .frame && (item.depth == 0 || item.layer.parentID.flatMap { liveScene.byID[$0]?.layer.isSection } == true)
        if let hoverOverlay, !hoverOverlay.isHidden, item.roundedClips.isEmpty {
            if permanentTitle {
                artworkOverlay?.setNeedsDisplay(CGRect(x: bounds.minX, y: origin.y + item.rect.minY * scale - 21, width: bounds.width, height: 24))
            }
            return
        }
        let rect = item.pathInPage().bounds
        let outline = CGRect(x: origin.x + rect.minX * scale, y: origin.y + rect.minY * scale,
                             width: rect.width * scale, height: rect.height * scale)
        // When Metal owns the artwork, hover only changes the overlay above it.
        let surface: NSView = artworkOverlay.flatMap { $0.isHidden ? nil : $0 } ?? self
        surface.setNeedsDisplay(outline.insetBy(dx: -3, dy: -3))
        if permanentTitle {
            surface.setNeedsDisplay(CGRect(x: bounds.minX, y: origin.y + item.rect.minY * scale - 21, width: bounds.width, height: 24))
        }
    }

    private func track(_ position: CGPoint?, flags: NSEvent.ModifierFlags = NSEvent.modifierFlags) {
        if let vectorID, gesture == nil, let item = liveScene.byID[vectorID], let vector = EditableVector(item) {
            let point = position.map(world)
            let segment = point.flatMap { vector.nearestSegment(to: $0, within: 7/scale)?.index }
            let region = vectorTools.tool == .paint ? point.flatMap { vector.region(at: $0) } : nil
            if segment != hoverSegment || region != hoverRegion || [.erase,.builder,.width].contains(vectorTools.tool) {
                hoverSegment = segment; hoverRegion = region; needsDisplay = true
            }
        }
        let show = vectorID == nil && position != nil && tool == .select && gesture == nil && flags.contains(.shift) && !flags.contains(.command)
        if show != showingMatches { showingMatches = show; needsDisplay = true }
        liveRoom?.point(position.map(world),page:board.id)
        let id = position.flatMap { screen -> UUID? in
            guard vectorID == nil, tool == .select, !spacePan, crop == nil, gesture == nil, editingID == nil, nameID == nil else { return nil }
            let point = world(screen)
            if let title = frameTitle(at: point, in: liveScene) { return title.id }
            if resizeHandle(at: point) != nil { return nil }
            return pick(at: point, flags: flags)?.id
        }
        if canvasHover != id {
            let old = canvasHover
            canvasHover = id
            if sidebarHover == nil {
                updateHoverOverlay()
                invalidateHighlight(old)
                invalidateHighlight(id)
            }
            hoverChanged(id)
        }
        let measure = flags.contains(.option) && gesture == nil && !selection.isEmpty ? id : nil
        if measurementTarget != measure { measurementTarget = measure; needsDisplay = true }
        pointer = position
        if glow == nil { glow = position }
        startDisplayUpdates()
    }
    fileprivate func scheduleHoverRefresh() {
        guard pointer != nil else { return }
        // Updating the sidebar hover writes a SwiftUI binding. Refresh after
        // representable updates, once layout and the camera have settled.
        DispatchQueue.main.async { [weak self] in
            guard let self, let pointer, gesture == nil else { return }
            track(pointer)
        }
    }

    private func interactiveUpdate() {
        interactionDeadline = CACurrentMediaTime()+0.12
        startDisplayUpdates()
    }
    private func startDisplayUpdates() {
        guard glowLink == nil, window != nil else { return }
        let target = GlowTarget()
        target.canvas = self
        let link = displayLink(target:target, selector:#selector(GlowTarget.step(_:)))
        let hz = Float(max(1,window?.screen?.maximumFramesPerSecond ?? 60))
        link.preferredFrameRateRange = CAFrameRateRange(minimum:min(60,hz),maximum:hz,preferred:hz)
        glowLink = link
        link.add(to:.main, forMode:.common)
    }
    private func advanceGlow(_ link: CADisplayLink) {
        let prior = glow, lastIntensity = intensity
        let dt = max(0.001,min(0.1,link.targetTimestamp - (lastGlowTime ?? link.timestamp)))
        lastGlowTime = link.targetTimestamp
        let speed = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion ? 1 : 1 - exp(-21.4*dt)
        if let pointer, let current = glow {
            glow = CGPoint(x:current.x+(pointer.x-current.x)*speed,y:current.y+(pointer.y-current.y)*speed)
        }
        intensity += ((pointer == nil ? 0 : 1) - intensity)*speed
        if prior != glow || abs(lastIntensity-intensity)>0.001 {
            invalidatingGlow = true
            for p in [prior,glow].compactMap({$0}) {
                setNeedsDisplay(CGRect(origin:p,size:.zero).insetBy(dx:-glowRadius-3,dy:-glowRadius-3))
            }
            invalidatingGlow = false
        }
        if let zoomDeadline, link.timestamp >= zoomDeadline {
            effectsCache.zooming = false
            self.zoomDeadline = nil
            needsDisplay = true
        }
        let interacting = link.timestamp < interactionDeadline || zoomDeadline != nil
        if !interacting {
            viewport?.flush()
            if refineImages { refineImages = false; needsDisplay = true }
        }
        if interacting && needsDisplay { displayIfNeeded() }
        let settled = pointer.map { p in glow.map { hypot($0.x-p.x,$0.y-p.y)<0.3 } ?? true } ?? true
        if !interacting && settled && (pointer == nil ? intensity < 0.01 : intensity > 0.99) {
            if pointer == nil { glow = nil }
            stopGlow()
        }
    }

    override func mouseMoved(with event: NSEvent) {
        let p = convert(event.locationInWindow, from: nil)
        track(p, flags: event.modifierFlags)
        guard gesture == nil, let geometry = rotationGeometry else { return }
        if geometry.hits(world(p), scale: scale) { Self.turnCursor(at: world(p), around: geometry.pivot).set() }
        else if let item = resizeTarget, abs(item.pageAngle) > 1e-6 {
            (resizeHandle(at: world(p))?.cursor ?? .arrow).set()
        }
    }
    override func mouseEntered(with event: NSEvent) { mouseMoved(with: event) }
    override func mouseExited(with event: NSEvent) { track(nil) }

    private var gridTile: CGImage?
    private var gridDotRadius = -1.0
    private var gridDotColor: NSColor?
    private func drawGrid(in rect: CGRect, background: NSColor) {
        // Change grid level as the camera zooms so fine dots never collapse into a solid field.
        var pitch = 16 * scale
        while pitch < 8 { pitch *= 2 }
        while pitch > 32 { pitch /= 2 }
        let radius = min(1.25, max(0.55, sqrt(scale) * 0.8))
        guard let cg = NSGraphicsContext.current?.cgContext else { return }
        let density = max(1,hypot(cg.ctm.a,cg.ctm.b))
        let pixels = max(4,Int((pitch*density).rounded()))
        let dotRadius = radius/pitch*CGFloat(pixels)
        let darkInk = Self.prefersDarkInk(on: background)
        let dotColor = theme.canvasDots(darkInk: darkInk)
        // One tiny repeatable tile replaces thousands of Bezier ovals per camera event.
        if gridTile?.width != pixels || abs(gridDotRadius-dotRadius) > 0.04 || gridDotColor != dotColor {
            if let ctx = CGContext(data:nil,width:pixels,height:pixels,bitsPerComponent:8,bytesPerRow:0,
                space:CGColorSpaceCreateDeviceRGB(),bitmapInfo:CGImageAlphaInfo.premultipliedLast.rawValue) {
                ctx.setFillColor(dotColor.cgColor)
                let c = CGFloat(pixels)/2
                ctx.fillEllipse(in:CGRect(x:c-dotRadius,y:c-dotRadius,width:2*dotRadius,height:2*dotRadius))
                gridTile = ctx.makeImage(); gridDotRadius = dotRadius; gridDotColor = dotColor
            }
        }
        if let gridTile {
            cg.saveGState(); cg.clip(to:rect)
            cg.draw(gridTile,in:CGRect(x:origin.x.truncatingRemainder(dividingBy:pitch)-pitch/2,
                                       y:origin.y.truncatingRemainder(dividingBy:pitch)-pitch/2,width:pitch,height:pitch),byTiling:true)
            cg.restoreGState()
        }
        if let glow, intensity > 0.01 {
            let area = rect.intersection(CGRect(origin:glow,size:.zero).insetBy(dx:-glowRadius-radius,dy:-glowRadius-radius))
            guard !area.isNull else { return }
            let startX = origin.x + floor((area.minX-origin.x)/pitch)*pitch
            let startY = origin.y + floor((area.minY-origin.y)/pitch)*pitch
            let dots = NSBezierPath()
            for y in stride(from:startY,through:area.maxY+radius,by:pitch) {
                for x in stride(from:startX,through:area.maxX+radius,by:pitch) {
                    dots.appendOval(in:CGRect(x:x-radius,y:y-radius,width:2*radius,height:2*radius))
                }
            }
            NSGraphicsContext.saveGraphicsState()
            dots.addClip()
            let highlight = theme.canvasGlow(darkInk: darkInk)
                .withAlphaComponent(0.78 * intensity)
            NSGradient(starting: highlight, ending: highlight.withAlphaComponent(0))?.draw(
                fromCenter: glow, radius: 0, toCenter: glow, radius: glowRadius, options: [])
            NSGraphicsContext.restoreGraphicsState()
        }
    }

    private static func luminance(of color: NSColor) -> CGFloat {
        let rgb = color.usingColorSpace(.sRGB) ?? .black
        func linear(_ n: CGFloat) -> CGFloat { n <= 0.04045 ? n / 12.92 : pow((n + 0.055) / 1.055, 2.4) }
        return 0.2126 * linear(rgb.redComponent) + 0.7152 * linear(rgb.greenComponent) + 0.0722 * linear(rgb.blueComponent)
    }

    static func prefersDarkInk(on color: NSColor) -> Bool {
        luminance(of: color) + 0.05 >= sqrt(0.05 * 1.05)
    }

    private static let darkTitleAccent = NSColor(hex: "41218A")
    private static let lightTitleAccent = NSColor(hex: "D8CAFF")
    private static let darkMidtoneTitle = NSColor(hex: "060409")
    private static let lightMidtoneTitle = NSColor(hex: "FCFAFF")
    private static let darkMidtoneAccent = NSColor(hex: "0C0021")
    private static let lightMidtoneAccent = NSColor(hex: "FFF9FF")

    static func titleStyle(on background: NSColor, active: Bool) -> (ink: NSColor, weight: NSFont.Weight) {
        let level = luminance(of: background) + 0.05
        let dark = level / 0.05 >= 1.05 / level
        let neutral: NSColor = dark ? .black : .white
        let weight: NSFont.Weight = max(level / 0.05, 1.05 / level) < 7 ? .semibold : .medium
        let candidates: [NSColor]
        if active {
            candidates = dark ? [darkTitleAccent, darkMidtoneAccent] : [lightTitleAccent, lightMidtoneAccent]
        } else if weight == .semibold {
            candidates = [dark ? darkMidtoneTitle : lightMidtoneTitle]
        } else {
            return (neutral, weight)
        }
        for ink in candidates {
            let other = luminance(of: ink) + 0.05
            if max(level, other) / min(level, other) >= 4.5 { return (ink, weight) }
        }
        return (neutral, weight)
    }

    /// Resolve the fill below a section child's title, including image/gradient fills
    /// and translucent overlays. Ordinary page labels need no bitmap sampling.
    private func labelBackground(_ parent: PlacedLayer?, at point: CGPoint, page: NSColor) -> NSColor {
        guard let parent, parent.visible, parent.rect.contains(point), parent.allowsHit(at: point),
              parent.layer.frameFill != false, parent.layer.hasVisibleFill else { return page }
        let layer = parent.layer
        if layer.paint == nil && layer.opacity == 1 { return NSColor(hex: layer.fill) }
        guard let cg = CGContext(data: nil, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
            space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue),
            let bytes = cg.data?.assumingMemoryBound(to: UInt8.self) else { return page }
        cg.setFillColor(page.cgColor); cg.fill(CGRect(x: 0, y: 0, width: 1, height: 1))
        cg.translateBy(x: -point.x, y: -point.y)
        cg.setAlpha(layer.opacity); layer.drawPaint(in: parent.rect, context: cg)
        return NSColor(srgbRed: CGFloat(bytes[0])/255, green: CGFloat(bytes[1])/255, blue: CGFloat(bytes[2])/255, alpha: 1)
    }

    private var surfaceRevision: UInt64 = 0
    private var pendingOverlayDisplay = true
    private var invalidatingGlow = false
    private var lastOverlayOrigin = CGPoint.zero
    private var lastOverlayScale: CGFloat = -1
    private var lastOverlayRevision: UInt64 = .max
    private var lastOverlaySize = CGSize.zero
    private(set) var gpuCanvas: CanvasGPUView?
    private var artworkOverlay: ArtworkOverlay?
    private var hoverOverlay: HoverOverlay?
    private final class ArtworkOverlay: NSView {
        weak var canvas: DrawingView?
        override var isFlipped: Bool { true }
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
        override func draw(_ dirtyRect: NSRect) { canvas?.drawCanvas(dirtyRect, overlayOnly: true) }
    }
    private final class HoverOverlay: NSView {
        private let outlineLayer = CAShapeLayer()
        override var isFlipped: Bool { true }
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
        override init(frame: NSRect) {
            super.init(frame: frame)
            wantsLayer = true
            layerContentsRedrawPolicy = .never
            outlineLayer.fillColor = nil
            outlineLayer.lineWidth = 1.5
            layer?.addSublayer(outlineLayer)
        }
        required init?(coder: NSCoder) { nil }
        func update(item: PlacedLayer?, origin: CGPoint, scale: CGFloat, accent: NSColor, appearance: NSAppearance) {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            defer { CATransaction.commit() }
            guard let item, item.visible else {
                outlineLayer.path = nil
                return
            }
            var transform = CGAffineTransform(translationX: origin.x, y: origin.y).scaledBy(x: scale, y: scale)
            let cgPath = item.pathInPage().cgPath
            outlineLayer.path = cgPath.copy(using: &transform)
            outlineLayer.lineWidth = 1.5
            appearance.performAsCurrentDrawingAppearance {
                outlineLayer.strokeColor = accent.cgColor
            }
            if !item.clip.isInfinite {
                let mask = CAShapeLayer()
                let clipRect = item.clip.applying(transform)
                mask.path = CGPath(rect: clipRect, transform: nil)
                outlineLayer.mask = mask
            } else {
                outlineLayer.mask = nil
            }
        }
    }
    override var needsDisplay: Bool {
        didSet { if needsDisplay && !invalidatingGlow { pendingOverlayDisplay = true } }
    }
    override func setNeedsDisplay(_ invalidRect: NSRect) {
        if !invalidatingGlow { pendingOverlayDisplay = true }
        super.setNeedsDisplay(invalidRect)
    }
    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        pendingOverlayDisplay = true
    }
    func enableGPUCanvas() {
        guard gpuCanvas == nil, let gpu = CanvasGPUView(canvasFrame: bounds) else { return }
        gpuCanvas = gpu; gpu.autoresizingMask = [.width, .height]; gpu.isHidden = true
        gpu.ready = { [weak self] in self?.needsDisplay = true }
        addSubview(gpu, positioned: .below, relativeTo: nil)
        let overlay = ArtworkOverlay(frame: bounds)
        overlay.canvas = self; overlay.wantsLayer = true; overlay.isHidden = true
        overlay.autoresizingMask = [.width, .height]
        artworkOverlay = overlay; addSubview(overlay, positioned: .above, relativeTo: gpu)
        let hover = HoverOverlay(frame: bounds)
        hover.autoresizingMask = [.width, .height]; hover.isHidden = true
        hoverOverlay = hover; addSubview(hover, positioned: .above, relativeTo: overlay)
    }
    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        pendingOverlayDisplay = true
        needsDisplay = true; artworkOverlay?.needsDisplay = true
    }
    private func updateHoverOverlay() {
        guard let hoverOverlay, !hoverOverlay.isHidden else { return }
        let highlighted = sidebarHover ?? canvasHover
        let candidate = (gesture == nil && highlighted.map { !selection.contains($0) } == true) ? highlighted.flatMap { liveScene.byID[$0] } : nil
        let item = candidate?.roundedClips.isEmpty == true ? candidate : nil
        let accent = theme == .optiFlowz ? theme.canvasGlow(darkInk: false) : NSColor(hex: "997BFF")
        hoverOverlay.update(item: item, origin: origin, scale: scale, accent: accent, appearance: effectiveAppearance)
    }
    override func draw(_ dirtyRect: NSRect) {
        if let gpu = gpuCanvas, window != nil, inlineText == nil, preview == nil, peerBoard == nil, animation == nil,
           crop == nil, !outlineView, !liveScene.hasPlayingVideo,
           !liveScene.hasLiveShader {
            var ready = gpu.update(board: board, graph: liveScene, revision: surfaceRevision, excluding: editingID,
                                   background: canvasBackground, origin: origin, scale: scale,
                                   backingScale: window?.backingScaleFactor ?? 2, appearance: effectiveAppearance)
            let wasHidden = gpu.isHidden
            if ready && (wasHidden || gpu.presentedRevision != surfaceRevision) {
                gpu.isHidden = false
                gpu.draw()
                ready = gpu.presentedRevision == surfaceRevision
            }
            let switched = wasHidden == ready
            gpu.isHidden = !ready; artworkOverlay?.isHidden = !ready; hoverOverlay?.isHidden = !ready
            if ready {
                bounds.clip()
                let background = NSColor(hex: canvasBackground)
                background.setFill(); dirtyRect.fill(); drawGrid(in: dirtyRect, background: background)
                let overlayChanged = switched || pendingOverlayDisplay ||
                    lastOverlayOrigin != origin || lastOverlayScale != scale ||
                    lastOverlayRevision != surfaceRevision || lastOverlaySize != bounds.size
                if overlayChanged {
                    pendingOverlayDisplay = false
                    lastOverlayOrigin = origin
                    lastOverlayScale = scale
                    lastOverlayRevision = surfaceRevision
                    lastOverlaySize = bounds.size
                    artworkOverlay?.needsDisplay = true
                    updateHoverOverlay()
                }
                return
            }
        } else {
            gpuCanvas?.suspend(); artworkOverlay?.isHidden = true; hoverOverlay?.isHidden = true
        }
        drawCanvas(dirtyRect, overlayOnly: false)
    }

    private func drawCanvas(_ dirtyRect: NSRect, overlayOnly: Bool) {
        bounds.clip()
        let dirtyRect = bounds.intersection(dirtyRect)
        let art = crop?.applying(to: board) ?? peerBoard ?? preview ?? animatedBoard ?? board
        let background = art.canvasBackground(dark: darkAppearance, theme: theme)
        let pageColor = NSColor(hex: background)
        if !overlayOnly {
            pageColor.setFill()
            dirtyRect.fill()
            drawGrid(in: dirtyRect, background: pageColor)
        }
        NSGraphicsContext.saveGraphicsState()
        let transform = NSAffineTransform()
        transform.translateX(by: origin.x, yBy: origin.y)
        transform.scale(by: scale)
        transform.concat()
        // Metal uses mipmaps. On the software path, avoid a full high-quality
        // image resample at every intermediate camera position or drag sample.
        let cg = NSGraphicsContext.current?.cgContext
        if !overlayOnly {
            if let lastSoftwareScale, lastSoftwareScale != scale { interactiveUpdate() }
            lastSoftwareScale = scale
            let moving = CACurrentMediaTime() < interactionDeadline
            if moving { refineImages = true }
            cg?.interpolationQuality = moving || preview != nil || peerBoard != nil ? .low : .high
        }
        let graph = crop == nil ? (peerScene ?? (preview == nil && animation == nil ? liveScene : art.scene)) : art.scene
        if !overlayOnly {
            movies.begin(self,on:graph)
            if outlineView {
                NSColor.labelColor.setStroke()
                for item in graph.ordered where item.visible && item.id != editingID {
                    let path = item.layer.kind == .text ? item.inPage(item.layer.textOutline()) : item.pathInPage()
                    path.lineWidth = 1/scale
                    path.stroke()
                }
            } else {
                ImageRasterCache.$interactiveRedraw.withValue({ [weak self] in
                    self?.effectsCache.rasters.removeAllObjects()
                    self?.needsDisplay = true
                }) {
                    BoardRenderer.drawLayers(art.layers, excluding: editingID, background: background, children:graph.children,effectsCache:peerBoard == nil && preview == nil && crop == nil && animation == nil && !graph.hasPlayingVideo ? effectsCache : nil, textCache: textCache, video:movies.frame)
                }
            }
            movies.end()
        }
        let accent = theme == .optiFlowz ? theme.canvasGlow(darkInk: false) : NSColor(hex: "997BFF")
        if showingMatches, gesture == nil {
            accent.withAlphaComponent(0.55).setStroke()
            for id in matching.subtracting(selection) {
                if let item = graph.byID[id], item.rect.intersects(item.clip) {
                    let outline = NSBezierPath(rect: item.rect.intersection(item.clip))
                    outline.lineWidth = 1 / scale
                    outline.stroke()
                }
            }
        }
        let highlighted = sidebarHover ?? canvasHover
        if let highlighted, gesture == nil, let item = graph.byID[highlighted], item.visible, !selection.contains(highlighted),
           hoverOverlay?.isHidden != false || !item.roundedClips.isEmpty {
            NSGraphicsContext.saveGraphicsState()
            if !item.clip.isInfinite { item.clip.clip() }
            for clip in item.roundedClips { NSBezierPath(cgPath: clip).addClip() }
            let outline = item.pathInPage()
            outline.lineWidth = 1.5 / scale
            accent.setStroke()
            outline.stroke()
            NSGraphicsContext.restoreGraphicsState()
        }
        var launcherRect: CGRect?
        var titles = graph.titledFrames
        if selection.count == 1, let id = selection.first, let item = graph.byID[id], item.visible,
           showsChatLauncher(item), !titles.contains(where: { $0.id == id }) {
            titles.append(item)
        }
        for item in titles {
            let launcher = showsChatLauncher(item)
            if nameID == item.id { continue }
            let edge = CanvasLabelEdges(item).top
            let title = item.layer.name as NSString
            var point = CGPoint(x: 0, y: -17/scale)
            let badge = item.layer.isSection == true
            let parent = item.layer.parentID.flatMap { graph.byID[$0] }
            let sample = edge.point(1/scale, -10/scale)
            let background = badge ? NSColor(hex: "4A435C") : labelBackground(parent, at: sample, page: pageColor)
            let style = Self.titleStyle(on: background, active: highlighted == item.id || selection.contains(item.id))
            let font = NSFont.systemFont(ofSize: 11 / scale, weight: style.weight)
            let padding: CGFloat = badge ? 12 / scale : 0
            let naturalWidth = title.size(withAttributes: [.font: font]).width
            let titleWidth = launcher ? min(naturalWidth, max(0, titleRoom(item) / scale - padding)) : naturalWidth
            let labelBounds = CGRect(x: 0, y: -19/scale, width: titleWidth + padding, height: 20/scale).applying(edge.transform)
            let screenBounds = CGRect(x: origin.x + labelBounds.minX*scale, y: origin.y + labelBounds.minY*scale,
                                      width: labelBounds.width*scale, height: labelBounds.height*scale)
            if !launcher && !screenBounds.intersects(dirtyRect) { continue }
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current?.cgContext.concatenate(edge.transform)
            if titleWidth > 0 {
                if badge {
                    let rect = CGRect(x: point.x, y: point.y - 1/scale, width: titleWidth + padding, height: 16/scale)
                    NSColor(hex: "4A435C").setFill()
                    NSBezierPath(roundedRect: rect, xRadius: 4/scale, yRadius: 4/scale).fill()
                    point.x += 6/scale
                }
                if titleWidth < naturalWidth {
                    title.draw(with: CGRect(origin: point, size: CGSize(width: titleWidth, height: 18/scale)),
                               options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine],
                               attributes: [.font: font, .foregroundColor: style.ink])
                } else {
                    title.draw(at: point, withAttributes: [.font: font, .foregroundColor: style.ink])
                }
            }
            NSGraphicsContext.restoreGraphicsState()
            if launcher {
                let lift: CGFloat = edge.length * scale < chatButtonWidth + 2 * chatCornerClearance ? 7 : 0
                let center = edge.point(max(0, edge.length - (chatCornerClearance + chatButtonWidth/2)/scale), -(14.5 + lift)/scale)
                launcherRect = CGRect(x: (origin.x + center.x*scale - chatButtonWidth/2).rounded(),
                                      y: (origin.y + center.y*scale - 9.5).rounded(), width: chatButtonWidth, height: 19)
            }
        }
        if let r = launcherRect {
            if chatButton.frame != r { chatButton.frame = r }
            if chatButton.isHidden { chatButton.isHidden = false }
        } else if openDesignChat != nil || subviews.contains(where: { $0 is NSButton }) {
            if !chatButton.isHidden { chatButton.isHidden = true }
        }
        for item in graph.ordered where item.visible {
            for guide in item.layer.layoutGuides ?? [] {
                NSColor(hex:guide.hex).withAlphaComponent(0.13).setFill()
                for rect in guide.rects(in:item.layer.rect) { item.inPage(CGPath(rect:rect,transform:nil)).fill() }
            }
        }
        if showRulers {
            NSColor.systemCyan.setStroke()
            for guide in art.guides ?? [] {
                let path = NSBezierPath()
                let a = world(.zero), b = world(CGPoint(x:bounds.maxX,y:bounds.maxY))
                path.move(to:guide.horizontal ? CGPoint(x:a.x,y:guide.position) : CGPoint(x:guide.position,y:a.y))
                path.line(to:guide.horizontal ? CGPoint(x:b.x,y:guide.position) : CGPoint(x:guide.position,y:b.y))
                path.lineWidth = 1/scale; path.stroke()
            }
        }
        if selection.count > 1 && vectorID == nil {
            let bounds = turnReadout == nil ? graph.bounds(of: selection) : (rotationGeometry?.box ?? graph.bounds(of: selection))
            if !bounds.isNull {
                var t = Layer.turn(turnReadout?.delta ?? 0, about: CGPoint(x:bounds.midX,y:bounds.midY))
                let outline = NSBezierPath(cgPath: CGPath(rect:bounds,transform:&t))
                accent.setStroke()
                outline.lineWidth = 1 / scale
                outline.stroke()
                if rotationGeometry != nil || tool == .scale {
                    let r = 3.4/scale
                    for p in corners(bounds).map({ $0.applying(t) }) {
                        let h = NSBezierPath(rect: CGRect(x:p.x-r,y:p.y-r,width:2*r,height:2*r))
                        NSColor.white.setFill(); h.fill(); h.lineWidth = 1/scale; h.stroke()
                    }
                }
            }
        }
        for layer in graph.ordered where selection.contains(layer.id) && layer.visible {
            if layer.id == vectorID, let vector = EditableVector(layer) {
                drawVectorGuides(vector, item: layer, accent: accent)
                continue
            }
            if vectorID != nil, let peer = EditableVector(layer) {
                peer.draw(path:layer.pathInPage(), selected:[], handles:[], scale:scale, accent:accent)
                continue
            }
            let outline = layer.inPage(CGPath(rect: layer.layer.rect, transform: nil))
            accent.setStroke()
            outline.lineWidth = 1.5 / scale
            outline.stroke()
            if !inspecting && crop == nil && (selection.count == 1 || smartMarked.contains(layer.id)) && editingID == nil && !layer.locked {
                for point in corners(layer.layer.rect).map({ $0.applying(layer.toPage) }) {
                    let r = 3.4 / scale
                    let handle = NSBezierPath(rect: CGRect(x: point.x-r, y: point.y-r, width: 2*r, height: 2*r))
                    NSColor.white.setFill()
                    handle.fill()
                    handle.lineWidth = 1 / scale
                    handle.stroke()
                }
            }
        }
        if !selection.isEmpty && vectorID == nil && editingID == nil && crop == nil && !inspecting {
            let selected = graph.ordered.filter { selection.contains($0.id) && $0.visible }
            if selected.count == 1, let item = selected.first {
                drawSizeBadge(width: item.layer.width, height: item.layer.height, edge: CanvasLabelEdges(item).bottom)
            } else if selected.count > 1 {
                let box = rotationGeometry?.box ?? graph.bounds(of: selection)
                if !box.isNull {
                    let t = Layer.turn(turnReadout?.delta ?? 0, about: CGPoint(x: box.midX, y: box.midY))
                    drawSizeBadge(width: box.width, height: box.height, edge: CanvasLabelEdges(rect: box, transform: t).bottom)
                }
            }
        }
        if !penNodes.isEmpty {
            if let pen = pendingPen(closed:false) {
                accent.setStroke()
                let path = pen.path()
                path.lineWidth = 1.5 / scale
                path.stroke()
            }
            for node in penNodes {
                let r = 3.5/scale
                accent.setFill()
                CGRect(x:node.point.x-r,y:node.point.y-r,width:2*r,height:2*r).fill()
                if node.handle != .zero {
                    let line = NSBezierPath()
                    line.move(to:CGPoint(x:node.point.x-node.handle.width,y:node.point.y-node.handle.height))
                    line.line(to:CGPoint(x:node.point.x+node.handle.width,y:node.point.y+node.handle.height))
                    line.lineWidth = 1/scale
                    accent.setStroke()
                    line.stroke()
                }
            }
        }
        NSColor.systemPink.setFill()
        for guide in guides { guide.fill() }
        for guide in gapGuides { guide.draw(scale: scale) }
        if inspecting {
            for id in selection {
                guard let source = graph.byID[id] else { continue }
                for other in source.layer.handoff?.measurements ?? [] {
                    if let target = graph.byID[other] { for guide in SelectionMeasurement.guides(from:source.visualRect,to:target.visualRect) { guide.draw(scale:scale) } }
                }
            }
        }
        if let id = measurementTarget, !selection.contains(id), let target = graph.byID[id] {
            for guide in SelectionMeasurement.guides(from: graph.bounds(of: selection), to: target.visualRect) { guide.draw(scale:scale) }
        }
        if let marquee {
            let radius = min(4 / scale, min(marquee.width, marquee.height) / 2)
            let path = NSBezierPath(roundedRect: marquee, xRadius: radius, yRadius: radius)
            accent.withAlphaComponent(0.10).setFill()
            path.fill()
            accent.setStroke()
            path.lineWidth = 1 / scale
            path.stroke()
        }
        if tool == .select, vectorID == nil, !inspecting, liveRoom?.commentOnly != true {
            let handles = CanvasStackSpacing.handles(selection, scene: graph, scale: scale)
            for h in handles {
                let w = (h.horizontal ? 4.0 : 12.0) / scale, height = (h.horizontal ? 12.0 : 4.0) / scale
                let rect = CGRect(x: h.point.x - w / 2, y: h.point.y - height / 2, width: w, height: height)
                NSColor.systemPink.setFill()
                NSBezierPath(roundedRect: rect, xRadius: 2 / scale, yRadius: 2 / scale).fill()
            }
            if case let .stackSpacing(active) = gesture, let layer = graph.byID[active.frame]?.layer,
               let value = active.property.read(layer) {
                let label = "\(active.property.rawValue.capitalized)  \(Int(value.rounded()))" as NSString
                label.draw(at: CGPoint(x: active.point.x + 9 / scale, y: active.point.y + 6 / scale),
                           withAttributes: [.font: NSFont.boldSystemFont(ofSize: 12 / scale),
                                            .foregroundColor: NSColor.white, .backgroundColor: NSColor.systemPink])
            }
        }
        if tool == .select, vectorID == nil, !inspecting, let smart = SmartSelection(selection, scene:graph) {
            NSColor.systemPink.setFill()
            for (_, p) in smart.gapHandles { NSBezierPath(roundedRect:CGRect(x:p.x-3/scale,y:p.y-7/scale,width:6/scale,height:14/scale),xRadius:2/scale,yRadius:2/scale).fill() }
            for layer in smart.layers {
                let p = CGPoint(x:layer.rect.midX,y:layer.rect.midY).applying(smart.transform)
                let ring = NSBezierPath(ovalIn:CGRect(x:p.x-4/scale,y:p.y-4/scale,width:8/scale,height:8/scale))
                NSColor.systemPink.setStroke(); ring.lineWidth = 1.5/scale; ring.stroke()
                if smartMarked.contains(layer.id) { ring.fill() }
            }
        }
        gradient(in: graph)?.draw(scale: scale)
        if tool == .select { CanvasShader(shaderSelection,selection:selection,scene:graph)?.draw(scale:scale) }
        crop?.draw(scale: scale)
        drawPrototypeWires(graph)
        NSGraphicsContext.restoreGraphicsState()
        if let reading = turnReadout {
            let label = (reading.angle.formatted(.number.precision(.fractionLength(0...1))) + "°") as NSString
            let attributes: [NSAttributedString.Key:Any] = [.font:NSFont.monospacedDigitSystemFont(ofSize:11,weight:.semibold), .foregroundColor:NSColor.white]
            let size = label.size(withAttributes: attributes)
            let p = CGPoint(x:origin.x+reading.point.x*scale+14, y:origin.y+reading.point.y*scale+12)
            NSColor(hex:"6342C8").setFill()
            NSBezierPath(roundedRect:CGRect(origin:p,size:CGSize(width:size.width+12,height:size.height+6)),xRadius:5,yRadius:5).fill()
            label.draw(at:CGPoint(x:p.x+6,y:p.y+3),withAttributes:attributes)
        }
        if showRulers { drawRulers() }
        drawComments(art,graph)
        if liveRoom?.connected == true { pointerOverlay.needsDisplay = true }
    }

    private func drawRulers() {
        let left = canvasInsets.left
        let right = max(left, bounds.width - canvasInsets.right)
        NSColor.windowBackgroundColor.setFill()
        CGRect(x: left, y: 0, width: right - left, height: 20).fill()
        CGRect(x: left, y: 0, width: 20, height: bounds.height).fill()
        let step = pow(10,ceil(log10(70/scale)))
        let attrs: [NSAttributedString.Key:Any] = [.font:NSFont.monospacedDigitSystemFont(ofSize:9,weight:.regular),.foregroundColor:NSColor.secondaryLabelColor]
        for horizontal in [true,false] {
            let min = horizontal ? world(CGPoint(x: left, y: 0)).x : world(.zero).y
            let max = horizontal ? world(CGPoint(x: right, y: 0)).x : world(CGPoint(x: 0, y: bounds.maxY)).y
            for n in stride(from:floor(min/step)*step,through:max,by:step) {
                let position = (horizontal ? origin.x : origin.y)+n*scale
                guard position >= (horizontal ? left + 20 : 20) else { continue }
                let label = n.formatted(.number.grouping(.never).precision(.fractionLength(0...1))) as NSString
                NSGraphicsContext.saveGraphicsState()
                if horizontal { label.draw(at:CGPoint(x:position+3,y:2),withAttributes:attrs) }
                else {
                    let transform = NSAffineTransform(); transform.translateX(by:left + 3,yBy:position+3); transform.rotate(byDegrees:90); transform.concat()
                    label.draw(at:.zero,withAttributes:attrs)
                }
                NSGraphicsContext.restoreGraphicsState()
            }
        }
    }

    private var commentStart: CGPoint?
    private var commentRegion: CGRect?
    private var popover: NSPopover?
    private(set) weak var openComment: OpenComment?
    var commentPage: UUID?
    var lastCommentRequest: CommentRequest?
    func closeThread() {
        popover?.close(); popover = nil; openComment = nil; commentStart = nil; commentRegion = nil
    }
    private func pinRect(_ p: CGPoint) -> CGRect {
        CGRect(x:origin.x+p.x*scale-3,y:origin.y+p.y*scale-23,width:24,height:24)
    }
    func revealThread(_ id: UUID) {
        guard let thread = board.comments?.first(where:{ $0.id == id }) else { return }
        let p = thread.location(in:liveScene), pin = pinRect(p)
        if !bounds.insetBy(dx:40,dy:40).contains(pin) {
            liveRoom?.follow(nil)
            offset.x += bounds.midX-pin.midX; offset.y += bounds.midY-pin.midY
            rememberViewport(); needsDisplay = true; positionEditors()
        }
        presentThread(thread)
    }
    private func presentThread(_ thread:CanvasThread) {
        closeThread()
        let page = board.id, pop = NSPopover()
        pop.behavior = .transient
        let comment = OpenComment(thread)
        openComment = comment
        let panel = ThreadPanel(comment: comment, reply: { [weak self] text, note in
            self?.editComment(comment, on: page) { $0.post(text, voiceNote: note) } ?? false
        }, setResolved: { [weak self] resolved in
            _ = self?.editComment(comment, on: page) { $0.resolved = resolved; return true }
        }, close: { [weak pop] in pop?.close() })
        pop.contentViewController = NSHostingController(rootView:panel)
        popover = pop
        pop.show(relativeTo:pinRect(thread.location(in:liveScene)),of:self,preferredEdge:.maxX)
    }
    private func editComment(_ comment: OpenComment, on page: UUID, edit: (inout CanvasThread) -> Bool) -> Bool {
        guard board.id == page, openComment === comment else { return false }
        var art = board
        let stored = art.comments?.first { $0.id == comment.thread.id }
        guard stored != nil || comment.thread.messages.isEmpty else { return false }
        var current = stored ?? comment.thread
        guard edit(&current) else { return false }
        let isNew = art.saveComment(current)
        board = art
        comment.refresh(current)
        commit(art)
        needsDisplay = true
        if isNew { didPlaceComment() }
        return true
    }

    private func drawComments(_ art: Artboard,_ scene: PageScene) {
        func region(_ r: CGRect, accent: NSColor) {
            let s = CGRect(x:origin.x+r.minX*scale,y:origin.y+r.minY*scale,width:r.width*scale,height:r.height*scale)
            accent.withAlphaComponent(0.09).setFill(); s.fill()
            accent.withAlphaComponent(0.65).setStroke(); NSBezierPath(rect:s).stroke()
        }
        if let commentRegion { region(commentRegion, accent: CommentColor.violet.ink) }
        for marker in CommentMarker.list(art.comments ?? []) {
            guard let number = marker.number else { continue }
            let t = marker.thread, accent = marker.color.ink
            let p = t.location(in:scene), r = pinRect(p)
            if tool == .comment, let size = t.size { region(CGRect(origin:p,size:size), accent: accent) }
            let badge = NSBezierPath(roundedRect:r.insetBy(dx:1,dy:1),xRadius:10,yRadius:10)
            accent.setFill(); badge.fill(); NSColor.white.setStroke(); badge.lineWidth = 1.5; badge.stroke()
            let label = String(number) as NSString
            let attrs: [NSAttributedString.Key:Any] = [.font:NSFont.systemFont(ofSize:11,weight:.bold),.foregroundColor:Self.prefersDarkInk(on: accent) ? NSColor.black : NSColor.white]
            let size = label.size(withAttributes:attrs)
            label.draw(at:CGPoint(x:r.midX-size.width/2,y:r.midY-size.height/2),withAttributes:attrs)
        }
    }
    private func choose(_ ids: Set<UUID>) {
        if ids.count == 1, let id = ids.first { revealLayer(id) }
        guard ids != selection else { return }
        selection = ids
        rememberViewport()
        select(ids)
        needsDisplay = true
    }

    private func resizeHandle(at point: CGPoint) -> ResizeHandle? {
        guard !inspecting, !spacePan, vectorID == nil, editingID == nil, crop == nil, [.select,.scale].contains(tool) else { return nil }
        if let item = resizeTarget {
            let p = point.applying(item.toPage.inverted())
            return ResizeHandle.allCases.first { $0.hitArea(in: item.layer.rect, tolerance: 6 / scale).contains(p) }
        }
        guard selection.count > 1, selection.allSatisfy({ liveScene.byID[$0]?.locked == false }) else { return nil }
        return ResizeHandle.allCases.first { $0.hitArea(in: liveScene.bounds(of: smartMarked.isEmpty ? selection : smartMarked), tolerance: 6 / scale).contains(point) }
    }

    // Camera motion changes hit tolerance, not document-space geometry. Keep a
    // compact reverse paint-order list instead of walking every full Layer for
    // each pointer event. The exact test still checks masks, paths and strokes.
    private var hitRegions: [(index: Int, bounds: CGRect)]?
    private func hitLayer(at point: CGPoint, in scene: PageScene) -> PlacedLayer? {
        let tolerance = 8 / scale
        guard scene.ordered.count >= 128 else { return scene.hit(at: point, tolerance: tolerance) }
        if hitRegions == nil {
            hitRegions = scene.ordered.indices.reversed().compactMap { i in
                let item = scene.ordered[i]
                guard item.visible, !item.locked else { return nil }
                switch item.layer.kind {
                case .pen, .pencil, .arrow: return (i, item.clip)
                default:
                    let pad = max(1, item.layer.strokeOutset)
                    return (i, item.visualRect.insetBy(dx: -pad, dy: -pad))
                }
            }
        }
        for region in hitRegions ?? [] where region.bounds.insetBy(dx: -tolerance, dy: -tolerance).contains(point) {
            let item = scene.ordered[region.index]
            if item.hits(point, tolerance: tolerance) { return item }
        }
        return nil
    }

    private func pick(at point: CGPoint, flags: NSEvent.ModifierFlags, descend: Bool = false) -> PlacedLayer? {
        let scene = liveScene
        guard let leaf = hitLayer(at: point, in: scene) else { return nil }
        if flags.contains(.shift), !flags.contains(.command), !selection.isEmpty {
            if selection.contains(where: { scene.byID[$0].map(scene.isCanvasContainer) == true }),
               let peer = ([leaf.id] + scene.ancestors(of: leaf.id)).compactMap({ scene.byID[$0] }).first(where: scene.isCanvasContainer) {
                return peer
            }
            let targets = matching.union(selection)
            if let id = ([leaf.id] + scene.ancestors(of: leaf.id)).first(where: targets.contains) {
                return scene.byID[id]
            }
        }
        let item = scene.pick(leaf, selection: selection, open: scene.openContainers(for: selection),
                              deep: flags.contains(.command), descend: descend)
        // Inside a page frame the empty background is a place to begin a marquee.
        if item.id == leaf.id, scene.isCanvasContainer(item), scene.children[item.id] != nil,
           !selection.contains(item.id), !flags.contains(.command),
           item.rect.insetBy(dx: 3 / scale, dy: 3 / scale).contains(point) { return nil }
        return item
    }

    private func press(_ id: UUID, event: NSEvent) {
        if event.modifierFlags.contains(.shift) {
            if selection.contains(id) { clickSelection = selection.subtracting([id]) }
            else {
                let graph = liveScene
                // Replace any selected ancestor or descendants with the explicit pick.
                let ancestors = Set(graph.ancestors(of: id))
                choose(selection.filter { !ancestors.contains($0) && !graph.ancestors(of: $0).contains(id) }.union([id]))
            }
        } else if !selection.contains(id) { choose([id]) }
        else if selection.count > 1 { clickSelection = [id] }
        if selection.contains(id) {
            if initialSelection.contains(id) || selection.count > 1 { revealLayer(id) }
            prepareMove(event)
        }
    }

    override func mouseDown(with event: NSEvent) {
        textSelectionChanged(nil)
        let screen = convert(event.locationInWindow,from:nil)
        if showRulers, !inspecting, liveRoom?.commentOnly != true, !spacePan {
            let p = world(screen)
            let existing = board.guides?.first { abs(($0.horizontal ? p.y : p.x)-$0.position)*scale < 4 }
            if screen.y < 20 || (screen.x >= canvasInsets.left && screen.x < canvasInsets.left + 20) || (existing != nil && event.modifierFlags.contains(.command)) {
                window?.makeFirstResponder(self)
                start = p; screenStart = screen; initialSelection = selection
                gesture = .guide(existing ?? CanvasGuide(horizontal:screen.y < 20,position:screen.y < 20 ? p.y : p.x))
                return
            }
        }
        if !spacePan, let item = wireSource {
            let p = world(convert(event.locationInWindow, from: nil)), start = wireOrigin(item)
            if hypot(p.x-start.x, p.y-start.y) <= 8/scale {
                window?.makeFirstResponder(self)
                wireEnd = p; needsDisplay = true; return
            }
        }
        if inspecting && !spacePan {
            window?.makeFirstResponder(self)
            let point = world(convert(event.locationInWindow, from: nil))
            let hit = frameTitle(at: point, in: liveScene) ?? liveScene.ordered.last { $0.visible && $0.hits(point, tolerance: 4 / scale) }
            choose(hit.map { [$0.id] } ?? [])
            return
        }
        let wasEditingText = inlineText != nil
        window?.makeFirstResponder(self)
        let p = convert(event.locationInWindow, from: nil)
        screenStart = p
        start = world(p)
        initialSelection = selection
        dragSource = liveRoom?.connected == true ? board : nil
        let graph = liveScene
        if let vectorID, !spacePan, let item = graph.byID[vectorID], let vector = EditableVector(item) {
            if event.modifierFlags.contains(.shift), let peer = graph.hit(at: start, tolerance: 5/scale),
               peer.id != vectorID, peer.layer.kind.supportsPointEditing,
               vector.nearestSegment(to:start, within:8/scale) == nil {
                choose(selection.symmetricDifference([peer.id]))
                return
            }
            if selection.count > 1, vectorTools.tool != .builder, let peer = graph.hit(at:start,tolerance:5/scale),
               selection.contains(peer.id), peer.id != vectorID, let next = EditableVector(peer) {
                self.vectorID = peer.id; selectedVertices = []; selectedEdge = nil; refreshVectorInspector()
                _ = startVectorGesture(next, item: peer, event: event)
                return
            }
            if event.modifierFlags.contains(.command), let other = graph.hit(at: start, tolerance: 5/scale),
               other.id != vectorID, other.layer.kind.supportsPointEditing {
                editSelectedLayer(other.id)
                return
            }
            if startVectorGesture(vector, item: item, event: event) { return }
            endVectorEditing()
        }
        if tool == .direct, !spacePan {
            if let hit = graph.hit(at:start,tolerance:5/scale), let vector = EditableVector(hit) {
                editSelectedLayer(hit.id)
                _ = startVectorGesture(vector,item:hit,event:event)
            } else { choose([]) }
            return
        }
        if let crop, !spacePan {
            if let target = crop.hit(start, scale: scale) {
                gesture = .crop(crop, target)
            }
            return
        }
        if tool == .select, !spacePan, let shader = CanvasShader(shaderSelection,selection:selection,scene:graph),
           shader.hit(start,scale:scale) {
            gesture = .shader(shader); NSCursor.closedHand.set(); return
        }
        if shaderSelection != nil && !spacePan { shaderSelection = nil; clearShader() }
        if let gradient = gradient(in: graph), let handle = gradient.hit(start, scale: scale) {
            gesture = .gradient(gradient, handle)
            NSCursor.closedHand.set()
            return
        }
        if paintRows != nil && !spacePan { paintRows = nil; clearPaintRows() }
        if tool == .hand || spacePan {
            gesture = .pan
            originalOffset = offset
            NSCursor.closedHand.set()
        } else if [.comment,.select].contains(tool), let pin = board.comments?.last(where:{ !$0.resolved && pinRect($0.location(in:graph)).contains(p) }) {
            presentThread(pin); return
        } else if tool == .comment {
            commentStart = start; commentRegion = nil; return
        } else if tool == .pen {
            if let first = penNodes.first, penNodes.count >= 3, hypot(first.point.x-start.x,first.point.y-start.y) <= 7/scale {
                finishPen(closed:true)
            } else if event.clickCount == 2 && penNodes.count >= 2 {
                finishPen(closed:false)
            } else {
                if penNodes.isEmpty { penID = UUID(); penParent = graph.frame(at:start) }
                penNodes.append(PenNode(point:start))
                needsDisplay = true
            }
        } else if (tool == .text || (wasEditingText && tool == .select)),
                  let hit = graph.hit(at: start, tolerance: 0), hit.layer.kind == .text, !hit.locked {
            choose([hit.id])
            finishTool()
            startEditing(hit.id, click: event)
        } else if let kind = tool == .section ? ShapeKind.frame : ShapeKind(rawValue: tool.rawValue) {
            drawParent = graph.frame(at: start)
            if tool == .section, let parent = drawParent {
                drawParent = ([parent] + graph.ancestors(of: parent)).first { graph.byID[$0]?.layer.isSection == true }
            }
            gesture = .draw(kind)
            draftID = UUID()
            ink = [start]
        } else if tool == .select, liveRoom?.commentOnly != true,
                  let handle = CanvasStackSpacing.handles(selection, scene: graph, scale: scale).first(where: {
                      hypot($0.point.x - start.x, $0.point.y - start.y) * scale <= 7
                  }) {
            gesture = .stackSpacing(handle)
            (handle.horizontal ? NSCursor.resizeLeftRight : NSCursor.resizeUpDown).set()
        } else if let smart = SmartSelection(selection, scene: graph),
                  let gap = smart.gapHandles.first(where: { hypot($0.1.x-start.x,$0.1.y-start.y)*scale < 7 }) {
            gesture = .smartGap(gap.0, smart.transform)
        } else if let smart = SmartSelection(selection, scene: graph),
                  let item = smart.layers.first(where: { layer in
                      let p = CGPoint(x:layer.rect.midX,y:layer.rect.midY).applying(smart.transform)
                      return hypot(p.x-start.x,p.y-start.y)*scale < 7
                  }) {
            if event.clickCount == 2 {
                if event.modifierFlags.contains(.shift), smart.controls.count > 1,
                   let lane = smart.controls.first(where:{ $0.axis == .horizontal })?.lanes.first(where:{ $0.contains { $0.id == item.id } }) {
                    let row = Set(lane.map(\.id))
                    smartMarked = row.isSubset(of:smartMarked) ? Set(smart.layers.map(\.id)) : row
                } else { smartMarked = Set(smart.layers.map(\.id)) }
            }
            else if event.modifierFlags.contains(.shift) { smartMarked.formSymmetricDifference([item.id]) }
            else if !smartMarked.contains(item.id) { smartMarked = [item.id] }
            mark(smartMarked); needsDisplay = true
            gesture = .smartMove(item.id,smart)
        } else if let geometry = rotationGeometry, geometry.hits(start, scale: scale) {
            gesture = .rotate(pivot: geometry.pivot, base: geometry.base)
            Self.turnCursor(at:start, around:geometry.pivot).set()
        } else if let label = frameTitle(at: start, in: graph), !label.locked {
            if event.clickCount == 2 { startRename(label); return }
            press(label.id, event: event)
        } else if let handle = resizeHandle(at: start) {
            gesture = .resize(handle)
            handle.cursor.set()
        } else if let hit = pick(at: start, flags: event.modifierFlags, descend: event.clickCount.isMultiple(of: 2)) {
            if event.clickCount >= 2, hit.layer.kind.supportsPointEditing, selection.contains(hit.id) || event.modifierFlags.contains(.command) {
                editSelectedLayer(hit.id)
                return
            }
            if event.clickCount >= 2, hit.layer.kind == .text, selection.contains(hit.id) || event.modifierFlags.contains(.command) {
                choose([hit.id])
                startEditing(hit.id, click: event)
                return
            }
            deepMarqueeFromFrame = event.modifierFlags.contains(.command) && graph.isCanvasContainer(hit) && !selection.contains(hit.id)
            press(hit.id, event: event)
        } else {
            gesture = .marquee
            marqueeMatches = initialSelection.isEmpty ? [] : matching
            if !event.modifierFlags.contains(.shift) { choose([]) }
        }
    }

    override func mouseDragged(with event: NSEvent) {
        if wireEnd != nil { wireEnd = world(convert(event.locationInWindow, from: nil)); needsDisplay = true; return }
        if let s = commentStart {
            commentRegion = box(s,world(convert(event.locationInWindow,from:nil))); needsDisplay = true; return
        }
        interactiveUpdate()
        track(convert(event.locationInWindow, from: nil))
        if tool == .pen, !penNodes.isEmpty, gesture == nil {
            let end = world(convert(event.locationInWindow,from:nil))
            penNodes[penNodes.count-1].handle = CGSize(width:end.x-start.x,height:end.y-start.y)
            needsDisplay = true
            return
        }
        guard gesture != nil else { return }
        let screen = convert(event.locationInWindow, from: nil)
        let p = world(screen)
        let dx = p.x - start.x, dy = p.y - start.y
        previewSource = moveBase == nil ? board : dragSource
        var art = moveBase ?? board
        if case .move = gesture, deepMarqueeFromFrame, hypot(screen.x - screenStart.x, screen.y - screenStart.y) >= 3 {
            self.gesture = .marquee
            deepMarqueeFromFrame = false
            clickSelection = nil
        }
        guard let gesture else { return }
        switch gesture {
        case .guide(var guide):
            guide.position = guide.horizontal ? p.y : p.x
            var guides = art.guides ?? []
            guides.removeAll { $0.id == guide.id }
            if bounds.insetBy(dx:20,dy:20).contains(screen) { guides.append(guide) }
            art.guides = guides.isEmpty ? nil : guides
            preview = art
        case let .stackSpacing(handle):
            handle.apply(dx: dx, dy: dy, to: &art)
            preview = art
        case let .smartGap(control, transform):
            let t = transform.inverted()
            let delta = control.axis == .horizontal ? t.a*dx+t.c*dy : t.b*dx+t.d*dy
            control.apply((control.gaps.first ?? 0)+delta, to:&art)
            preview = art
        case let .smartMove(id, smart):
            guard hypot(dx,dy)*scale >= 3 else { return }
            preview = smart.reordered(id, toward:p, in:art, marked:smartMarked, swap:event.modifierFlags.contains(.command))
        case let .vector(original, target):
            guard dx != 0 || dy != 0 else { return }
            var vector = original
            if target.part == .anchor && vectorTools.tool == .move && !event.modifierFlags.contains(.option) {
                vector.translate(selectedVertices, dx: dx, dy: dy)
            } else {
                vector.drag(target, dx: dx, dy: dy, option: event.modifierFlags.contains(.option) || (target.part == .anchor && vectorTools.tool == .bend))
            }
            previewVector(vector)
            NSCursor.closedHand.set()
        case let .vectorSegment(original, hit):
            guard dx != 0 || dy != 0 else { return }
            var vector = original
            if vectorTools.tool == .bend { selectedVertices = []; vector.bend(hit, dx: dx, dy: dy) }
            else { vector.translate(selectedVertices, dx: dx, dy: dy) }
            previewVector(vector)
        case let .vectorWidth(axis, stop, reposition):
            var draft = stop
            if reposition { draft.position = axis.closest(to: p).t }
            else {
                let (center, normal) = axis.frame(at: stop.position)
                draft.width = min(1024,2*abs((p.x-center.x)*normal.x+(p.y-center.y)*normal.y))
            }
            previewWidth(draft)
        case .vectorBuild: collectRegion(at: p)
        case let .vectorLasso(base):
            ink.append(p)
            if let vector = currentVector {
                let polygon = gesturePath(close: true)
                selectedVertices = base.union(vector.markers.filter { $0.part == .anchor && polygon.contains($0.point) }.map(\.index))
            }
        case .vectorCut: ink = [start, p]
        case .vectorErase: brushVector(to: p)
        case .vectorPaint: paintRegion(at: p)
        case let .crop(initial, target):
            guard crop?.rows == initial.rows else { cancelGesture(); return }
            var draft = initial
            let t = initial.transform.inverted()
            let localDelta = CGPoint(x:t.a*dx+t.c*dy,y:t.b*dx+t.d*dy)
            switch target {
            case .move:
                draft.imageBox = initial.imageBox.offsetBy(dx: localDelta.x, dy: localDelta.y)
                NSCursor.closedHand.set()
            case .resize(let handle):
                let corner = handle.xDirection != 0 && handle.yDirection != 0
                draft.imageBox = handle.resolve(initial.imageBox, delta: localDelta, targets: [], scale: scale,
                    proportional: corner != event.modifierFlags.contains(.shift), fromCenter: event.modifierFlags.contains(.option)).rect
                handle.cursor.set()
            }
            crop = draft
            editCrop(draft)
        case let .shader(shader):
            guard selection == [shader.layerID], shaderSelection == shader.effectID else { cancelGesture(); return }
            shader.applying(dx:dx,dy:dy,to:&art)
            preview = art
            NSCursor.closedHand.set()
        case let .gradient(gradient, handle):
            guard paintRows == gradient.rows, selection == [gradient.rows.layerID] else { cancelGesture(); return }
            gradient.applying(handle, delta: CGPoint(x: dx, y: dy), to: &art)
            preview = art
            NSCursor.closedHand.set()
        case .pan:
            liveRoom?.follow(nil)
            offset = CGPoint(x: originalOffset.x + screen.x - screenStart.x, y: originalOffset.y + screen.y - screenStart.y)
            publishCamera()
        case .marquee:
            let r = box(start, p)
            marquee = r
            let graph = liveScene
            let hits = graph.marquee(in: r, selection: initialSelection, deep: event.modifierFlags.contains(.command))
            if event.modifierFlags.contains(.shift), !event.modifierFlags.contains(.command), !marqueeMatches.isEmpty {
                let crossed = marqueeMatches.union(initialSelection).filter { graph.byID[$0]?.intersectsSelection(r) == true }
                if !crossed.isEmpty {
                    choose(initialSelection.symmetricDifference(crossed))
                    return
                }
            }
            choose(event.modifierFlags.contains(.shift) ? liveScene.roots(of: initialSelection.union(hits)) : hits)
        case let .rotate(pivot, base):
            let a = atan2(start.y-pivot.y, start.x-pivot.x), b = atan2(p.y-pivot.y, p.x-pivot.x)
            let raw = (a-b)*180 / .pi
            let delta = event.modifierFlags.contains(.shift) ? ((base+raw)/15).rounded()*15-base : raw
            turnReadout = (p, Layer.normalizedAngle(base+delta), delta)
            art.rotate(selection, by: delta, around: pivot, scene: liveScene)
            preview = art
            Self.turnCursor(at:p, around:pivot).set()
        case .move:
            if !moveStarted {
                guard hypot(screen.x - screenStart.x, screen.y - screenStart.y) >= 3 else { return }
                moveStarted = true
            }
            if let moveBase, moveBase != board { choose(moving) }
            let horizontal = abs(dx) >= abs(dy)
            let constrain = event.modifierFlags.contains(.shift)
            var delta = CGPoint(x:constrain && !horizontal ? 0 : dx,y:constrain && horizontal ? 0 : dy)
            guides = []
            gapGuides = []
            if !event.modifierFlags.contains(.control) {
                let source = moveSnapBounds.offsetBy(dx: delta.x, dy: delta.y)
                if !source.isNull {
                    func snap(_ horizontalAxis: Bool) -> CGFloat {
                        func marks(_ r: CGRect) -> [CGFloat] {
                            horizontalAxis ? [r.minX,r.midX,r.maxX] : [r.minY,r.midY,r.maxY]
                        }
                        var best: CGFloat?
                        for target in moveAlignmentTargets {
                            for a in marks(source) {
                                for b in marks(target) where abs(b-a) < min(5/scale,abs(best ?? .infinity)) {
                                    best = b-a
                                }
                            }
                        }
                        for guide in art.guides ?? [] where guide.horizontal != horizontalAxis {
                            for mark in marks(source) where abs(guide.position-mark) < min(5/scale,abs(best ?? .infinity)) { best = guide.position-mark }
                        }
                        let axis: SpacingAxis = horizontalAxis ? .horizontal : .vertical
                        if let match = axis.snap(moving: source, siblings: moveGapTargets, tolerance: 5 / scale),
                           abs(match.delta) <= abs(best ?? .infinity) {
                            gapGuides += match.guides
                            return match.delta
                        }
                        return best ?? 0
                    }
                    if !constrain || horizontal { delta.x += snap(true) }
                    if !constrain || !horizontal { delta.y += snap(false) }
                    let final = moveSnapBounds.offsetBy(dx: delta.x, dy: delta.y)
                    for axis in SpacingAxis.allCases where !constrain || (axis == .horizontal) == horizontal {
                        guides += axis.alignmentGuides(for: final, targets: moveAlignmentTargets, scale: scale)
                    }
                }
            }
            for i in art.layers.indices where moving.contains(art.layers[i].id) {
                let t = liveScene.byID[art.layers[i].id]?.parentToPage.inverted() ?? .identity
                let localX = t.a*delta.x + t.c*delta.y
                let localY = t.b*delta.x + t.d*delta.y
                if abs(localX) > 1e-8 { art.layers[i].x = (art.layers[i].x + localX).rounded() }
                if abs(localY) > 1e-8 { art.layers[i].y = (art.layers[i].y + localY).rounded() }
            }
            preview = art
        case .resize(let handle):
            let graph = liveScene
            if selection.count > 1 || tool == .scale {
                let targets = tool == .scale || smartMarked.isEmpty ? selection : smartMarked
                let box = graph.bounds(of: targets)
                let result = handle.resolve(box, delta: CGPoint(x:dx,y:dy), targets: [], scale: scale, proportional: tool == .scale || event.modifierFlags.contains(.shift), fromCenter: event.modifierFlags.contains(.option), wholePixels: true, canvasGuides: event.modifierFlags.contains(.control) ? [] : (art.guides ?? []))
                art.resizeSelection(targets, from: box, to: result.rect, scaleContents: tool == .scale, wholePixels: true)
                if targets != selection, let smart = SmartSelection(selection,scene:graph) { smart.reflow(&art) }
                preview = art
                break
            }
            guard let id = selection.first, let item = graph.byID[id],
                  let i = art.layers.firstIndex(where: { $0.id == id }) else { return }
            let parent = item.layer.parentID
            let t = item.toPage.inverted()
            let targets = event.modifierFlags.contains(.control) || abs(item.pageAngle) > 1e-6 ? [] : graph.snapTargets(for: [id], parent: parent)
            let result = handle.resolve(item.rect, delta: CGPoint(x: t.a*dx+t.c*dy, y: t.b*dx+t.d*dy), targets: targets, scale: scale,
                                        proportional: event.modifierFlags.contains(.shift),
                                        fromCenter: event.modifierFlags.contains(.option), wholePixels: true, canvasGuides: event.modifierFlags.contains(.control) || abs(item.pageAngle) > 1e-6 ? [] : (art.guides ?? []).map { guide in
                                            var local = guide
                                            let point = CGPoint(x:guide.horizontal ? 0 : guide.position,y:guide.horizontal ? guide.position : 0).applying(t)
                                            local.position = guide.horizontal ? point.y : point.x
                                            return local
                                        })
            guides = result.guides
            let rect = result.rect
            let cx = rect.midX-item.rect.midX, cy = rect.midY-item.rect.midY, turn = item.layer.turn
            art.layers[i].x += turn.a*cx + turn.c*cy + (item.rect.width-rect.width)/2
            art.layers[i].y += turn.b*cx + turn.d*cy + (item.rect.height-rect.height)/2
            if art.layers[i].x != item.layer.x { art.layers[i].x.round() }
            if art.layers[i].y != item.layer.y { art.layers[i].y.round() }
            if rect.width != item.rect.width {
                art.layers[i].width = rect.width
                art.layers[i].widthMode = .fixed
            }
            if rect.height != item.rect.height {
                art.layers[i].height = rect.height
                art.layers[i].heightMode = .fixed
            }
            art.layers[i].resizeTextBox(widthChanged: rect.width != item.rect.width, heightChanged: rect.height != item.rect.height)
            if item.layer.isGroup == true {
                let descendants = Set(graph.subtree([id]).dropFirst().map(\.id))
                let sx = rect.width / item.rect.width
                let sy = rect.height / item.rect.height
                for child in art.layers.indices where descendants.contains(art.layers[child].id) {
                    if sx != 1 {
                        art.layers[child].x = (art.layers[child].x * sx).rounded()
                        art.layers[child].width = max(1, (art.layers[child].width * sx).rounded())
                    }
                    if sy != 1 {
                        art.layers[child].y = (art.layers[child].y * sy).rounded()
                        art.layers[child].height = max(1, (art.layers[child].height * sy).rounded())
                    }
                }
            }
            art.applyConstraints(from: board)
            if item.layer.stack != nil || item.layer.isGroup == true { art.reflow() }
            preview = art
        case .draw(let kind):
            // A click on a trackpad often includes a tiny dragged event.
            if preview == nil {
                let travel = screen.x - screenStart.x
                if kind == .text && abs(travel) < 5 { return }
                if kind == .frame && hypot(travel, screen.y - screenStart.y) < 5 { return }
            }
            var end = p
            if event.modifierFlags.contains(.shift), [.line, .arrow].contains(kind) {
                let angle = (atan2(dy, dx) / (.pi/4)).rounded() * .pi/4
                let length = hypot(dx, dy)
                end = CGPoint(x: start.x + cos(angle)*length, y: start.y + sin(angle)*length)
            }
            if event.modifierFlags.contains(.shift), [.rectangle, .ellipse, .star, .polygon].contains(kind) {
                let side = max(abs(dx),abs(dy))
                end = CGPoint(x: start.x + (dx < 0 ? -side : side), y: start.y + (dy < 0 ? -side : side))
            }
            var r = box(start, end)
            if kind == .pencil {
                ink.append(p)
                r = ink.reduce(CGRect(origin: start, size: .zero)) { $0.union(CGRect(origin: $1, size: .zero)) }
            }
            var layer = makeLayer(kind, r)
            if kind == .line || kind == .arrow {
                layer.points = [start, end].map { CGPoint(x: ($0.x-r.minX)/layer.width, y: ($0.y-r.minY)/layer.height) }
            }
            if kind == .text {
                layer.textResizing = .fixed
            }
            if kind == .pencil {
                layer.points = ink.map { CGPoint(x: ($0.x-r.minX)/layer.width, y: ($0.y-r.minY)/layer.height) }
            }
            placeDrawnLayer(layer, in: &art)
            preview = art
        }
        needsDisplay = true
    }

    private func placeDrawnLayer(_ layer: Layer, in art: inout Artboard) {
        art.place(layer, in: drawParent)
        let index = art.layers.count - 1
        art.layers[index].x.round()
        art.layers[index].y.round()
    }

    private func makeLayer(_ kind: ShapeKind, _ rect: CGRect) -> Layer {
        let background = drawParent.flatMap { liveScene.byID[$0]?.layer.fill } ?? canvasBackground
        let color = NSColor(hex:background)
        let luminance = 0.213*color.redComponent + 0.715*color.greenComponent + 0.072*color.blueComponent
        let textColor = luminance < 0.5 ? "FFFFFF" : "25223B"
        let count = board.layers.filter { $0.kind == kind }.count + 1
        var layer = Layer(id: draftID, kind: kind, name: "\(kind.rawValue.capitalized) \(count)",
                     x: rect.minX.rounded(), y: rect.minY.rounded(), width: max(1,rect.width.rounded()), height: max(1,rect.height.rounded()),
                     fill: kind == .frame ? "FFFFFF" : kind == .text ? textColor : "8058F5", strokeWidth: kind == .pencil ? 5 : 0)
        if kind == .text { layer.text = "" }
        if kind == .line || kind == .arrow {
            layer.strokeWidth = 2
            layer.stroke = textColor
        }
        if tool == .section {
            layer.isSection = true
            layer.name = "Section \(board.layers.filter { $0.isSection == true }.count + 1)"
            layer.fill = "3B3943"
            layer.clipsContent = false
        }
        return layer
    }

    override func mouseUp(with event: NSEvent) {
        if wireEnd != nil {
            wireEnd = nil; needsDisplay = true
            guard let item = wireSource else { return }
            let p = world(convert(event.locationInWindow, from: nil)), start = wireOrigin(item)
            if hypot(start.x-p.x, start.y-p.y) < 8/scale { connectPrototype?(item.id, nil) }
            else if let frame = liveScene.ordered.last(where: {
                $0.id != item.id && $0.visible && $0.layer.kind == .frame && $0.layer.isGroup != true &&
                $0.layer.isSection != true && $0.layer.componentSet == nil && $0.rect.contains(p) && $0.allowsHit(at: p)
            }) { connectPrototype?(item.id, frame.id) }
            return
        }
        if case .move = gesture, !moveStarted, let clickSelection { choose(clickSelection) }
        if case .pan = gesture { rememberViewport() }
        if case .vectorBuild = gesture { buildRegions(subtract: event.modifierFlags.contains(.option)) }
        if case let .vectorCut(original) = gesture {
            var vector = original
            let end = world(convert(event.locationInWindow, from: nil))
            if hypot(end.x-start.x, end.y-start.y)*scale > 3 {
                vector.slice(from: start, to: end, tolerance: 0.25/scale)
                if vector.contours.count > original.contours.count {
                    previewSplitLayers(vector, original: original)
                } else if vector.contours != original.contours { previewVector(vector) }
            } else if let hit = vector.nearestSegment(to: start, within: 8/scale) {
                vector.cut(at: hit)
                if vector.contours != original.contours { previewVector(vector) }
            }
            selectedVertices = []
        }
        if let s = commentStart {
            let r = box(s,world(convert(event.locationInWindow,from:nil)))
            let area = max(r.width,r.height)*scale > 5
            presentThread(CanvasThread(at:area ? r.origin : s,size:area ? r.size : nil,scene:liveScene))
            needsDisplay = true; return
        }
        if case .draw(let kind) = gesture {
            if preview == nil {
                var art = board
                let size: CGSize
                switch kind {
                case .frame: size = CGSize(width: 400, height: 400) // Sections are frames, too.
                case .text: size = CGSize(width: 240, height: 64)
                default: size = CGSize(width: 100, height: 100)
                }
                var layer = makeLayer(kind, CGRect(origin: start, size: size))
                if kind == .line || kind == .arrow { layer.height = 1 }
                if kind == .pencil {
                    layer.width = 1
                    layer.height = 1
                    layer.points = [.zero, CGPoint(x: 0.1, y: 0.1)]
                }
                if kind == .text { layer.autoWidth = true; layer.sizeToText() }
                placeDrawnLayer(layer, in: &art)
                preview = art
            }
            if var preview {
                if kind == .frame, let frame = preview.scene.byID[draftID] {
                    let enclosed = liveScene.ordered.filter { $0.layer.parentID == drawParent && $0.visible && !$0.locked && frame.rect.contains($0.rect) }
                    preview.reparent(Set(enclosed.map(\.id)),to:draftID)
                }
                if let merged = mergingSharedPreview(preview) { board = merged; commit(merged) }
            }
            choose([draftID])
            finishTool()
            if kind == .text { startEditing(draftID, newlyCreated: true) }
        } else if var preview, preview != board {
            if case .move = gesture, Set(preview.layers.filter { moving.contains($0.id) }.map(\.parentID)).count == 1 {
                let point = world(convert(event.locationInWindow,from:nil))
                let graph = preview.scene
                let target = graph.frame(at:point,excluding:moving)
                preview.reparent(moving,to:target)
                for i in preview.layers.indices where moving.contains(preview.layers[i].id) && graph.byID[preview.layers[i].id]?.layer.parentID != target {
                    preview.layers[i].x.round()
                    preview.layers[i].y.round()
                }
                if let target, let flow = graph.byID[target]?.layer.stack {
                    let candidates = (graph.children[target] ?? []).filter { !moving.contains($0.id) && $0.absolutePosition != true && $0.visible }
                    let before = candidates.first { layer in
                        guard let rect = graph.byID[layer.id]?.rect else { return false }
                        switch flow.axis {
                        case .horizontal: return point.x < rect.midX && (flow.wrap != true || point.y <= rect.maxY)
                        case .vertical: return point.y < rect.midY && (flow.wrap != true || point.x <= rect.maxX)
                        case .grid: return point.y < rect.minY || (point.y <= rect.maxY && point.x < rect.midX)
                        }
                    }
                    let items = preview.layers.filter { moving.contains($0.id) }
                    preview.layers.removeAll { moving.contains($0.id) }
                    let position = before.flatMap { next in preview.layers.firstIndex { $0.id == next.id } } ?? preview.layers.count
                    preview.layers.insert(contentsOf:items,at:position)
                }
            }
            if let merged = mergingSharedPreview(preview) { board = merged; commit(merged) }
        }
        if let result = builderResult { choose([result]) }
        else if let preview, let vectorID, !preview.layers.contains(where: { $0.id == vectorID }) {
            choose(selection.intersection(preview.layers.map(\.id)))
        }
        cancelGesture()
        let location = convert(event.locationInWindow, from: nil)
        track(bounds.contains(location) ? location : nil, flags: event.modifierFlags)
    }

    private func mergingSharedPreview(_ preview: Artboard) -> Artboard? {
        guard let latest = liveRoom?.document?.design.boards.first(where:{ $0.id == preview.id }),
              let original = previewSource, latest != original else { return preview }
        // A remote edit can arrive between the last mouseDragged and mouseUp.
        guard let a = try? LiveValue.tree(original), let b = try? LiveValue.tree(preview),
              let c = try? LiveValue.tree(latest), let tree = try? LiveEdits(a,b).applied(to:c),
              let bytes = try? JSONEncoder().encode(tree), let merged = try? JSONDecoder().decode(Artboard.self,from:bytes),
              Artboard.validLayers(merged.layers) else { return nil }
        return merged
    }

    func cancelGesture() {
        wireEnd = nil
        dragSource = nil; previewSource = nil
        moveBase = nil
        moveStarted = false
        clickSelection = nil
        deepMarqueeFromFrame = false
        moving = []
        moveSnapBounds = .null
        moveAlignmentTargets = []
        moveGapTargets = []
        gapGuides = []
        guides = []
        gesture = nil
        turnReadout = nil
        preview = nil
        marquee = nil
        marqueeMatches = []
        ink = []
        lastBrushPoint = nil
        builderRegions = []
        builderResult = nil
        paintedRegions = []
        needsDisplay = true
        window?.invalidateCursorRects(for: self)
    }

    override func keyDown(with event: NSEvent) {
        if wireEnd != nil, event.keyCode == 53 { wireEnd = nil; needsDisplay = true; return }
        if inspecting && event.keyCode != 49 { super.keyDown(with: event); return }
        if vectorID != nil && handleVectorKey(event) { return }
        if crop != nil {
            if event.keyCode == 53 || event.keyCode == 36 {
                cancelGesture()
                finishCrop(event.keyCode == 36)
                return
            }
            if event.keyCode != 49 { return }
        }
        if event.modifierFlags.intersection([.command,.control,.option]).isEmpty && event.modifierFlags.contains(.shift) {
            if event.keyCode == 0 { wrapInStack(); return }
            if event.keyCode == 18 || event.keyCode == 19 {
                liveRoom?.follow(nil)
                fitSelection = event.keyCode == 19
                needsFit = true
                needsLayout = true
                return
            }
        }
        if !penNodes.isEmpty && [36,53].contains(event.keyCode) { finishPen(closed:false); return }
        if event.keyCode == 49 { spacePan = true; if let pointer { track(pointer) }; NSCursor.openHand.set(); return }
        if event.keyCode == 48 {
            let graph = liveScene
            let id = graph.ordered.last(where: { selection.contains($0.id) })?.id
            let parent = id.flatMap { graph.byID[$0]?.layer.parentID }
            let siblings = (graph.children[parent] ?? []).reversed().filter { graph.byID[$0.id]?.visible == true && graph.byID[$0.id]?.locked == false }
            if let i = siblings.firstIndex(where:{ $0.id == id }) {
                let index = (i + (event.modifierFlags.contains(.shift) ? -1 : 1) + siblings.count) % siblings.count
                choose([siblings[index].id])
            } else if let first = event.modifierFlags.contains(.shift) ? siblings.last : siblings.first { choose([first.id]) }
            return
        }
        if event.keyCode == 36, event.modifierFlags.contains(.shift) {
            let parents = Set(selection.compactMap { liveScene.byID[$0]?.layer.parentID })
            if !parents.isEmpty { choose(parents) }
            return
        }
        if event.keyCode == 36, selection.count > 1, builderInputs.count == selection.count, let first = builderInputs.last {
            editSelectedLayer(first.layerID, keepingSelection: true); return
        }
        if event.keyCode == 36, selection.count == 1, let id = selection.first, let item = liveScene.byID[id] {
            if let child = liveScene.children[id]?.last(where: { $0.visible && !$0.locked }) { choose([child.id]) }
            else if item.layer.kind == .text || item.layer.kind.supportsPointEditing { editSelectedLayer(id) }
            return
        }
        if event.modifierFlags.intersection([.command, .control, .option, .shift]) == .shift {
            if event.keyCode == 1 { changeTool(.section); return }
            if event.keyCode == 37 { changeTool(.arrow); return }
        }
        if event.modifierFlags.contains(.shift), event.keyCode == 35 { changeTool(.pencil); return }
        if event.modifierFlags.intersection([.command,.control,.option]).isEmpty,
           let item = Tool.allCases.first(where: { $0.key == event.charactersIgnoringModifiers?.lowercased() }) {
            changeTool(item)
            return
        }
        if event.keyCode == 53 {
            cancelGesture()
            if shaderSelection != nil { shaderSelection = nil; clearShader(); return }
            if paintRows != nil { paintRows = nil; clearPaintRows(); return }
            finishTool(); choose([]); return
        }
        let amount = NudgePreferences.amount(large: event.modifierFlags.contains(.shift))
        let deltas = [123: CGPoint(x: -amount,y: 0), 124: CGPoint(x: amount,y: 0),
                      125: CGPoint(x: 0,y: amount), 126: CGPoint(x: 0,y: -amount)]
        var art = board
        if let d = deltas[Int(event.keyCode)] {
            let graph = liveScene
            let roots = graph.roots(of:selection)
            for i in art.layers.indices where roots.contains(art.layers[i].id) && graph.byID[art.layers[i].id]?.locked == false {
                let t = graph.byID[art.layers[i].id]?.parentToPage.inverted() ?? .identity
                art.layers[i].x += t.a*d.x+t.c*d.y
                art.layers[i].y += t.b*d.x+t.d*d.y
            }
        } else if [51,117].contains(event.keyCode) {
            if !smartMarked.isEmpty, let smart = SmartSelection(selection,scene:liveScene) {
                let remaining = smart.editing(smartMarked,duplicate:false,in:&art)
                choose(remaining); smartMarked = []; mark([])
            } else {
                art.removeBranches(selection.filter { liveScene.byID[$0]?.locked == false })
                choose(selection.intersection(art.layers.map(\.id)))
            }
        } else { super.keyDown(with: event); return }
        if art != board { commit(art) }
    }

    var command: (CanvasCommand) -> Void = { _ in }
    private var menuLocation = CGPoint.zero

    override func menu(for event: NSEvent) -> NSMenu? {
        guard !inspecting, liveRoom?.commentOnly != true else { return nil }
        window?.makeFirstResponder(self)
        menuLocation = world(convert(event.locationInWindow, from: nil))
        let scene = liveScene
        let title = frameTitle(at: menuLocation, in: scene)
        let hit = title ?? pick(at: menuLocation, flags: event.modifierFlags)
        if let hit {
            if !selection.contains(hit.id) { choose([hit.id]) }
        } else { choose([]) }
        let menu = NSMenu()
        menu.allowsContextMenuPlugIns = false
        menu.autoenablesItems = false
        func add(_ action: CanvasCommand, enabled: Bool = true) {
            let item = NSMenuItem(title: action.rawValue, action: #selector(performMenuCommand(_:)), keyEquivalent: "")
            item.keyEquivalent = action.keys.0
            item.keyEquivalentModifierMask = action.keys.1
            item.target = self
            item.representedObject = action.rawValue
            item.isEnabled = enabled
            menu.addItem(item)
        }
        let underPointer = scene.layersUnderPointer(at: menuLocation, tolerance: 8 / scale, title: title?.id)
        if !underPointer.isEmpty {
            let submenu = NSMenu(title: "Select layer")
            for item in underPointer {
                let entry = submenu.addItem(withTitle: item.layer.name, action: #selector(selectMenuLayer(_:)), keyEquivalent: "")
                entry.image = NSImage(systemSymbolName: item.locked ? "lock.fill" : item.layer.icon, accessibilityDescription: nil)
                entry.indentationLevel = min(item.depth, 10)
                entry.representedObject = item.id
                entry.target = self
                entry.state = selection.contains(item.id) ? .on : .off
            }
            menu.addItem(withTitle: submenu.title, action: nil, keyEquivalent: "").submenu = submenu
            menu.addItem(.separator())
        }
        if !selection.isEmpty {
            if selection.count == 1, let id = selection.first, scene.byID[id]?.layer.kind == .text { add(.editText) }
            if selection.count == 1 { add(.rename) }
            add(.copy)
            add(.duplicate)
            add(.inverse)
            add(.tidy, enabled: selection.count > 1)
            for action in [CanvasCommand.sameType, .sameFill, .sameStroke, .sameEffects, .sameText, .sameFont, .sameInstance] { add(action) }
        }
        add(.pasteHere, enabled: NSPasteboard.general.availableType(from: [Self.pasteType, CopiedPaint.type] + FigmaClipboard.externalTypes) != nil)
        if !selection.isEmpty {
            add(.pasteOver, enabled: Self.hasLayerClipboard)
            add(.replace, enabled: Self.hasLayerClipboard && selection.contains { scene.byID[$0]?.locked == false })
            menu.addItem(.separator())
            add(.frame)
            add(.group)
            if selection.count == 1, let id = selection.first, scene.byID[id]?.layer.kind == .frame { add(.ungroup) }
            add(.layout)
            add(.component)
            menu.addItem(.separator())
            add(.forward)
            add(.backward)
            add(.front)
            add(.back)
            add(.remove)
        }
        menu.addItem(.separator())
        add(.fit)
        add(.panels)
        return menu
    }

    @objc private func selectMenuLayer(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? UUID, let item = liveScene.byID[id], item.visible else { return }
        choose([id])
    }

    @objc private func performMenuCommand(_ sender: NSMenuItem) {
        guard let value = sender.representedObject as? String, let action = CanvasCommand(rawValue: value) else { return }
        switch action {
        case .copy: copy(sender)
        case .pasteHere: pasteLayers(.here(menuLocation))
        case .pasteOver: pasteLayers(.overSelection)
        case .rename:
            if let id = selection.first, let item = liveScene.byID[id], item.depth == 0 && item.layer.kind == .frame {
                startRename(item)
            } else { command(.rename) }
        case .editText: if let id = selection.first { startEditing(id) }
        default: command(action)
        }
    }

    private static let pasteType = NSPasteboard.PasteboardType("studio.creativeroom.layers")

    private static let sourceType = NSPasteboard.PasteboardType("studio.creativeroom.source-document")

    private static let placementType = NSPasteboard.PasteboardType("studio.creativeroom.layer-placement")
    struct LayerClipboard {
        let layers: [Layer]
        let foreign: Bool
        let source: LayerPasteSource?
    }

    @objc func copy(_ sender: Any?) {
        if let rows = paintRows, selection.contains(rows.layerID), let layer = liveScene.byID[rows.layerID]?.layer {
            let paints = rows.source == .fill ? layer.fillStack : layer.strokeStack.map(\.paint)
            let selected = rows.indices.intersection(IndexSet(integersIn: paints.indices))
            if let item = CopiedPaint(paints: selected.map { paints[$0] }, source: rows.source) {
                item.write()
                return
            }
        }
        Self.copyLayers(selection, from: liveScene, page: board.id, session: documentSession)
    }

    @discardableResult
    static func copyLayers(_ selection: Set<UUID>, from scene: PageScene, page: UUID, session: UUID,
                           to pasteboard: NSPasteboard = .general) -> Bool {
        let layers = scene.branchCopies(selection)
        let source = LayerPasteSource(scene: scene, selection: selection, page: page)
        guard !layers.isEmpty, let data = try? JSONEncoder().encode(layers),
              let geometry = try? JSONEncoder().encode(source) else { return false }
        pasteboard.clearContents()
        guard pasteboard.setData(data, forType: pasteType) else { return false }
        pasteboard.setData(geometry, forType: placementType)
        pasteboard.setString(session.uuidString, forType: sourceType)
        FigmaClipboard.write(layers, to: pasteboard)
        return true
    }

    static var hasLayerClipboard: Bool {
        NSPasteboard.general.availableType(from: [pasteType] + FigmaClipboard.externalTypes) != nil
    }

    static func layerClipboard(session: UUID, from pb: NSPasteboard = .general) throws -> LayerClipboard? {
        if let data = pb.data(forType: pasteType) {
            let layers = try JSONDecoder().decode([Layer].self, from: data)
            guard Artboard.validLayers(layers) else { throw CocoaError(.fileReadCorruptFile) }
            let source = pb.data(forType: placementType).flatMap { try? JSONDecoder().decode(LayerPasteSource.self, from: $0) }
            return LayerClipboard(layers: layers, foreign: pb.string(forType: sourceType).map { $0 != session.uuidString } ?? false, source: source)
        }
        return try FigmaClipboard.read(from: pb).map { LayerClipboard(layers: $0, foreign: true, source: nil) }
    }

    @objc func paste(_ sender: Any?) {
        pasteLayers(.normal)
    }

    func pasteLayers(_ mode: LayerPasteMode, from pasteboard: NSPasteboard = .general) {
        guard !inspecting, liveRoom?.commentOnly != true else { return }
        if let item = CopiedPaint.read(from: pasteboard) {
            if case .overSelection = mode { return }
            var art = board
            let scene = liveScene
            for index in art.layers.indices where selection.contains(art.layers[index].id) &&
                scene.byID[art.layers[index].id]?.locked == false {
                if let rows = paintRows, rows.layerID == art.layers[index].id {
                    switch rows.source {
                    case .fill:
                        if let list = item.replacing(rows.indices, in: art.layers[index].fillStack) { art.layers[index].setFills(list) }
                    case .stroke:
                        if let list = item.replacing(rows.indices, in: art.layers[index].strokeStack) { art.layers[index].setStrokes(list) }
                    }
                } else {
                    item.append(to: &art.layers[index])
                }
            }
            if art != board { commit(art) }
            return
        }
        let clipboard: LayerClipboard
        do {
            guard let payload = try Self.layerClipboard(session: documentSession, from: pasteboard) else { return }
            clipboard = payload
        } catch {
            if let window {
                let alert = NSAlert()
                if MediaImport.fileURLs(on: pasteboard).isEmpty {
                    alert.messageText = "This selection could not be imported"
                    alert.informativeText = "Use Copy as PNG in Figma to paste its appearance as an image."
                } else {
                    alert.messageText = "The image file could not be opened"
                    alert.informativeText = error.localizedDescription
                }
                alert.beginSheetModal(for: window)
            }
            return
        }
        var art = board
        let view = CGRect(x: bounds.minX + canvasInsets.left, y: bounds.minY,
                          width: max(1, bounds.width - canvasInsets.left - canvasInsets.right), height: bounds.height)
        let visible = box(world(view.origin), world(CGPoint(x: view.maxX, y: view.maxY)))
        var targets = selection
        if case .normal = mode, let previousPaste, previousPaste.page == board.id,
           previousPaste.changeCount == pasteboard.changeCount {
            targets = previousPaste.targets
        }
        let ids = art.pasteLayers(clipboard.layers, source: clipboard.source, importing: clipboard.foreign,
                                  selection: targets, viewport: visible, mode: mode)
        guard !ids.isEmpty else { return }
        commit(art)
        choose(ids)
        if case .normal = mode { previousPaste = (board.id, pasteboard.changeCount, targets) }
        let pasted = art.scene.bounds(of: ids)
        guard !pasted.isEmpty, !visible.contains(pasted) else { return }
        let factor = min(1, visible.width / max(1, pasted.width), visible.height / max(1, pasted.height))
        if factor < 1 { adjustZoom(factor * 0.94, at: CGPoint(x: view.midX, y: view.midY)) }
        let current = box(world(view.origin), world(CGPoint(x: view.maxX, y: view.maxY)))
        offset.x += (max(0, current.minX - pasted.minX) - max(0, pasted.maxX - current.maxX)) * scale
        offset.y += (max(0, current.minY - pasted.minY) - max(0, pasted.maxY - current.maxY)) * scale
        positionEditors()
        rememberViewport()
        needsDisplay = true
    }

    @objc override func selectAll(_ sender: Any?) {
        choose(Set(board.layers.filter { $0.visible && !$0.locked && $0.parentID == nil }.map(\.id)))
    }

    override func keyUp(with event: NSEvent) {
        if event.keyCode == 49 { spacePan = false; if let pointer { track(pointer) }; window?.invalidateCursorRects(for:self); return }
        super.keyUp(with:event)
    }

    override func resignFirstResponder() -> Bool {
        spacePan = false
        return super.resignFirstResponder()
    }

    func clearPen() { penNodes = []; penParent = nil; needsDisplay = true }

    private func pendingPen(closed: Bool) -> Layer? {
        guard penNodes.count >= 2 else { return nil }
        var rect = CGRect.null
        for node in penNodes {
            for side in [-1.0,1.0] {
                let point = CGPoint(x:node.point.x + side*node.handle.width,y:node.point.y + side*node.handle.height)
                rect = rect.union(CGRect(origin:point,size:.zero))
            }
        }
        let width = max(1,rect.width), height = max(1,rect.height)
        let nodes = penNodes.map { node in
            PenNode(point:CGPoint(x:(node.point.x-rect.minX)/width,y:(node.point.y-rect.minY)/height),
                    handle:CGSize(width:node.handle.width/width,height:node.handle.height/height))
        }
        return Layer(id:penID,kind:.pen,name:"Vector",x:rect.minX,y:rect.minY,width:width,height:height,
                     fill:"8058F5",stroke:"8058F5",strokeWidth:2,nodes:nodes,closedPath:closed)
    }

    private func finishPen(closed: Bool) {
        if let layer = pendingPen(closed:closed) {
            var page = board
            page.place(layer,in:penParent)
            commit(page)
            choose([layer.id])
        }
        clearPen()
        finishTool()
    }

    private func prepareMove(_ event: NSEvent) {
        gesture = .move
        let graph = liveScene
        moving = graph.roots(of: selection.filter { graph.byID[$0]?.locked == false })
        if event.modifierFlags.contains(.option) {
            var copy = board
            var newIDs = Set<UUID>()
            for id in moving {
                let branch = graph.branchCopies([id])
                newIDs.formUnion(copy.insertCopies(branch,in:graph.byID[id]?.layer.parentID,offset:0))
            }
            moving = newIDs
            moveBase = copy
        }
        let base = moveBase?.scene ?? graph
        let items = moving.compactMap { base.byID[$0] }
        guard let first = items.first, items.allSatisfy({ $0.layer.parentID == first.layer.parentID }) else { return }
        let parent = first.layer.parentID
        moveSnapBounds = items.reduce(.null) { $0.union($1.rect) }
        let siblings = base.snapTargets(for: moving, parent: parent, includeContainer: false)
        moveAlignmentTargets = siblings
        if let parent, let frame = base.byID[parent] {
            moveAlignmentTargets.insert(frame.rect, at: 0)
            if frame.layer.stack != nil && items.contains(where: { $0.layer.absolutePosition != true }) { return }
        }
        moveGapTargets = siblings
    }

    func updateDocumentBoard(_ page: Artboard, scene: PageScene? = nil) {
        let previous = editingID.flatMap { liveScene.byID[$0]?.layer }
        if let vectorID, gesture != nil, (scene ?? page.scene).byID[vectorID]?.layer != liveScene.byID[vectorID]?.layer {
            cancelGesture()
        }
        if let vectorID, page.id != board.id || (scene ?? page.scene).byID[vectorID].map({ !$0.visible || $0.locked || !$0.layer.kind.supportsPointEditing }) != false {
            endVectorEditing()
        }
        board = page
        cachedScene = scene
        if let openComment, popover?.isShown == true {
            if let updated = page.comments?.first(where: { $0.id == openComment.thread.id }) {
                openComment.refresh(updated)
            } else if !openComment.thread.messages.isEmpty {
                closeThread()
            }
        }
        if vectorID != nil { refreshVectorInspector() }
        guard let field = inlineText, let previous, let next = liveScene.byID[previous.id]?.layer,
              !field.hasMarkedText(), previous.text != next.text || previous.fontName != next.fontName ||
              previous.fontSize != next.fontSize || previous.bold != next.bold ||
              previous.typeSettings != next.typeSettings || previous.fill != next.fill || previous.textRuns != next.textRuns else { return }
        let selection = field.selectedRange()
        let length = (next.text as NSString).length
        let attributes = next.textAttributes()
        field.textStorage?.setAttributedString(next.attributedText)
        field.listFont = attributes[.font] as? NSFont
        field.typingAttributes = attributes
        field.defaultParagraphStyle = attributes[.paragraphStyle] as? NSParagraphStyle
        field.insertionPointColor = NSColor(hex: next.fill)
        let start = min(selection.location, length)
        field.setSelectedRange(NSRange(location: start, length: min(selection.length, length - start)))
        if previous.text != next.text { field.undoManager?.removeAllActions() }
    }

    func startEditing(_ id: UUID, click: NSEvent? = nil, newlyCreated: Bool = false) {
        guard liveRoom?.commentOnly != true else { return }
        guard let item = liveScene.byID[id], item.layer.kind == .text, item.visible, !item.locked else { return }
        choose([id])
        if inlineText != nil { window?.makeFirstResponder(self) }
        if item.layer.width <= 2 && item.layer.height <= 2 && item.layer.fixedTextHeight == nil,
           let i = board.layers.firstIndex(where: { $0.id == id }) {
            board.layers[i].autoWidth = true
            board.layers[i].sizeToText()
            commit(board)
        }
        let field = CanvasTextView(frame: .zero)
        field.autoresizingMask = []
        field.insertionPointColor = NSColor(hex: item.layer.fill)
        field.textColor = NSColor(hex:item.layer.fill)
        field.drawsBackground = false
        field.backgroundColor = NSColor(hex: item.layer.parentID.flatMap { liveScene.byID[$0]?.layer.fill } ?? canvasBackground)
        field.isRichText = true
        field.importsGraphics = false
        field.usesFontPanel = true
        field.allowsUndo = true
        field.isAutomaticQuoteSubstitutionEnabled = false
        field.isAutomaticDashSubstitutionEnabled = false
        field.textContainerInset = .zero
        field.textContainer?.lineFragmentPadding = 0
        field.isVerticallyResizable = false
        field.isHorizontallyResizable = false
        field.textContainer?.widthTracksTextView = true
        field.textContainer?.heightTracksTextView = false
        field.textContainer?.containerSize = CGSize(width: 1, height: CGFloat.greatestFiniteMagnitude)
        let attributes = item.layer.textAttributes()
        field.textStorage?.setAttributedString(item.layer.attributedText)
        field.listFont = attributes[.font] as? NSFont
        field.typingAttributes = attributes
        field.defaultParagraphStyle = attributes[.paragraphStyle] as? NSParagraphStyle
        field.alignment = item.layer.typography.alignment.paragraph
        field.delegate = field
        field.selectionChanged = { [weak self, weak field] in
            guard let self, let field, field.window?.firstResponder === field else { return }
            let range = field.selectedRange()
            self.textSelectionChanged(range.length > 0 ? CanvasTextSelection(layerID: id, source: field.string, range: range) : nil)
        }
        field.onEdit = { [weak self,weak field] in
            guard let self, let field, let i = self.board.layers.firstIndex(where: { $0.id == id }) else { return }
            var page = self.board
            if page.layers[i].text != field.string { page.layers[i].textVariable = nil }
            page.layers[i].readRichText(field.attributedString())
            page.layers[i].fitEditedText()
            self.board = page
            self.positionEditors()
            self.needsDisplay = true
            self.commit(page)
        }
        field.endSelection = { [weak self] in self?.textSelectionChanged(nil) }
        field.finish = { [weak self,weak field] in
            guard let self, let field else { return }
            field.finish = nil
            field.onEdit = nil
            self.inlineText = nil
            self.editingID = nil
            field.superview?.removeFromSuperview()
            if newlyCreated, self.board.layers.contains(where: { $0.id == id && $0.text.isEmpty }) {
                self.board.removeBranches([id])
                self.commit(self.board)
                self.choose(self.selection.subtracting([id]))
            }
            self.needsDisplay = true
        }
        editingID = id
        needsDisplay = true
        inlineText = field
        let host = TextHost()
        host.addSubview(field)
        addSubview(host)
        positionEditors()
        window?.makeFirstResponder(field)
        if let click, click.clickCount < 2 {
            let point = field.convert(click.locationInWindow, from: nil)
            let index = field.characterIndexForInsertion(at: point)
            if index != NSNotFound {
                let caret = NSRange(location: index, length: 0)
                field.setSelectedRange(caret)
            }
        } else { field.selectAll(nil) }
    }

    private func drawSizeBadge(width: Double, height: Double, edge: CanvasLabelEdges.Edge) {
        let format = FloatingPointFormatStyle<Double>.number.precision(.fractionLength(0...2)).grouping(.never)
        let label = (width.formatted(format) + " × " + height.formatted(format)) as NSString
        let attributes: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedDigitSystemFont(ofSize: 10/scale, weight: .medium),
            .foregroundColor: NSColor.white]
        let size = label.size(withAttributes: attributes)
        let box = CGRect(x: (edge.length-size.width)/2 - 5/scale, y: 7/scale,
                         width: size.width + 10/scale, height: size.height + 4/scale)
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current?.cgContext.concatenate(edge.transform)
        (theme == .optiFlowz ? theme.canvasGlow(darkInk: true) : NSColor(hex: "7955E5")).setFill()
        NSBezierPath(roundedRect: box, xRadius: 3/scale, yRadius: 3/scale).fill()
        label.draw(at: CGPoint(x: box.minX + 5/scale, y: box.minY + 2/scale), withAttributes: attributes)
        NSGraphicsContext.restoreGraphicsState()
    }

    func positionEditors() {
        if let field = nameField, let id = nameID, let item = liveScene.byID[id] {
            let width = max(135, min(360, field.intrinsicContentSize.width + 28))
            let anchor = CanvasLabelEdges(item).top.point(-3/scale, -24/scale)
            field.frame = CGRect(x: origin.x+anchor.x*scale, y: origin.y+anchor.y*scale, width: width, height: 24)
        }
        guard let field = inlineText, let host = field.superview, let id = editingID else { return }
        guard let item = liveScene.byID[id], item.visible, !item.locked else {
            DispatchQueue.main.async { [weak self] in
                guard let self, self.editingID == id else { return }
                let item = self.liveScene.byID[id]
                if item == nil || item?.visible == false || item?.locked == true { self.window?.makeFirstResponder(self) }
            }
            return
        }
        let r = item.rect
        let content = item.layer.textDrawingRect.offsetBy(dx: r.minX - item.layer.x, dy: r.minY - item.layer.y)
        let ink = item.layer.textInkBounds.offsetBy(dx: r.minX - item.layer.x, dy: r.minY - item.layer.y)
        let editingBounds = r.union(content).union(ink)
        // Keep TextKit in document points. Scaling the host scales glyphs and the caret
        // together without introducing a second line break calculation at the current zoom.
        let size = CGSize(width: max(2, r.width), height: editingBounds.height)
        let textOrigin = CGPoint(x:item.layer.x,y:item.layer.y+editingBounds.minY-r.minY).applying(item.toPage)
        host.frameRotation = 0
        host.frame = CGRect(x: origin.x+textOrigin.x*scale, y: origin.y+textOrigin.y*scale, width: size.width*scale, height: size.height*scale)
        host.frameRotation = -item.pageAngle
        host.bounds = CGRect(origin: .zero, size: size)
        field.frame = host.bounds
        field.lineOffset = content.minY - editingBounds.minY
    }

    override func scrollWheel(with event: NSEvent) {
        liveRoom?.follow(nil)
        interactiveUpdate()
        if event.modifierFlags.contains(.command) {
            adjustZoom(exp(-event.scrollingDeltaY * 0.015), at: convert(event.locationInWindow, from: nil))
        } else {
            offset.x += event.scrollingDeltaX
            offset.y += event.scrollingDeltaY
            rememberViewport(continuous: true)
            positionEditors()
            window?.invalidateCursorRects(for: self)
            needsDisplay = true
        }
        track(convert(event.locationInWindow, from: nil), flags: event.modifierFlags)
    }

    override func magnify(with event: NSEvent) {
        liveRoom?.follow(nil)
        interactiveUpdate()
        let point = convert(event.locationInWindow, from: nil)
        adjustZoom(1 + event.magnification, at: point)
        track(point, flags: event.modifierFlags)
    }

    private func adjustZoom(_ factor: CGFloat, at point: CGPoint) {
        effectsCache.zooming = true
        zoomDeadline = CACurrentMediaTime() + 0.12
        let anchor = world(point)
        scale = min(12, max(0.025, scale * factor))
        offset.x += point.x - (origin.x + anchor.x * scale)
        offset.y += point.y - (origin.y + anchor.y * scale)
        positionEditors()
        zoomChanged(scale)
        rememberViewport(continuous: true)
        needsDisplay = true
    }
}

private final class TextHost: NSView {
    override var isFlipped: Bool { true }
}

final class CanvasTextView: NSTextView, NSTextViewDelegate {
    var selectionChanged: (() -> Void)?
    func textViewDidChangeSelection(_ notification: Notification) { selectionChanged?() }
    var endSelection: (() -> Void)?
    var lineOffset: CGFloat = 0 {
        didSet {
            if oldValue != lineOffset { invalidateTextContainerOrigin(); needsDisplay = true }
        }
    }
    override var textContainerOrigin: NSPoint {
        let origin = super.textContainerOrigin
        return NSPoint(x: origin.x, y: origin.y + lineOffset)
    }
    private let typingUndo = UndoManager()
    override var undoManager: UndoManager? { typingUndo }
    var finish: (() -> Void)?
    var onEdit: (() -> Void)?
    override func mouseDown(with event: NSEvent) {
        if event.clickCount == 2 { selectAll(nil) }
        else { super.mouseDown(with: event) }
    }
    var listFont: NSFont?

    private func changeListIndent(by amount: Int) -> Bool {
        let caret = selectedRange()
        guard caret.length == 0 else { return false }
        let source = string as NSString
        let range = source.paragraphRange(for: caret)
        guard let bullet = BulletParagraph(source.substring(with: range)) else { return false }
        let prefix = BulletParagraph.prefix(level: bullet.level + amount)
        let original = NSRange(location: range.location, length: bullet.prefix.utf16.count)
        insertText(prefix, replacementRange: original)
        let offset = max(0, caret.location - NSMaxRange(original))
        setSelectedRange(NSRange(location: range.location + prefix.utf16.count + offset, length: 0))
        return true
    }

    override func insertTab(_ sender: Any?) {
        if !changeListIndent(by: 1) { super.insertTab(sender) }
    }

    override func insertBacktab(_ sender: Any?) {
        if !changeListIndent(by: -1) { super.insertBacktab(sender) }
    }

    override func insertNewline(_ sender: Any?) {
        let value = string as NSString
        let caret = selectedRange()
        let range = value.paragraphRange(for: NSRange(location: caret.location, length: 0))
        let line = value.substring(with: range)
        guard let bullet = BulletParagraph(line), caret.location >= range.location + bullet.prefix.utf16.count else {
            super.insertNewline(sender)
            return
        }
        if line.trimmingCharacters(in: .newlines) == bullet.prefix {
            insertText("", replacementRange: NSRange(location: range.location, length: bullet.prefix.utf16.count))
        } else {
            insertText("\n" + BulletParagraph.prefix(level: bullet.level), replacementRange: caret)
        }
    }
    override func didChangeText() {
        if let storage = textStorage, let base = defaultParagraphStyle, let listFont {
            let source = storage.string as NSString
            var location = 0
            while location < source.length {
                let range = source.paragraphRange(for: NSRange(location: location, length: 0))
                let style = BulletParagraph(source.substring(with: range))?.style(base: base, font: listFont) ?? base
                if storage.attribute(.paragraphStyle, at: location, effectiveRange: nil) as? NSParagraphStyle != style {
                    storage.addAttribute(.paragraphStyle, value: style, range: range)
                }
                location = NSMaxRange(range)
            }
        }
        super.didChangeText()
        onEdit?()
    }
    override func resignFirstResponder() -> Bool {
        let result = super.resignFirstResponder()
        if result { finish?() }
        return result
    }
    override func keyDown(with event: NSEvent) {
        if !hasMarkedText(), event.keyCode == 53 || (event.keyCode == 36 && event.modifierFlags.contains(.command)) {
            let canvas = superview?.superview
            let host = window
            endSelection?()
            // Escape finishes text editing, as does clicking outside the field.
            finish?()
            host?.makeFirstResponder(canvas)
            return
        }
        super.keyDown(with:event)
    }
}

private extension DrawingView {
    var currentVector: EditableVector? {
        guard let vectorID, liveRoom?.commentOnly != true,
              let item = liveScene.byID[vectorID] else { return nil }
        return EditableVector(item)
    }

    var draftVector: EditableVector? {
        guard let preview else { return currentVector }
        guard let vectorID, let item = preview.scene.byID[vectorID] else { return nil }
        return EditableVector(item)
    }

    func refreshVectorInspector() {
        // Selection can change while NSViewRepresentable is applying a document update.
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            let state = vectorTools
            if state.layerID != vectorID { state.layerID = vectorID }
            if state.count != selectedVertices.count { state.count = selectedVertices.count }
            guard let vector = currentVector, let layer = liveScene.byID[vector.layerID]?.layer else { return }
            let canWidth = vector.contours.count == 1 && !vector.contours[0].closed && layer.strokeStack.first?.pattern == .solid
            if state.canChangeWidth != canWidth { state.canChangeWidth = canWidth }
            let anchors = vector.markers.filter { $0.part == .anchor && self.selectedVertices.contains($0.index) }
            let bounds = anchors.reduce(CGRect.null) { $0.union(CGRect(origin: $1.point, size: .zero)) }
            let position = bounds.isNull ? nil : CGPoint(x: bounds.midX, y: bounds.midY).applying(vector.parentToPage.inverted())
            if state.position != position { state.position = position }
            let vertices = anchors.map { vector.contours[$0.index.contour].vertices[$0.index.vertex] }
            let modes = Set(vertices.map(\.handleMode)), radii = Set(vertices.map { $0.radius ?? 0 })
            let mode = modes.count == 1 ? modes.first : nil
            let radius = radii.count == 1 ? radii.first : nil
            if state.mode != mode { state.mode = mode }
            if state.cornerRadius != radius { state.cornerRadius = radius }
        }
    }

    func showVectorTools() {
        vectorTools.choose = { [weak self] in self?.useVectorTool($0) }
        vectorTools.mirror = { [weak self] in self?.setMirror($0) }
        vectorTools.align = { [weak self] in self?.alignVertices($0) }
        vectorTools.move = { [weak self] axis, value in
            guard let self, var vector = currentVector, let center = vectorTools.position else { return }
            vector.translate(selectedVertices, dx: axis ? value-center.x : 0, dy: axis ? 0 : value-center.y)
            applyVector(vector)
        }
        vectorTools.roundCorners = { [weak self] radius in
            guard let self, var vector = currentVector else { return }
            for m in vector.markers where m.part == .anchor && selectedVertices.contains(m.index) {
                vector.contours[m.index.contour].vertices[m.index.vertex].radius = radius > 0 ? radius : nil
            }
            applyVector(vector)
        }
        vectorTools.selectAll = { [weak self] in self?.selectAllVertices() }
        vectorTools.deleteSelected = { [weak self] in self?.deleteVertices() }
        vectorTools.finish = { [weak self] in self?.endVectorEditing() }
        refreshVectorInspector()
    }

    func useVectorTool(_ tool: VectorTool) {
        cancelGesture()
        selectedEdge = nil
        vectorTools.tool = tool
        hoverRegion = nil
        window?.makeFirstResponder(self)
        if let pointer { track(pointer) }
    }

    func selectAllVertices() {
        guard let vector = currentVector else { return }
        selectedVertices = Set(vector.markers.filter { $0.part == .anchor }.map(\.index))
        useVectorTool(.move)
    }

    func previewVector(_ vector: EditableVector) {
        guard liveRoom?.commentOnly != true, vector.layerID == vectorID,
              let item = liveScene.byID[vector.layerID], item.visible, !item.locked,
              let i = board.layers.firstIndex(where: { $0.id == vector.layerID }) else { cancelGesture(); return }
        var art = board
        if vector.contours.isEmpty { art.removeBranches([vector.layerID]) }
        else { vector.write(to: &art.layers[i]) }
        preview = art
        previewSource = dragSource ?? board
        needsDisplay = true
    }

    func applyVector(_ vector: EditableVector) {
        previewVector(vector)
        if let preview, preview != board { commit(preview) }
        cancelGesture()
        window?.makeFirstResponder(self)
    }

    func previewSplitLayers(_ vector: EditableVector, original: EditableVector) {
        guard let i = board.layers.firstIndex(where: { $0.id == vector.layerID }) else { return }
        var art = board, remaining = vector, copies: [Layer] = []
        let added = vector.contours.filter { !original.contours.contains($0) }
        guard added.count > 1 else { previewVector(vector); return }
        // Leave unrelated contours on their original layer.
        for contour in added.dropFirst() {
            guard let c = remaining.contours.lastIndex(of: contour) else { continue }
            remaining.contours.remove(at: c)
            var part = vector, layer = art.layers[i]
            part.contours = [contour]
            layer.id = UUID()
            layer.componentSet = nil
            layer.slot = nil
            layer.overrides = nil
            layer.component = nil
            layer.instanceOf = nil
            part.write(to: &layer)
            copies.append(layer)
        }
        remaining.write(to: &art.layers[i])
        art.layers.insert(contentsOf: copies, at: i+1)
        previewSource = dragSource ?? board
        preview = art
    }

    func deleteVertices() {
        guard var vector = currentVector, !selectedVertices.isEmpty else { return }
        for c in vector.contours.indices.reversed() {
            for i in vector.contours[c].vertices.indices.reversed() where selectedVertices.contains(.init(contour: c, vertex: i)) {
                vector.contours[c].vertices.remove(at: i)
            }
            if vector.contours[c].vertices.count < 2 { vector.contours.remove(at: c) }
            else if !vector.contours[c].closed {
                vector.contours[c].vertices[0].incoming = nil
                let end = vector.contours[c].vertices.count-1
                vector.contours[c].vertices[end].outgoing = nil
            }
        }
        selectedVertices = []
        applyVector(vector)
    }

    func setMirror(_ mode: VectorMirroring) {
        guard var vector = currentVector else { return }
        for target in vector.markers where target.part == .anchor && selectedVertices.contains(target.index) {
            let i = target.index
            var v = vector.contours[i.contour].vertices[i.vertex]
            v.mirroring = mode
            if mode != .independent, let a = v.incoming, let b = v.outgoing {
                let dx = b.x-v.point.x, dy = b.y-v.point.y, length = hypot(dx,dy)
                if length > 0 {
                    let reach = mode == .symmetric ? length : hypot(a.x-v.point.x,a.y-v.point.y)
                    v.incoming = CGPoint(x:v.point.x-dx*reach/length,y:v.point.y-dy*reach/length)
                }
            }
            vector.contours[i.contour].vertices[i.vertex] = v
        }
        applyVector(vector)
    }

    func alignVertices(_ action: AlignmentAction) {
        guard var vector = currentVector else { return }
        let anchors = vector.markers.filter { $0.part == .anchor && selectedVertices.contains($0.index) }
        guard anchors.count > 1 else { return }
        let horizontally = [.top,.bottom,.vertical].contains(action)
        let values = anchors.map { horizontally ? $0.point.y : $0.point.x }
        let low = values.min() ?? 0, high = values.max() ?? 0
        let mid: CGFloat
        switch action {
        case .left,.top: mid = low
        case .right,.bottom: mid = high
        case .horizontal,.vertical: mid = (low+high)/2
        }
        for anchor in anchors {
            vector.drag(anchor, dx: horizontally ? 0 : mid-anchor.point.x, dy: horizontally ? mid-anchor.point.y : 0, option: false)
        }
        applyVector(vector)
    }

    func gesturePath(close: Bool) -> NSBezierPath {
        let path = NSBezierPath()
        if let first = ink.first {
            path.move(to: first)
            for p in ink.dropFirst() { path.line(to: p) }
            if close { path.close() }
        }
        return path
    }

    func drawVectorGuides(_ vector: EditableVector, item: PlacedLayer, accent: NSColor) {
        if vectorTools.tool == .builder {
            for region in builderRegions { accent.withAlphaComponent(0.32).setFill(); NSBezierPath(cgPath:region).fill() }
            if gesture == nil, let pointer, let region = builderRegion(at: world(pointer)) {
                accent.withAlphaComponent(0.24).setFill(); NSBezierPath(cgPath:region).fill()
            }
        }
        if vectorTools.tool == .width, let stroke = item.layer.strokeStack.first, let axis = StrokeAxis(item.pathInPage().cgPath) {
            let pink = NSColor.systemPink
            for stop in stroke.widthPoints ?? [] {
                let (p,n) = axis.frame(at:stop.position), r = stop.width/2
                let a = CGPoint(x:p.x-n.x*r,y:p.y-n.y*r), b = CGPoint(x:p.x+n.x*r,y:p.y+n.y*r)
                pink.setStroke(); let line = NSBezierPath(); line.move(to:a); line.line(to:b); line.lineWidth = 1/scale; line.stroke()
                for point in [a,p,b] {
                    let size: CGFloat = 5/scale
                    let handle = NSBezierPath(ovalIn:CGRect(x:point.x-size/2,y:point.y-size/2,width:size,height:size))
                    (stop.id == widthPointID ? pink : NSColor.white).setFill(); handle.fill(); handle.lineWidth = 1/scale; handle.stroke()
                }
            }
        }
        if let c = hoverRegion, vectorTools.tool == .paint, vector.contours.indices.contains(c) {
            let region = vector.contourPath(c)
            accent.withAlphaComponent(0.24).setFill()
            region.fill()
            NSGraphicsContext.saveGraphicsState()
            region.addClip()
            let box = region.bounds, hatch = NSBezierPath(), step = 8/scale
            let visible = CGRect(origin: world(bounds.origin), size: CGSize(width: bounds.width/scale, height: bounds.height/scale)).intersection(box)
            if !visible.isNull {
                for x in stride(from: visible.minX-visible.height, through: visible.maxX, by: step) {
                    hatch.move(to: CGPoint(x:x,y:visible.maxY)); hatch.line(to: CGPoint(x:x+visible.height,y:visible.minY))
                }
                hatch.lineWidth = 1/scale; accent.setStroke(); hatch.stroke()
            }
            NSGraphicsContext.restoreGraphicsState()
        }
        vector.draw(path: item.pathInPage(), selected: selectedVertices, handles: handleVertices, scale: scale, accent: accent)
        if let index = hoverSegment ?? selectedEdge, gesture == nil, vector.contours.indices.contains(index.contour),
           vector.edges(in: index.contour).contains(index.vertex), [.move,.bend,.cut,.insert].contains(vectorTools.tool) {
            let curve = vector.cubic(index), path = NSBezierPath()
            path.move(to: curve.a); curve.append(to: path)
            accent.setStroke(); path.lineWidth = 2.4/scale; path.stroke()
        }
        if case .vectorLasso = gesture {
            let path = gesturePath(close: true)
            accent.withAlphaComponent(0.12).setFill(); path.fill()
            path.setLineDash([4/scale,3/scale], count: 2, phase: 0)
            accent.setStroke(); path.lineWidth = 1/scale; path.stroke()
        }
        if case .vectorCut = gesture {
            let path = gesturePath(close: false)
            path.lineWidth = 1/scale; accent.setStroke(); path.stroke()
        }
        if vectorTools.tool == .erase, let pointer {
            let p = world(pointer), radius = vectorTools.diameter/(2*scale)
            let ring = NSBezierPath(ovalIn: CGRect(x:p.x-radius,y:p.y-radius,width:2*radius,height:2*radius))
            NSColor.white.setStroke(); ring.lineWidth = 2/scale; ring.stroke()
            accent.setStroke(); ring.lineWidth = 1/scale; ring.stroke()
        }
    }

    func startVectorGesture(_ original: EditableVector, item: PlacedLayer, event: NSEvent) -> Bool {
        guard liveRoom?.commentOnly != true else { return false }
        let tool = vectorTools.tool, shift = event.modifierFlags.contains(.shift)
        let marker = original.markers(selected: handleVertices).min {
            hypot($0.point.x-start.x,$0.point.y-start.y) < hypot($1.point.x-start.x,$1.point.y-start.y)
        }.flatMap { hypot($0.point.x-start.x,$0.point.y-start.y) <= 7/scale ? $0 : nil }
        let hit = original.nearestSegment(to: start, within: 8/scale)
        selectedEdge = nil
        defer { needsDisplay = true; window?.invalidateCursorRects(for: self) }
        switch tool {
        case .move, .bend:
            if let marker {
                if marker.part == .anchor {
                    if shift && selectedVertices.contains(marker.index) { selectedVertices.remove(marker.index); return true }
                    if shift { selectedVertices.insert(marker.index) }
                    else if !selectedVertices.contains(marker.index) { selectedVertices = [marker.index] }
                }
                gesture = .vector(original, marker)
                if tool == .bend && marker.part == .anchor {
                    var draft = original
                    let v = draft.contours[marker.index.contour].vertices[marker.index.vertex]
                    draft.smooth(marker.index, enabled: [v.incoming,v.outgoing].compactMap { $0 }.allSatisfy { $0 == v.point })
                    previewVector(draft)
                }
            } else if let hit {
                if tool == .bend {
                    // A click introduces a point with the same tangent on the existing curve.
                    // Dragging instead uses the original segment, without introducing a vertex.
                    var draft = original
                    selectedVertices = [draft.insert(hit)]
                    previewVector(draft)
                } else {
                    selectedEdge = hit.index
                    let ends: Set = [hit.index, original.next(hit.index)]
                    selectedVertices = shift ? selectedVertices.symmetricDifference(ends) : ends
                }
                gesture = .vectorSegment(original, hit)
            } else {
                if item.hits(start, tolerance: 5/scale) { selectedVertices = []; return true }
                return false
            }
        case .builder:
            gesture = .vectorBuild
            collectRegion(at: start)
        case .width:
            if let axis = StrokeAxis(item.pathInPage().cgPath), let stroke = item.layer.strokeStack.first, stroke.pattern == .solid {
                for stop in stroke.widthPoints ?? [] {
                    let (p,n) = axis.frame(at:stop.position)
                    for side: CGFloat in [-1,1,0] {
                        let r = side*stop.width/2
                        if hypot(start.x-p.x-n.x*r, start.y-p.y-n.y*r) <= 5/scale {
                            widthPointID = stop.id
                            gesture = .vectorWidth(axis,stop,side == 0)
                            return true
                        }
                    }
                }
                let hit = axis.closest(to:start)
                if hit.distance <= 8/scale {
                    let stop = StrokeWidthPoint(position:hit.t,width:stroke.width(at:hit.t))
                    widthPointID = stop.id
                    previewWidth(stop)
                    gesture = .vectorWidth(axis,stop,false)
                }
            }
        case .insert:
            if let hit {
                var draft = original
                selectedVertices = [draft.insert(hit)]
                previewVector(draft)
            }
        case .lasso:
            ink = [start]
            if !shift { selectedVertices = [] }
            gesture = .vectorLasso(selectedVertices)
        case .cut:
            gesture = .vectorCut(original); ink = [start]
        case .erase:
            gesture = .vectorErase; selectedVertices = []
            brushVector(to: start)
        case .paint:
            gesture = .vectorPaint; selectedVertices = []
            paintRegion(at: start)
        }
        return true
    }

    func brushVector(to p: CGPoint) {
        guard var draft = draftVector else { return }
        let original = draft.contours
        draft.erase(from: lastBrushPoint ?? p, to: p, radius: vectorTools.diameter/(2*scale), inheritedFill: liveScene.byID[draft.layerID]?.layer.hasVisibleFill == true)
        lastBrushPoint = p
        if draft.contours != original { previewVector(draft) }
    }

    func paintRegion(at p: CGPoint) {
        guard var draft = draftVector, let c = draft.region(at: p), paintedRegions.insert(c).inserted,
              let layer = liveScene.byID[draft.layerID]?.layer else { return }
        let paint = vectorTools.paint
        let contour = draft.contours[c]
        let inherited = layer.hasVisibleFill ? (layer.paint ?? LayerPaint(layer.fill)) : nil
        let erase = contour.excludesFill != true && (contour.regionPaint ?? inherited)?.matchesAppearance(of: paint) == true
        if draft.contours.count == 1, let i = board.layers.firstIndex(where: { $0.id == layer.id }) {
            var art = board
            if art.layers[i].contours?.first?.regionPaint != nil || art.layers[i].contours?.first?.excludesFill == true {
                art.layers[i].contours?[0].regionPaint = nil
                art.layers[i].contours?[0].excludesFill = nil
            }
            art.layers[i].setFills(erase ? [] : [paint])
            preview = art; previewSource = dragSource ?? board; needsDisplay = true
            return
        }
        draft.contours[c].excludesFill = erase ? true : nil
        draft.contours[c].regionPaint = erase ? nil : paint
        previewVector(draft)
    }

    func handleVectorKey(_ event: NSEvent) -> Bool {
        let flags = event.modifierFlags.intersection([.command,.shift,.option,.control])
        let key = event.charactersIgnoringModifiers?.lowercased()
        if flags == .command && key == "a" { selectAllVertices(); return true }
        if [36,53,76].contains(event.keyCode) { endVectorEditing(); return true }
        if flags == .shift, key == "e" || key == "b" { useVectorTool(key == "e" ? .erase : .paint); return true }
        if flags.isEmpty, let key, !key.isEmpty, let tool = VectorTool.allCases.first(where: { $0.shortcut.lowercased() == key }) {
            useVectorTool(tool); return true
        }
        if [51,117].contains(event.keyCode) {
            if vectorTools.tool == .width { deleteWidthPoint() } else { deleteVertices() }
            return true
        }
        if (123...126).contains(event.keyCode), var vector = currentVector {
            let amount: CGFloat = flags.contains(.shift) ? 10 : 1
            let dx: CGFloat = event.keyCode == 123 ? -amount : event.keyCode == 124 ? amount : 0
            let dy: CGFloat = event.keyCode == 126 ? -amount : event.keyCode == 125 ? amount : 0
            if !selectedVertices.isEmpty { vector.translate(selectedVertices, dx: dx, dy: dy); applyVector(vector) }
            return true
        }
        return false
    }
}

private extension DrawingView {
    func previewWidth(_ stop: StrokeWidthPoint) {
        guard liveRoom?.commentOnly != true, let vector = currentVector,
              let i = board.layers.firstIndex(where: { $0.id == vector.layerID }) else { return }
        var art = board, strokes = art.layers[i].strokeStack
        guard !strokes.isEmpty else { return }
        var stops = strokes[0].widthPoints ?? []
        if let index = stops.firstIndex(where: { $0.id == stop.id }) { stops[index] = stop }
        else { stops.append(stop) }
        strokes[0].widthPoints = stops.sorted { $0.position < $1.position }
        art.layers[i].setStrokes(strokes)
        preview = art; previewSource = dragSource ?? board; needsDisplay = true
    }

    func deleteWidthPoint() {
        guard let id = widthPointID, let vector = currentVector,
              let i = board.layers.firstIndex(where: { $0.id == vector.layerID }) else { return }
        var art = board, strokes = art.layers[i].strokeStack
        guard !strokes.isEmpty, var stops = strokes[0].widthPoints else { return }
        stops.removeAll { $0.id == id }
        strokes[0].widthPoints = stops.isEmpty ? nil : stops
        art.layers[i].setStrokes(strokes)
        widthPointID = nil
        if art != board { commit(art) }
    }

    var builderInputs: [EditableVector] {
        liveScene.ordered.compactMap { selection.contains($0.id) ? EditableVector($0) : nil }
    }

    func builderRegion(at p: CGPoint) -> CGPath? {
        var included: CGPath?, excluded: CGPath?
        for vector in builderInputs {
            for c in vector.contours.indices where vector.contours[c].closed {
                let path = vector.contourPath(c).cgPath
                if path.contains(p) { included = included.map { $0.intersection(path) } ?? path }
                else { excluded = excluded.map { $0.union(path) } ?? path }
            }
        }
        guard let included else { return nil }
        let face = excluded.map { included.subtracting($0) } ?? included
        return face.componentsSeparated().first(where: { $0.contains(p) })
    }

    func collectRegion(at p: CGPoint) {
        guard !builderRegions.contains(where: { $0.contains(p) }), let face = builderRegion(at:p) else { return }
        builderRegions.append(face); needsDisplay = true
    }

    func buildRegions(subtract: Bool) {
        guard var region = builderRegions.first, var output = currentVector, liveRoom?.commentOnly != true else { return }
        for next in builderRegions.dropFirst() { region = region.union(next) }
        guard let source = liveScene.byID[output.layerID]?.layer else { return }
        var art = board, changed = false, donors = Set<UUID>()
        for var vector in builderInputs {
            guard let i = art.layers.firstIndex(where: { $0.id == vector.layerID }) else { continue }
            var remaining: [EditableVector.Contour] = []
            for c in vector.contours.indices {
                let contour = vector.contours[c], path = vector.contourPath(c).cgPath
                guard contour.closed, !path.intersection(region).isEmpty else { remaining.append(contour); continue }
                var parts = EditableVector.readContours(path.subtracting(region))
                for j in parts.indices { parts[j].regionPaint = contour.regionPaint; parts[j].excludesFill = contour.excludesFill }
                remaining += parts; changed = true; donors.insert(vector.layerID)
            }
            vector.contours = remaining
            if remaining.isEmpty { art.layers.remove(at:i) }
            else { vector.write(to:&art.layers[i]) }
        }
        guard changed else { return }
        if !subtract {
            output.contours = EditableVector.readContours(region)
            guard !output.contours.isEmpty else { return }
            var layer = source
            if art.layers.contains(where: { $0.id == layer.id }) {
                layer.id = UUID(); layer.slot = nil; layer.component = nil; layer.instanceOf = nil; layer.overrides = nil; layer.componentSet = nil
            }
            output.write(to:&layer)
            let top = board.layers.lastIndex { donors.contains($0.id) } ?? board.layers.count-1
            let below = Set(board.layers.prefix(top+1).map(\.id))
            let insert = art.layers.lastIndex(where: { below.contains($0.id) }).map { $0+1 } ?? 0
            art.layers.insert(layer, at:insert)
            builderResult = layer.id
        }
        selectedVertices = []
        preview = art; previewSource = dragSource ?? board
    }
}
