import Collaboration
import SwiftUI
import UniformTypeIdentifiers

/// Tracks across the sidebar even after the pointer leaves the thumbnail's scroll view.
private struct CardPointer: NSViewRepresentable {
    let open: () -> Void
    let track: (CGPoint, Bool) -> Void

    func makeNSView(context: Context) -> Surface { Surface() }
    func updateNSView(_ view: Surface, context: Context) { view.open = open; view.track = track }

    final class Surface: NSView {
        var open: (() -> Void)?
        var track: ((CGPoint, Bool) -> Void)?
        private var start: CGPoint?
        private var dragged = false
        override var isFlipped: Bool { true }
        override func hitTest(_ point: NSPoint) -> NSView? {
            let p = convert(point, from: superview)
            // Leave the heart, ellipsis and contextual menu to their SwiftUI controls.
            if p.x > bounds.maxX - 28 || NSApp.currentEvent?.type == .rightMouseDown ||
                NSApp.currentEvent?.modifierFlags.contains(.control) == true { return nil }
            return super.hitTest(point)
        }
        override func mouseDown(with event: NSEvent) { start = event.locationInWindow; dragged = false }
        override func mouseDragged(with event: NSEvent) {
            guard let start else { return }
            let p = event.locationInWindow
            guard dragged || hypot(p.x-start.x, p.y-start.y) >= 4 else { return }
            dragged = true
            track?(convert(p, from: nil), false)
        }
        override func mouseUp(with event: NSEvent) {
            guard start != nil else { return }
            start = nil
            let p = convert(event.locationInWindow, from: nil)
            if dragged { track?(p, true) } else if bounds.contains(p) { open?() }
            dragged = false
        }
    }
}

struct ProjectLibrary {
    let root: URL
    init(root: URL? = nil) {
        self.root = root ?? FileManager.default.urls(for:.applicationSupportDirectory,in:.userDomainMask)[0]
            .appending(path:"CreativeRoom/Projects",directoryHint:.isDirectory)
    }
    static func supports(_ url: URL) -> Bool { ["creativeroom", "crslide", "crvector"].contains(url.pathExtension.lowercased()) }

    static func workspace(of url: URL) -> DesignWorkspace {
        if url.pathExtension.lowercased() == "crvector" { return .vector }
        if url.pathExtension.lowercased() == "crslide" { return .slides }
        struct Header: Decodable { let workspace: DesignWorkspace? }
        guard let bytes = try? Data(contentsOf: url, options: .mappedIfSafe),
              let header = try? JSONDecoder().decode(Header.self, from: bytes) else { return .design }
        return header.workspace ?? .design
    }
    private static let recentKey = "localDesignHistory"
    static func remember(_ url: URL?) {
        guard let url, url.isFileURL, Self.supports(url) else { return }
        let path = url.standardizedFileURL.path
        let previous = UserDefaults.standard.stringArray(forKey:recentKey) ?? []
        UserDefaults.standard.set(Array(([path]+previous.filter { $0 != path }).prefix(60)),forKey:recentKey)
    }
    static var recentFiles: [URL] {
        (UserDefaults.standard.stringArray(forKey:recentKey) ?? []).map { URL(fileURLWithPath:$0) }
    }
    func installStarterDesigns() throws {
        let fm = FileManager.default
        let inbox = root.appendingPathComponent(".starter-designs-v1", isDirectory: true)
        let receipt = inbox.appendingPathComponent(".paper-studio-installed")
        guard !fm.fileExists(atPath: receipt.path) else { return }
        let title = "Welcome to CreativeRoom"
        guard let resources = Bundle.main.url(forResource: "Starter Designs", withExtension: nil) else {
            throw CocoaError(.fileNoSuchFile)
        }
        let source = resources.appendingPathComponent(title + ".creativeroom")
        let destination = root.appendingPathComponent("Getting Started", isDirectory: true)
        let pending = inbox.appendingPathComponent(".paper-studio-pending.creativeroom")

        // Publish the inbox and its pending document together on first launch.
        if !fm.fileExists(atPath: inbox.path) {
            try fm.createDirectory(at: root, withIntermediateDirectories: true)
            let stage = root.appendingPathComponent(".starters-" + UUID().uuidString)
            try fm.createDirectory(at: stage, withIntermediateDirectories: false)
            defer { try? fm.removeItem(at: stage) }
            try fm.copyItem(at: source, to: stage.appendingPathComponent(pending.lastPathComponent))
            do { try fm.moveItem(at: stage, to: inbox) }
            catch { if !fm.fileExists(atPath: inbox.path) { throw error } }
        }

        let contents = fm.fileExists(atPath: destination.path) ? try files(in: destination) : []
        let previous = try contents.filter { try isPreviousStarter($0) }
        let oldPendingWelcome = inbox.appendingPathComponent(title + ".creativeroom")
        let archive = destination.appendingPathComponent("Previous editions", isDirectory: true)
        // Mark intent before relocating older documents so an interrupted migration
        // can finish. An empty legacy inbox alone means the welcome was deleted.
        if !fm.fileExists(atPath: pending.path),
           previous.contains(where: { $0.lastPathComponent.hasPrefix(title) }) || fm.fileExists(atPath: oldPendingWelcome.path) {
            try Data(contentsOf: source).write(to: pending, options: .atomic)
        }
        if !previous.isEmpty {
            try fm.createDirectory(at: archive, withIntermediateDirectories: true)
            for file in previous {
                try moveStarter(file, into: archive, title: file.deletingPathExtension().lastPathComponent)
            }
        }
        // These are unconsumed bundle resources from a previous installer.
        if fm.fileExists(atPath: oldPendingWelcome.path) { try fm.removeItem(at: oldPendingWelcome) }
        let oldPendingKit = inbox.appendingPathComponent("Mobile UI Kit.creativeroom")
        if fm.fileExists(atPath: oldPendingKit.path) { try fm.removeItem(at: oldPendingKit) }
        if fm.fileExists(atPath: pending.path) {
            try fm.createDirectory(at: destination, withIntermediateDirectories: true)
            try moveStarter(pending, into: destination, title: title)
        }
        try Data().write(to: receipt, options: .atomic)
    }

    private func isPreviousStarter(_ url: URL) throws -> Bool {
        let title = url.deletingPathExtension().lastPathComponent
        let ids: Set<String>
        switch title {
        case "Welcome to CreativeRoom", "Welcome to CreativeRoom (0.1.2)":
            ids = ["5F32E2BE-B1D9-4B62-AC08-386C44B932D7", "0D913E3B-B97B-46AB-90F0-2A9F94BBBBFC"]
        case "Mobile UI Kit", "Mobile UI Kit (0.1.2)":
            ids = ["AA824FA3-9F45-4325-B33B-ED4EF70D2D3B", "9376FA81-E7C4-45A3-BA96-9BEB2D8D836F"]
        default:
            return false
        }
        struct Header: Decodable {
            struct Board: Decodable { let id: UUID }
            let boards: [Board]
        }
        let bytes = try Data(contentsOf: url)
        guard let id = (try? JSONDecoder().decode(Header.self, from: bytes))?.boards.first?.id else { return false }
        return ids.contains(id.uuidString)
    }

    private func moveStarter(_ source: URL, into folder: URL, title: String) throws {
        let fm = FileManager.default
        var copy = 1
        while fm.fileExists(atPath: source.path) {
            let name = copy == 1 ? title : "\(title) \(copy)"
            do {
                try fm.moveItem(at: source, to: folder.appendingPathComponent(name + ".creativeroom"))
                return
            } catch let error as CocoaError where error.code == .fileWriteFileExists {
                copy += 1
            } catch {
                if fm.fileExists(atPath: source.path) { throw error }
            }
        }
    }

    func folders() throws -> [URL] {
        try FileManager.default.createDirectory(at:root,withIntermediateDirectories:true)
        return try FileManager.default.contentsOfDirectory(at:root,includingPropertiesForKeys:[.isDirectoryKey],options:.skipsHiddenFiles)
            .filter { (try? $0.resourceValues(forKeys:[.isDirectoryKey]).isDirectory) == true }
            .sorted { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }
    }
    func files(in folder: URL) throws -> [URL] {
        try FileManager.default.contentsOfDirectory(at:folder,includingPropertiesForKeys:[.contentModificationDateKey],options:.skipsHiddenFiles)
            .filter(Self.supports)
    }
    private func name(_ raw: String) throws -> String {
        let value = raw.trimmingCharacters(in:.whitespacesAndNewlines)
        guard !value.isEmpty, !value.hasPrefix("."), !value.contains("/"), !value.contains(":"),
              !value.contains(where: { $0.isNewline }) else { throw CocoaError(.fileWriteInvalidFileName) }
        return value
    }
    func createProject(_ title: String) throws -> URL {
        _ = try folders()
        let folder = root.appending(path:try name(title),directoryHint:.isDirectory)
        try FileManager.default.createDirectory(at:folder,withIntermediateDirectories:false)
        return folder
    }
    func rename(_ item: URL, to title: String, project: Bool) throws -> URL {
        var dest = item.deletingLastPathComponent().appending(path: try name(title))
        if !project { dest.appendPathExtension(item.pathExtension) }
        if dest.standardizedFileURL.path == item.standardizedFileURL.path { return item }
        return try relocate(item, to: dest)
    }

    func moveDesign(_ item: URL, into project: URL) throws -> URL {
        guard Self.supports(item),
              try folders().contains(where: { $0.standardizedFileURL.path == project.standardizedFileURL.path }) else {
            throw CocoaError(.fileWriteInvalidFileName)
        }
        let destination = project.appendingPathComponent(item.lastPathComponent)
        if destination.standardizedFileURL.path == item.standardizedFileURL.path { return item }
        return try relocate(item, to: destination)
    }

    private func relocate(_ item: URL, to dest: URL) throws -> URL {
        let coordinator = NSFileCoordinator()
        var conflict: NSError?
        var failure: Error?
        coordinator.coordinate(writingItemAt: item, options: .forMoving, writingItemAt: dest, options: [],
                               error: &conflict) { source, target in
            do {
                try FileManager.default.moveItem(at: source, to: target)
                coordinator.item(at: source, didMoveTo: target)
            } catch { failure = error }
        }
        if let error = failure ?? conflict { throw error }
        return dest
    }

    func makeDesign(fromTemplate source: URL, currentDesign: Design? = nil) throws -> URL {
        let drafts = root.appending(path: "Drafts", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: drafts, withIntermediateDirectories: true)
        return try duplicate(source, project: false, into: drafts, contents: currentDesign?.encoded())
    }

    func duplicate(_ item: URL, project: Bool, into destination: URL? = nil, contents: Data? = nil) throws -> URL {
        let folder = destination ?? item.deletingLastPathComponent()
        let base = project ? item.lastPathComponent : item.deletingPathExtension().lastPathComponent
        var index = 1
        while true {
            let suffix = index == 1 ? " copy" : " copy " + String(index)
            var url = folder.appending(path: base + suffix)
            if !project { url.appendPathExtension(item.pathExtension) }
            do {
                if let contents { try contents.write(to: url, options: .withoutOverwriting) }
                else { try FileManager.default.copyItem(at: item, to: url) }
                return url
            }
            catch let error as CocoaError where error.code == .fileWriteFileExists { index += 1 }
        }
    }

    func createDesign(_ title: String, in folder: URL, design: Design = Design()) throws -> URL {
        let url = folder.appending(path:try name(title)).appendingPathExtension(design.workspace == .vector ? "crvector" : design.workspace == .slides ? "crslide" : "creativeroom")
        try design.encoded().write(to:url,options:.withoutOverwriting)
        return url
    }
}

@MainActor
private final class DesignCollection: ObservableObject {
    static let favorites = DesignCollection(key: "favoriteDesignPaths")
    static let templates = DesignCollection(key: "templateDesignPaths")
    private let key: String
    @Published private(set) var paths: Set<String> {
        didSet { UserDefaults.standard.set(paths.sorted(), forKey: key) }
    }
    private init(key: String) {
        self.key = key
        paths = Set(UserDefaults.standard.stringArray(forKey: key) ?? [])
    }

    func contains(_ url: URL) -> Bool { paths.contains(url.standardizedFileURL.path) }

    func toggle(_ url: URL) {
        let path = url.standardizedFileURL.path
        if paths.contains(path) { paths.remove(path) } else { paths.insert(path) }
    }

    func updatePaths(for item: URL, movedTo destination: URL? = nil) {
        let old = item.standardizedFileURL.path
        paths = Set(paths.compactMap { path in
            guard path == old || path.hasPrefix(old + "/") else { return path }
            return destination.map { $0.standardizedFileURL.path + String(path.dropFirst(old.count)) }
        })
    }
}

enum LibraryLocation: Equatable {
    case all, favorites, templates, slides, vector, settings, project(URL)

    var workspace: DesignWorkspace? {
        switch self { case .slides: .slides; case .vector: .vector; default: nil }
    }
    var creationTitle: String {
        switch self { case .slides: "New slide deck"; case .vector: "New vector artwork"; default: "New design" }
    }
    var folder: URL? {
        if case let .project(url) = self { return url }
        return nil
    }
    var title: String {
        switch self {
        case .all: "All designs"
        case .favorites: "Favorite designs"
        case .templates: "Templates"
        case .slides: "Slides"
        case .vector: "Vector"
        case .settings: "Settings"
        case .project(let url): url.lastPathComponent
        }
    }
}

private enum HomeCard: Identifiable {
    case file(URL), shared(SharedRoomBookmark)
    var id: String {
        switch self { case .file(let url): "file:" + url.path; case .shared(let item): "shared:" + item.id }
    }
}

struct ProjectHome: View {
    @ObservedObject private var sync = ServerSync.shared
    @AppStorage(StudioTheme.preference) private var theme = StudioTheme.device
    @Environment(\.controlActiveState) private var active
    private let library = ProjectLibrary()
    @State private var folders: [URL] = []
    @State private var files: [URL] = []
    @State private var modified: [URL:Date] = [:]
    @Binding var selected: LibraryLocation
    @ObservedObject private var sharedRooms = SharedRoomLibrary.shared
    @ObservedObject private var favorites = DesignCollection.favorites
    @ObservedObject private var templates = DesignCollection.templates
    @State private var folderBounds: [URL: CGRect] = [:]
    @State private var folderListBounds = CGRect.zero
    @State private var cardDrag: CardDrag?
    @State private var sharedDrag: SharedCardDrag?
    private struct SharedCardDrag { let bookmark: SharedRoomBookmark; let point: CGPoint }
    private var hoveredFolder: URL? { (cardDrag?.point ?? sharedDrag?.point).flatMap { dropFolder(at: $0) } }
    private struct CardDrag: Equatable { let url: URL; let point: CGPoint }
    private func dropFolder(at point: CGPoint) -> URL? {
        guard folderListBounds.contains(point) else { return nil }
        return folders.first { folderBounds[$0]?.contains(point) == true }
    }
    @State private var hoveredDesign: URL?
    @State private var query = ""
    @State private var workspaces: [URL: DesignWorkspace] = [:]
    @State private var sheet: Creation?
    @State private var name = ""
    @State private var error: String?
    @State private var openingFiles = Set<URL>()
    @State private var formError: String?
    @State private var actionItem: URL?
    @State private var trashTarget: URL?
    @State private var isProject = false
    @State private var shareTarget: URL?
    private enum Creation: String, Identifiable { case project, design, rename; var id: Self { self } }

    private var sidebar: some View {
        VStack(alignment:.leading,spacing:14) {
            HStack {
                Image(nsImage:NSApp.applicationIconImage).resizable().frame(width:38,height:38)
                Text("CreativeRoom").font(.title3.bold())
            }
            VStack(spacing: 3) {
                location(.all, symbol: "square.grid.2x2")
                location(.favorites, symbol: "heart")
                location(.templates, symbol: "rectangle.on.rectangle.angled")
                location(.slides, symbol: "rectangle.on.rectangle")
                location(.vector, symbol: "point.topleft.down.to.point.bottomright.curvepath")
                location(.settings, symbol: "gearshape")
            }
            Divider()
            HStack {
                Text("Projects").font(.headline)
                Spacer()
                Button { begin(.project) } label:{ Image(systemName:"plus") }.buttonStyle(.plain).accessibilityLabel("New project")
            }
            ScrollView {
                VStack(alignment:.leading,spacing:3) {
                    ForEach(folders,id:\.self) { folder in
                        location(.project(folder), symbol: "folder")
                            .overlay(alignment: .trailing) { more(folder, project: true) }
                            .background(hoveredFolder == folder ? Color.accentColor.opacity(0.24) : .clear, in: RoundedRectangle(cornerRadius: 6))
                            .onGeometryChange(for: CGRect.self) { $0.frame(in: .named("library")) } action: { folderBounds[folder] = $0 }
                            .contextMenu { actions(folder, project: true) }
                    }
                }
            }
            .onGeometryChange(for: CGRect.self) { $0.frame(in: .named("library")) } action: { folderListBounds = $0 }
            Divider()
            HomeAccountRow()
        }.padding(16).frame(width:WorkspaceChrome.libraryWidth).background(theme.sidebar)
    }

    private var homeContent: some View {
        HStack(spacing:0) {
            sidebar
            Divider()
            if selected == .settings {
                StudioSettingsPage()
            } else {
                libraryContent
            }
        }.frame(minWidth:770,minHeight:490)
        .coordinateSpace(name: "library")
        .overlay(alignment: .bottom) {
            if let transfer = sync.activeTransfer {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text(transfer.action + " " + transfer.title + "…").lineLimit(1)
                }.padding(10).background(.regularMaterial, in: Capsule()).padding()
                    .allowsHitTesting(false)
            }
        }
        .overlay(alignment: .topLeading) {
            if let drag = cardDrag {
                Label(drag.url.deletingPathExtension().lastPathComponent, systemImage: "doc")
                    .font(.callout).padding(7).background(.regularMaterial, in: RoundedRectangle(cornerRadius: 6))
                    .fixedSize().offset(x: drag.point.x + 10, y: drag.point.y + 10).allowsHitTesting(false)
            }
        }
        .overlay(alignment: .topLeading) {
            if let drag = sharedDrag {
                Label(drag.bookmark.title, systemImage: drag.bookmark.workspace.tabIcon)
                    .font(.callout).padding(7).background(.regularMaterial, in: RoundedRectangle(cornerRadius: 6))
                    .fixedSize().offset(x: drag.point.x + 10, y: drag.point.y + 10).allowsHitTesting(false)
            }
        }
        .onAppear {
            sync.start()
            do { try library.installStarterDesigns() } catch { self.error = error.localizedDescription }
            reload()
        }
        .task {
            while !Task.isCancelled {
                if NSApp.isActive { sharedRooms.refresh() }
                do { try await Task.sleep(for: .seconds(18)) } catch { break }
            }
        }
        .onChange(of: sync.changes) { reload() }
        .onDisappear { sharedRooms.stopChecking() }
        .task(id: modified) {
            let dates = modified
            let kinds = await PreviewReader.shared.workspaces(for: dates)
            guard !Task.isCancelled, dates == modified else { return }
            workspaces = kinds
        }
        .onChange(of:active) { if active == .key { reload(); sharedRooms.refresh() } }
        .onChange(of:selected) { if selected != .settings { reload() } }
    }

    var body: some View {
        homeContent
        .sheet(item:$sheet) { mode in
            VStack(alignment:.leading,spacing:15) {
                Text(mode == .rename ? (isProject ? "Rename project" : "Rename design") : mode == .project ? "New project" : selected.creationTitle).font(.title2.bold())
                TextField("Name",text:$name).onSubmit { create(mode) }
                if mode == .design {
                    Text("Project · \(selected.folder?.lastPathComponent ?? "Drafts")").foregroundStyle(.secondary) }
                if let formError { Text(formError).foregroundStyle(.red) }
                HStack { Spacer(); Button("Cancel") { sheet = nil }.keyboardShortcut(.cancelAction)
                    Button(mode == .rename ? "Rename" : "Create") { create(mode) }.keyboardShortcut(.defaultAction).disabled(name.trimmingCharacters(in:.whitespaces).isEmpty) }
            }.padding(20).frame(width:350)
        }
        .confirmationDialog("Share “" + (shareTarget?.lastPathComponent ?? "") + "” with everyone on this server?",
            isPresented: Binding(get: { shareTarget != nil }, set: { if !$0 { shareTarget = nil } }), presenting: shareTarget) { item in
            Button("Share on server") { sync.share(item, folder: isProject) }
            Button("Cancel", role: .cancel) {}
        } message: { _ in Text("All key holders can edit these documents. Changes will also be saved on this Mac.") }
        .confirmationDialog("Move “" + (trashTarget?.lastPathComponent ?? "") + "” to Trash?",
            isPresented: Binding(get: { trashTarget != nil }, set: { if !$0 { trashTarget = nil } }), presenting: trashTarget) { item in
            Button("Move to Trash", role: .destructive) {
                do {
                    let path = item.standardizedFileURL.path
                    let open = NSDocumentController.shared.documents.contains { doc in
                        guard let other = doc.fileURL?.standardizedFileURL.path else { return false }
                        return other == path || other.hasPrefix(path + "/")
                    }
                    guard !open else { error = "Close the open design before moving it or its project to Trash."; return }
                    try FileManager.default.trashItem(at: item, resultingItemURL: nil)
                    sync.trashed(item)
                    if isProject { sharedRooms.movedProject(from: item, to: nil) }
                    favorites.updatePaths(for: item)
                    templates.updatePaths(for: item)
                    if selected.folder?.standardizedFileURL.path == path { selected = .all }
                    reload()
                } catch { self.error = error.localizedDescription }
            }
            Button("Cancel", role: .cancel) {}
        } message: { item in
            if sync.status(item) != nil { Text("Only the Mac copy moves to Trash. The server copy will download again at the next sync.") }
            else { Text(isProject ? "The project folder and its contents can be restored from Trash." : "You can restore this design from Trash.") }
        }
        .alert("Projects",isPresented:Binding(get:{ error != nil },set:{ if !$0 { error = nil } })) { Button("OK"){} } message:{ Text(error ?? "") }
    }

    private var libraryContent: some View {
        VStack(alignment:.leading,spacing:18) {
            if selected == .slides { StudioBanner(artwork: .slides) }
            else if selected == .vector { StudioBanner(artwork: .vector) }
            else if selected == .all { StudioBanner() }
            else if selected == .favorites {
                StudioBanner(artwork: .favorites(files.filter { favorites.contains($0) }.count + sharedRooms.bookmarks.filter(\.isFavorite).count))
            } else if selected == .templates {
                StudioBanner(artwork: .templates(files.filter { templates.contains($0) }.count))
            }
            HStack {
                Text(selected.title).font(.largeTitle.bold())
                Spacer()
                Button("Join session…") { JoinRequest.shared.show() }
                Button("New project") { begin(.project) }
                if selected == .templates {
                    Button("Add template…") { chooseTemplate() }.buttonStyle(.borderedProminent)
                } else if selected == .slides || selected == .vector {
                    Button(selected.creationTitle) { begin(.design) }.buttonStyle(.borderedProminent)
                } else {
                    Button("New design") { begin(.design) }.buttonStyle(.borderedProminent)
                }
            }
            HStack {
                Image(systemName:"magnifyingglass").foregroundStyle(.secondary)
                TextField(selected == .slides ? "Search slide decks" : selected == .vector ? "Search vector artwork" : selected == .templates ? "Search templates" : "Search designs",text:$query).textFieldStyle(.plain)
                Spacer()
                Button {
                    NSWorkspace.shared.open(selected.folder ?? library.root)
                } label: {
                    Label("Show in Finder", systemImage: "folder")
                }
                .help("Show project folder in Finder")
                .accessibilityLabel("Show project folder in Finder")
                Button("Open file…") { openFile() }
            }
            Divider()
            let visible = files.filter { file in
                (selected.workspace == nil || workspaces[file] == selected.workspace) &&
                (selected != .favorites || favorites.contains(file)) &&
                (selected != .templates || templates.contains(file)) &&
                (query.isEmpty || file.lastPathComponent.localizedCaseInsensitiveContains(query))
            }
            let shared = sharedRooms.bookmarks.filter { $0.matches(selected, query: query) }
            if let message = sharedRooms.error { Text(message).font(.callout).foregroundStyle(.red) }
            if visible.isEmpty && shared.isEmpty {
                Group {
                    if selected.workspace != nil && files.contains(where: { workspaces[$0] == nil }) {
                        ProgressView().controlSize(.small)
                    } else if selected == .templates && query.isEmpty {
                        ContentUnavailableView("No templates yet", systemImage: "rectangle.on.rectangle.angled",
                            description: Text("Choose Add template or save a design from its ••• menu."))
                    } else if (selected == .slides || selected == .vector) && query.isEmpty {
                        ContentUnavailableView(selected == .slides ? "No slide decks yet" : "No vector artwork yet",
                            systemImage: selected == .slides ? "rectangle.on.rectangle" : "point.topleft.down.to.point.bottomright.curvepath")
                    } else if selected == .favorites && query.isEmpty {
                        ContentUnavailableView("No favorite designs yet", systemImage: "heart",
                            description: Text("Click the heart on a design to add it here."))
                    } else {
                        ContentUnavailableView(query.isEmpty ? "No designs yet" : "No matching designs",
                        systemImage:"square.on.square",description:Text(query.isEmpty ? "Create a design or open a local CreativeRoom file." : "Try another name."))
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)
            } else {
                ScrollView {
                    LazyVGrid(columns:[GridItem(.adaptive(minimum:224,maximum:320),spacing:14)],alignment:.leading,spacing:18) {
                        ForEach(orderedCards(visible, shared)) { card in
                            switch card {
                            case .shared(let bookmark):
                            SharedProjectCard(bookmark: bookmark, library: sharedRooms, folders: folders,
                                open: { openShared(bookmark) }, move: { moveShared(bookmark, to: $0) })
                                .overlay {
                                    GeometryReader { geo in
                                        CardPointer(open: { openShared(bookmark) }, track: { local, ended in
                                            let origin = geo.frame(in: .named("library")).origin
                                            let point = CGPoint(x: origin.x + local.x, y: origin.y + local.y)
                                            if ended {
                                                sharedDrag = nil
                                                if let folder = dropFolder(at: point) { moveShared(bookmark, to: folder) }
                                            } else { sharedDrag = SharedCardDrag(bookmark: bookmark, point: point) }
                                        })
                                    }.accessibilityHidden(true)
                                }
                            case .file(let url):
                            VStack(alignment: .leading, spacing: 6) {
                                Button { activateCard(url) } label: {
                                    ProjectThumbnail(url:url,modified:modified[url] ?? .distantPast)
                                }.buttonStyle(.plain).accessibilityLabel((selected == .templates ? "Use template " : "Open ") + url.deletingPathExtension().lastPathComponent)
                                .overlay(alignment: .topTrailing) {
                                    if hoveredDesign == url || favorites.contains(url) {
                                        favoriteButton(url)
                                    }
                                }
                                HStack {
                                    Button(url.deletingPathExtension().lastPathComponent) { activateCard(url) }
                                        .font(.headline).lineLimit(1).buttonStyle(.plain)
                                    Spacer(minLength: 2)
                                    more(url, project: false)
                                }
                                SyncLabel(url: url)
                                if selected == .templates {
                                    Button("Use template") { activateCard(url) }.buttonStyle(.link).font(.caption)
                                } else {
                                    HStack(spacing: 6) {
                                        if let kind = workspaces[url] { WorkspaceTypeLabel(kind: kind) }
                                        Text(url.deletingLastPathComponent().lastPathComponent)
                                            .font(.caption).foregroundStyle(.secondary).lineLimit(1)
                                    }
                                }
                            }
                            .contentShape(Rectangle())
                            .overlay {
                                GeometryReader { geo in
                                    CardPointer(open: { activateCard(url) }, track: { local, ended in
                                        let origin = geo.frame(in: .named("library")).origin
                                        let point = CGPoint(x: origin.x + local.x, y: origin.y + local.y)
                                        if ended {
                                            cardDrag = nil
                                            if let target = dropFolder(at: point) { _ = moveDesign(url, into: target) }
                                        } else { cardDrag = CardDrag(url: url, point: point) }
                                    })
                                }.accessibilityHidden(true)
                            }
                            .onHover { inside in
                                if inside { hoveredDesign = url }
                                else if hoveredDesign == url { hoveredDesign = nil }
                            }
                            .contextMenu { actions(url, project: false) }
                            }
                        }
                    }.padding(2)
                }
            }
        }.padding(25)
    }

    private func orderedCards(_ files: [URL], _ shared: [SharedRoomBookmark]) -> [HomeCard] {
        func date(_ card: HomeCard) -> Date {
            switch card { case .file(let url): modified[url] ?? .distantPast; case .shared(let item): item.lastJoined }
        }
        return (files.map(HomeCard.file) + shared.map(HomeCard.shared)).sorted {
            date($0) == date($1) ? $0.id < $1.id : date($0) > date($1)
        }
    }

    private func openShared(_ bookmark: SharedRoomBookmark) {
        if sharedRooms.availability[bookmark.id] == .offline {
            sharedRooms.check(bookmark)
            error = "The host is offline. This connection stays on Home; join again when they start the session."
            return
        }
        do { try JoinRequest.shared.join(bookmark.invitation) } catch { self.error = error.localizedDescription }
    }
    private func moveShared(_ bookmark: SharedRoomBookmark, to folder: URL?) {
        sharedRooms.move(bookmark.id, to: folder)
        if let folder { selected = .project(folder) }
        query = ""
    }

    private func favoriteButton(_ url: URL) -> some View {
        let marked = favorites.contains(url)
        let action = marked ? "Remove from favorites" : "Add to favorites"
        return Button { favorites.toggle(url) } label: {
            Image(systemName: marked ? "heart.fill" : "heart")
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(marked ? Color(red: 1, green: 0.52, blue: 0.66) : .white)
                .frame(width: 28, height: 28)
                .background(.black.opacity(0.75), in: RoundedRectangle(cornerRadius: 7))
        }
        .buttonStyle(.plain)
        .accessibilityLabel(action + ": " + url.deletingPathExtension().lastPathComponent)
        .help(action)
        .padding(7)
    }

    private func more(_ item: URL, project: Bool) -> some View {
        Menu { actions(item, project: project) } label: {
            Image(systemName: "ellipsis").frame(width: 24, height: 20).contentShape(Rectangle())
        }.menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
            .accessibilityLabel("More actions for " + item.lastPathComponent)
    }

    @ViewBuilder private func actions(_ item: URL, project: Bool) -> some View {
        if selected == .templates && !project {
            Button("Use template") { activateCard(item) }
        }
        Button(selected == .templates && !project ? "Edit original" : "Open") { if project { selected = .project(item) } else { open(item) } }
        if sync.server != nil {
            if sync.status(item) == nil {
                Button(project ? "Share all documents on server…" : "Share on server…") { shareTarget = item; isProject = project }
            } else if let link = sync.link(item) {
                Button("Copy team link") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(link, forType: .string)
                }
            }
        }
        if project { Button("New design…") { selected = .project(item); begin(.design) } }
        if !project {
            Menu("Move to project") {
                ForEach(folders, id: \.self) { folder in
                    Button(folder.lastPathComponent) { _ = moveDesign(item, into: folder) }
                        .disabled(item.deletingLastPathComponent().standardizedFileURL.path == folder.standardizedFileURL.path)
                }
            }
            Button(templates.contains(item) ? "Remove from templates" : "Add to templates") { templates.toggle(item) }
            Button(favorites.contains(item) ? "Remove from favorites" : "Add to favorites") { favorites.toggle(item) }
        }
        Button("Rename…") {
            actionItem = item
            isProject = project
            name = project ? item.lastPathComponent : item.deletingPathExtension().lastPathComponent
            formError = nil
            sheet = .rename
        }
        Button("Duplicate") {
            do { let copy = try library.duplicate(item, project: project)
                sync.share(copy, folder: project)
                if project { selected = .project(copy) } else { ProjectLibrary.remember(copy) }
                reload()
            } catch { self.error = error.localizedDescription }
        }
        Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([item]) }
        Divider()
        Button("Move to Trash…", role: .destructive) { isProject = project; trashTarget = item }
    }

    private func moveDesign(_ item: URL, into folder: URL) -> Bool {
        do {
            let openDocument = NSDocumentController.shared.document(for: item)
            let destination = try library.moveDesign(item, into: folder)
            guard destination != item else { return true }
            sync.moved(item, to: destination)
            DesignChatDocumentIdentity.moved(from: item, to: destination)
            if let openDocument, openDocument.fileURL != destination { openDocument.fileURL = destination }
            DocumentViewportStore.moved(from: item, to: destination)
            favorites.updatePaths(for: item, movedTo: destination)
            templates.updatePaths(for: item, movedTo: destination)
            ProjectLibrary.remember(destination)
            selected = .project(folder)
            query = ""
            reload()
            return true
        } catch {
            self.error = error.localizedDescription
            return false
        }
    }

    private func location(_ destination: LibraryLocation, symbol: String) -> some View {
        Button { selected = destination; query = "" } label: {
            VStack(alignment: .leading, spacing: 2) {
                Label(destination.title,systemImage:symbol).lineLimit(1)
                if let folder = destination.folder { SyncLabel(url: folder) }
            }.padding(7)
                .padding(.trailing, destination.folder == nil ? 0 : 28)
                .frame(maxWidth:.infinity,alignment:.leading)
                .background(selected == destination ? (theme.accent ?? Color.purple).opacity(0.16) : .clear,in:RoundedRectangle(cornerRadius:6))
                .contentShape(Rectangle())
        }.buttonStyle(.plain)
    }
    private func begin(_ mode: Creation) { name = ""; formError = nil; sheet = mode }
    private func reload() {
        do {
            folders = try library.folders()
            var urls: [URL]
            if let folder = selected.folder { urls = try library.files(in:folder) }
            else {
                urls = try folders.flatMap { try library.files(in:$0) }
                urls += (ProjectLibrary.recentFiles + NSDocumentController.shared.recentDocumentURLs + favorites.paths.union(templates.paths).map { URL(fileURLWithPath: $0) }).filter {
                    ProjectLibrary.supports($0) && FileManager.default.fileExists(atPath:$0.path)
                }
            }
            let unique = Set(urls.map(\.standardizedFileURL))
            let dates = Dictionary(uniqueKeysWithValues:unique.map { url in
                (url,(try? url.resourceValues(forKeys:[.contentModificationDateKey]).contentModificationDate) ?? .distantPast)
            })
            modified = dates
            files = unique.sorted { (dates[$0] ?? .distantPast) > (dates[$1] ?? .distantPast) }
        } catch { self.error = error.localizedDescription }
    }
    private func create(_ mode: Creation) {
        do {
            if mode == .rename, let actionItem {
                let url = try library.rename(actionItem, to: name, project: isProject)
                sync.moved(actionItem, to: url)
                if isProject { sharedRooms.movedProject(from: actionItem, to: url) }
                favorites.updatePaths(for: actionItem, movedTo: url)
                templates.updatePaths(for: actionItem, movedTo: url)
                if selected == .project(actionItem) { selected = .project(url) }
                if !isProject { ProjectLibrary.remember(url) }
            } else if mode == .project {
                let folder = try library.createProject(name)
                sync.share(folder, folder: true)
                selected = .project(folder)
            }
            else {
                let drafts = library.root.appending(path:"Drafts",directoryHint:.isDirectory)
                let folder = selected.folder ?? drafts
                if selected.folder == nil { try FileManager.default.createDirectory(at:folder,withIntermediateDirectories:true) }
                let url = try library.createDesign(name, in: folder, design: (selected.workspace ?? .design).newDocument())
                sync.share(url)
                open(url)
            }
            sheet = nil
            reload()
        } catch { formError = error.localizedDescription }
    }
    private func open(_ url: URL) {
        let file = url.standardizedFileURL.resolvingSymlinksInPath()
        if let existing = NSDocumentController.shared.document(for: file) {
            existing.showWindows()
            return
        }
        guard openingFiles.insert(file).inserted else { return }
        Task { @MainActor in
            defer { openingFiles.remove(file) }
            do { try await DocumentTabs.shared.open(file); reload() }
            catch { self.error = error.localizedDescription }
        }
    }
    private func activateCard(_ url: URL) {
        guard selected == .templates else { open(url); return }
        do {
            let source = NSDocumentController.shared.document(for: url) as? RoomDocument
            let copy = try library.makeDesign(fromTemplate: url, currentDesign: source?.design)
            sync.share(copy)
            open(copy)
        } catch { self.error = error.localizedDescription }
    }

    private func chooseTemplate() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = Design.readableContentTypes
        panel.directoryURL = library.root
        panel.prompt = "Add template"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        if !templates.contains(url) { templates.toggle(url) }
        query = ""
        reload()
    }

    private func openFile() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = Design.readableContentTypes + CanvasDocumentImport.contentTypes
        if panel.runModal() == .OK, let url = panel.url { open(url) }
    }
}

private struct ProjectThumbnail: View {
    @MainActor private static let cache: NSCache<NSString,NSImage> = {
        let cache = NSCache<NSString,NSImage>(); cache.totalCostLimit = 16*1024*1024; return cache
    }()
    let url: URL
    let modified: Date
    @State private var preview: NSImage?
    var body: some View {
        Rectangle()
            .fill(.quaternary)
            .aspectRatio(16.0 / 9.0, contentMode: .fit)
            .overlay {
                if let preview {
                    Image(nsImage: preview).resizable()
                } else {
                    Image(systemName: "square.dashed").font(.largeTitle).foregroundStyle(.secondary)
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: 9))
            .task(id: modified) {
                let key = (url.path + ":" + String(modified.timeIntervalSinceReferenceDate)) as NSString
                if let cached = Self.cache.object(forKey:key) { preview = cached; return }
                preview = nil
                guard let area = await PreviewReader.shared.area(url), !Task.isCancelled else { return }
                let w = 640, h = 360
                let scale = min(CGFloat(w - 40) / area.width, CGFloat(h - 40) / area.height)
                guard let cg = CGContext(data:nil,width:w,height:h,bitsPerComponent:8,bytesPerRow:0,
                    space:CGColorSpace(name:CGColorSpace.sRGB)!,bitmapInfo:CGImageAlphaInfo.premultipliedLast.rawValue) else { return }
                cg.setFillColor(NSColor(hex: area.background).cgColor)
                cg.fill(CGRect(x: 0, y: 0, width: w, height: h))
                NSGraphicsContext.saveGraphicsState()
                NSGraphicsContext.current = NSGraphicsContext(cgContext:cg,flipped:true)
                cg.translateBy(x: (CGFloat(w) - area.width * scale) / 2,
                               y: (CGFloat(h) + area.height * scale) / 2)
                cg.scaleBy(x: scale, y: -scale)
                BoardRenderer.draw(area)
                NSGraphicsContext.restoreGraphicsState()
                if let bitmap = cg.makeImage() {
                    let image = NSImage(cgImage:bitmap,size:NSSize(width:w,height:h))
                    Self.cache.setObject(image,forKey:key,cost:bitmap.bytesPerRow*h)
                    preview = image
                }
            }
    }
}
private actor PreviewReader {
    static let shared = PreviewReader()
    private struct PreviewColors: Decodable {
        struct Page: Decodable { let background: String }
        let boards: [Page]
    }

    private var workspaceCache: [URL: (Date, DesignWorkspace)] = [:]

    func workspaces(for dates: [URL: Date]) -> [URL: DesignWorkspace] {
        var kinds: [URL: DesignWorkspace] = [:]
        for (url, date) in dates {
            guard !Task.isCancelled else { break }
            if workspaceCache[url]?.0 != date {
                workspaceCache[url] = (date, ProjectLibrary.workspace(of: url))
            }
            kinds[url] = workspaceCache[url]?.1
        }
        return kinds
    }

    func area(_ url: URL) -> Artboard? {
        guard !Task.isCancelled, let size = try? url.resourceValues(forKeys:[.fileSizeKey]).fileSize,
              let data = try? Data(contentsOf: url, options: .mappedIfSafe) else { return nil }
        if size >= 8_000_000 {
            // Avoid decoding embedded media just to show its page's canvas color.
            guard let page = try? JSONDecoder().decode(PreviewColors.self, from: data).boards.first else { return nil }
            return Artboard(background: page.background)
        }
        guard let design = try? Design.decode(data), let page = design.boards.first else { return nil }
        if design.workspace == .slides, let cover = page.slides.first(where: \.visible) {
            return try? page.exportArea(selection: [cover.id])
        }
        return (try? page.exportArea(selection: [])) ?? Artboard(background: page.background)
    }
}
