import Foundation

// Presence is already relayed by existing servers. These messages never enter
// the document, history or journal. Older clients ignore the extra pointer field.
enum RoomTransferSignal: Codable {
    case ready
    case begin([RoomTransferPart])
    case applied(UUID)
    case preview(UUID, LiveEdits)
}

struct RoomTransferPart: Codable {
    struct Box: Codable {
        let page: UUID
        let rect: CGRect
        var valid: Bool {
            abs(rect.origin.x) < 1e10 && abs(rect.origin.y) < 1e10 &&
            rect.size.width > 0 && rect.size.width < 1e10 && rect.size.height > 0 && rect.size.height < 1e10
        }
    }
    let tag: UUID
    let boxes: [Box]
}

struct RoomTransfers {
    struct Key: Hashable { let author: String; let tag: UUID }
    var receiving: [Key: [RoomTransferPart.Box]] = [:]
    var waiting: [UUID: Set<String>] = [:]
    var capable = Set<String>()

    mutating func retain(_ ids: Set<String>) {
        capable.formIntersection(ids)
        receiving = receiving.filter { ids.contains($0.key.author) }
        for tag in waiting.keys {
            waiting[tag]?.formIntersection(ids)
            if waiting[tag]?.isEmpty == true { waiting[tag] = nil }
        }
    }

    mutating func begin(_ parts: [RoomTransferPart], from peer: String) -> Bool {
        guard !parts.isEmpty, parts.count <= 16, receiving.count + parts.count <= 128,
              parts.reduce(0, { $0 + $1.boxes.count }) <= 512,
              parts.allSatisfy({ receiving[Key(author: peer, tag: $0.tag)] == nil && $0.boxes.allSatisfy(\.valid) }) else { return false }
        for part in parts { receiving[Key(author: peer, tag: part.tag)] = part.boxes }
        return true
    }
}

extension LiveValue {
    var carriesMedia: Bool {
        switch self {
        case .bytes(let data): return !data.isEmpty
        case .object(let fields): return fields.values.contains { $0.carriesMedia }
        case .list(let values): return values.contains { $0.carriesMedia }
        default: return false
        }
    }
}

extension LiveEdits {
    // Only partition independent layer insertions. A frame, its masks and all
    // descendants travel together. Mixed edits stay one atomic transaction.
    func transferParts(in design: Design) -> [(RoomTransferPart, LiveEdits)] {
        var touched = [UUID: Set<UUID>]()
        var insertions = [UUID: Change]()
        var orders = [Change]()
        var pure = true
        var media = false
        var frames = 0
        for change in changes {
            let path = change.path
            let hasMedia = change.value?.carriesMedia == true
            media = media || hasMedia
            if path.count > 4 && !hasMedia { pure = false; continue }
            guard path.count >= 3, path[0] == .field("boards"), case let .item(pageID) = path[1],
                  let page = UUID(uuidString: pageID), path[2] == .field("layers") else { pure = false; continue }
            if path.count == 3, change.order != nil { orders.append(change); continue }
            guard path.count >= 4, case let .item(layerID) = path[3], let id = UUID(uuidString: layerID) else { pure = false; continue }
            if path.count == 4, case let .object(layer)? = change.value {
                if layer["kind"] == .string("frame") { frames += 1 }
                insertions[id] = change
                touched[page, default: []].insert(id)
            } else {
                pure = false
                if hasMedia { touched[page, default: []].insert(id) }
            }
        }
        guard media || frames > 1 || insertions.count >= 64 else { return [] }
        typealias Box = RoomTransferPart.Box
        var boxes = [Box]()
        var groups = [[Change]]()
        for board in design.boards {
            guard let ids = touched[board.id] else { continue }
            let scene = board.scene
            let roots = scene.roots(of: ids)
            var groupFor = [UUID: Int]()
            for item in scene.ordered where ids.contains(item.id) {
                if roots.contains(item.id) {
                    groupFor[item.id] = groups.count
                    groups.append([])
                    let box = Box(page: board.id, rect: item.visualRect.intersection(item.clip))
                    if item.visible && box.valid && boxes.count < 512 { boxes.append(box) }
                }
                if pure, let change = insertions[item.id],
                   let root = roots.contains(item.id) ? item.id : scene.ancestors(of: item.id).last(where: roots.contains),
                   let index = groupFor[root] { groups[index].append(change) }
            }
        }
        guard pure, touched.count == 1, groups.count > 1, groups.count == boxes.count,
              groups.reduce(0, { $0 + $1.count }) + orders.count == changes.count else {
            return [(RoomTransferPart(tag: UUID(), boxes: boxes), self)]
        }
        // Deliver the first page immediately. Bound the cost of validating
        // intermediate revisions for very large decks.
        var result = [(RoomTransferPart, LiveEdits)]()
        var start = 0
        while start < groups.count {
            let end = start == 0 ? 1 : min(start + (groups.count + 13) / 15, groups.count)
            var patch = LiveEdits(.null, .null)
            patch.changes = groups[start..<end].flatMap { $0 }
            if end == groups.count { patch.changes += orders }
            result.append((RoomTransferPart(tag: UUID(), boxes: Array(boxes[start..<end])), patch))
            start = end
        }
        return result
    }
}
