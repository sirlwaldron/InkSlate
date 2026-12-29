import SwiftUI
import CoreData
import os

fileprivate let mindMapLog = Logger(subsystem: "com.lucas.InkSlateNew", category: "MindMaps")

// MARK: - Mind Map Constants & Helpers

private enum MindMapLimits {
    static let maxDepth = 10
    static let maxChildren = 20
    static let innerRingCapacity = 8
    static let outerRingCapacity = 12
    static let overflowRingCapacity = 16
    static let maxTreeTraversalDepth = 50
    static let maxVisualTreeIndentDepth = 6
    static let minZoomScale: CGFloat = 0.5
    static let maxZoomScale: CGFloat = 2.2
}

private enum MindMapHelpers {
    static func isLive(_ object: NSManagedObject?) -> Bool {
        guard let object else { return false }
        return !object.isDeleted && object.managedObjectContext != nil
    }

    static func changeAffectsMindMaps(_ notification: Notification) -> Bool {
        let keys = [
            NSInsertedObjectsKey,
            NSUpdatedObjectsKey,
            NSDeletedObjectsKey,
            NSRefreshedObjectsKey,
            NSInvalidatedObjectsKey
        ]
        for key in keys {
            guard let objects = notification.userInfo?[key] as? Set<NSManagedObject> else { continue }
            if objects.contains(where: { $0 is MindMap || $0 is MindMapNode }) {
                return true
            }
        }
        return notification.userInfo?[NSInvalidatedAllObjectsKey] != nil
    }

    static func displayTitle(of node: MindMapNode) -> String {
        guard isLive(node) else { return "Untitled" }
        let trimmed = (node.title ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? "Untitled" : trimmed
    }

    static func displayTitle(of mindMap: MindMap) -> String {
        guard isLive(mindMap) else { return "Untitled Mind Map" }
        let trimmed = (mindMap.title ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? "Untitled Mind Map" : trimmed
    }

    static func hasNonEmptyNotes(_ node: MindMapNode) -> Bool {
        guard isLive(node) else { return false }
        return !(node.notes ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    static func isDefaultRootTitle(_ rawTitle: String?) -> Bool {
        let trimmed = (rawTitle ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty || trimmed == "Main Node"
    }

    /// Returns all live root nodes (`parent == nil` or parent deleted) deterministically sorted
    /// to match `MindMap.primaryRootNode` (oldest `createdDate`, then UUID, then `objectID`).
    static func allRootNodes(of mindMap: MindMap) -> [MindMapNode] {
        guard isLive(mindMap) else { return [] }
        let all = (mindMap.rootNodes?.allObjects as? [MindMapNode]) ?? []
        let roots = all.filter { node in
            isLive(node) && (node.parent == nil || !isLive(node.parent))
        }
        return roots.sorted { lhs, rhs in
            let lhsDate = lhs.createdDate ?? .distantFuture
            let rhsDate = rhs.createdDate ?? .distantFuture
            if lhsDate != rhsDate {
                return lhsDate < rhsDate
            }
            let lhsID = lhs.id?.uuidString ?? ""
            let rhsID = rhs.id?.uuidString ?? ""
            if lhsID != rhsID {
                return lhsID < rhsID
            }
            return lhs.objectID.uriRepresentation().absoluteString < rhs.objectID.uriRepresentation().absoluteString
        }
    }

    static func primaryRootNode(of mindMap: MindMap) -> MindMapNode? {
        allRootNodes(of: mindMap).first
    }

    static func liveChildren(of node: MindMapNode?) -> [MindMapNode] {
        guard let node, isLive(node) else { return [] }
        return ((node.children?.allObjects as? [MindMapNode]) ?? []).filter { isLive($0) }
    }

    static func sortedChildren(of node: MindMapNode?) -> [MindMapNode] {
        sortNodesDeterministically(liveChildren(of: node))
    }

    static func sortNodesDeterministically(_ nodes: [MindMapNode]) -> [MindMapNode] {
        nodes.sorted { lhs, rhs in
            let lhsDate = lhs.createdDate ?? .distantPast
            let rhsDate = rhs.createdDate ?? .distantPast
            if lhsDate != rhsDate {
                return lhsDate < rhsDate
            }
            let lhsTitle = (lhs.title ?? "").localizedLowercase
            let rhsTitle = (rhs.title ?? "").localizedLowercase
            if lhsTitle != rhsTitle {
                return lhsTitle < rhsTitle
            }
            let lhsKey = lhs.id?.uuidString ?? lhs.objectID.uriRepresentation().absoluteString
            let rhsKey = rhs.id?.uuidString ?? rhs.objectID.uriRepresentation().absoluteString
            if lhsKey != rhsKey {
                return lhsKey < rhsKey
            }
            return lhs.objectID.uriRepresentation().absoluteString < rhs.objectID.uriRepresentation().absoluteString
        }
    }

    static func nodeDepth(_ node: MindMapNode) -> Int {
        guard isLive(node) else { return 0 }
        var depth = 0
        var visited: Set<NSManagedObjectID> = [node.objectID]
        var current = node.parent
        while let parent = current, isLive(parent) {
            guard visited.insert(parent.objectID).inserted else { break }
            depth += 1
            current = parent.parent
        }
        return depth
    }

    static func pathFromRoot(to node: MindMapNode) -> [MindMapNode] {
        guard isLive(node) else { return [] }
        var stack: [MindMapNode] = []
        var visited = Set<NSManagedObjectID>()
        var current: MindMapNode? = node
        while let candidate = current, isLive(candidate) {
            guard visited.insert(candidate.objectID).inserted else { break }
            stack.append(candidate)
            current = candidate.parent
        }
        return stack.reversed()
    }

    static func ancestorPathString(for node: MindMapNode, in mindMap: MindMap) -> String {
        let path = pathFromRoot(to: node)
        let ancestors = path.dropLast()
        guard !ancestors.isEmpty else {
            return "Root topic"
        }
        let labels = ancestors.enumerated().map { index, ancestor -> String in
            if index == 0, ancestor.parent == nil, isDefaultRootTitle(ancestor.title) {
                return displayTitle(of: mindMap)
            }
            return displayTitle(of: ancestor)
        }
        return labels.joined(separator: " › ")
    }

    static func totalDescendantCount(of node: MindMapNode) -> Int {
        guard isLive(node) else { return 0 }
        var visited: Set<NSManagedObjectID> = [node.objectID]
        var stack = liveChildren(of: node)
        var count = 0
        while let current = stack.popLast() {
            guard visited.insert(current.objectID).inserted else { continue }
            count += 1
            stack.append(contentsOf: liveChildren(of: current))
        }
        return count
    }

    static func isDescendant(_ candidate: MindMapNode, of ancestor: MindMapNode) -> Bool {
        guard isLive(candidate), isLive(ancestor) else { return false }
        var visited = Set<NSManagedObjectID>()
        var current: MindMapNode? = candidate
        while let node = current, isLive(node) {
            if node.objectID == ancestor.objectID {
                return true
            }
            guard visited.insert(node.objectID).inserted else { break }
            current = node.parent
        }
        return false
    }

    static func addChildLimitMessage(for node: MindMapNode?) -> String? {
        guard let node, isLive(node) else { return "Topic is no longer available." }
        if nodeDepth(node) >= MindMapLimits.maxDepth {
            return "Maximum depth (\(MindMapLimits.maxDepth) levels) reached."
        }
        if liveChildren(of: node).count >= MindMapLimits.maxChildren {
            return "Maximum \(MindMapLimits.maxChildren) subtopics reached for this topic."
        }
        return nil
    }

    static func canAddChild(to node: MindMapNode?) -> Bool {
        addChildLimitMessage(for: node) == nil
    }
}

// MARK: - Snapshot Undo Support (CloudKit-Safe)

private final class MindMapUndoProxy: ObservableObject {}

private struct NodeSnapshot {
    let title: String
    let notes: String?
    let ring: Int16
    let createdDate: Date
    let modifiedDate: Date
    let children: [NodeSnapshot]

    var displayTitle: String {
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? "Untitled" : trimmed
    }

    static func capture(from node: MindMapNode, visited: inout Set<NSManagedObjectID>) -> NodeSnapshot {
        visited.insert(node.objectID)
        let childSnapshots = MindMapHelpers.sortedChildren(of: node)
            .filter { !visited.contains($0.objectID) }
            .map { capture(from: $0, visited: &visited) }
        return NodeSnapshot(
            title: node.title ?? "Untitled",
            notes: node.notes,
            ring: node.ring,
            createdDate: node.createdDate ?? Date(),
            modifiedDate: node.modifiedDate ?? Date(),
            children: childSnapshots
        )
    }

    @discardableResult
    func restore(into context: NSManagedObjectContext, mindMap: MindMap, parent: MindMapNode?) -> MindMapNode {
        let node = MindMapNode(context: context)
        node.id = UUID()
        node.title = title
        node.notes = notes
        node.ring = ring
        node.createdDate = createdDate
        node.modifiedDate = modifiedDate
        node.mindMap = mindMap
        node.parent = parent
        for child in children {
            child.restore(into: context, mindMap: mindMap, parent: node)
        }
        return node
    }
}

private struct MindMapSnapshot {
    let title: String
    let color: String?
    let entityDescription: String?
    let createdDate: Date
    let modifiedDate: Date
    let rootNodes: [NodeSnapshot]

    var displayTitle: String {
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? "Untitled Mind Map" : trimmed
    }

    static func capture(from mindMap: MindMap) -> MindMapSnapshot {
        var visited = Set<NSManagedObjectID>()
        let roots = MindMapHelpers.allRootNodes(of: mindMap).map { root in
            NodeSnapshot.capture(from: root, visited: &visited)
        }
        return MindMapSnapshot(
            title: mindMap.title ?? "Untitled Mind Map",
            color: mindMap.color,
            entityDescription: mindMap.entityDescription,
            createdDate: mindMap.createdDate ?? Date(),
            modifiedDate: mindMap.modifiedDate ?? Date(),
            rootNodes: roots
        )
    }

    @discardableResult
    func restore(into context: NSManagedObjectContext) -> MindMap {
        let restored = MindMap(context: context)
        restored.id = UUID()
        restored.title = title
        restored.color = color
        restored.entityDescription = entityDescription
        restored.createdDate = createdDate
        restored.modifiedDate = Date()

        if rootNodes.isEmpty {
            let root = MindMapNode(context: context)
            root.id = UUID()
            root.title = "Main Node"
            root.ring = 0
            root.mindMap = restored
            root.createdDate = createdDate
            root.modifiedDate = Date()
        } else {
            for root in rootNodes {
                root.restore(into: context, mindMap: restored, parent: nil)
            }
        }
        return restored
    }
}

private struct DeletedNodeUndoState {
    let snapshot: NodeSnapshot
    let parentObjectID: NSManagedObjectID?
}

// MARK: - Sheet & Alert Presentation Models

private struct IdentifiedMindMapNode: Identifiable {
    let id: NSManagedObjectID
    let node: MindMapNode

    init(_ node: MindMapNode) {
        self.id = node.objectID
        self.node = node
    }
}

private struct NodeEditRequest: Identifiable {
    enum Mode {
        case edit(MindMapNode)
        case create(parent: MindMapNode, mindMap: MindMap)
    }

    let id = UUID()
    let mode: Mode
    let focusTitleOnAppear: Bool
}

private struct NodeDeletePrompt: Identifiable {
    let id = UUID()
    let node: MindMapNode
    let title: String
    let descendantCount: Int
    let hasNotes: Bool

    var alertMessage: String {
        if descendantCount > 0 && hasNotes {
            let topicWord = descendantCount == 1 ? "topic" : "topics"
            return "\"\(title)\" has notes and \(descendantCount) nested \(topicWord). Deleting it will remove the entire branch."
        } else if descendantCount > 0 {
            let topicWord = descendantCount == 1 ? "topic" : "topics"
            return "\"\(title)\" has \(descendantCount) nested \(topicWord). Deleting it will remove the entire branch."
        } else {
            return "\"\(title)\" contains notes. Are you sure you want to delete it?"
        }
    }
}

private struct MindMapDeletePrompt: Identifiable {
    let id = UUID()
    let mindMap: MindMap
    let title: String
    let topicCount: Int

    var alertMessage: String {
        let topicWord = topicCount == 1 ? "topic" : "topics"
        return "Delete \"\(title)\" and its \(topicCount) \(topicWord)?"
    }
}

// MARK: - Dynamic Orbital Layout

private struct OrbitalNodePlacement: Identifiable {
    let id: NSManagedObjectID
    let node: MindMapNode
    let ringIndex: Int
    let position: CGPoint
    let childCount: Int
    let hasNotes: Bool
}

private struct OrbitalLayout {
    let center: CGPoint
    let ringRadii: [CGFloat]
    let placements: [OrbitalNodePlacement]
    let positionByID: [NSManagedObjectID: CGPoint]
    let maxRadius: CGFloat

    static func radius(forRing ringIndex: Int) -> CGFloat {
        switch ringIndex {
        case 0: return 126
        case 1: return 222
        default: return 222 + CGFloat(ringIndex - 1) * 96
        }
    }

    static func build(children: [MindMapNode], in size: CGSize) -> OrbitalLayout {
        let center = CGPoint(x: size.width / 2, y: size.height / 2)
        guard !children.isEmpty else {
            return OrbitalLayout(
                center: center,
                ringRadii: [],
                placements: [],
                positionByID: [:],
                maxRadius: 0
            )
        }

        // Partition deterministically by sorted index so deletions compact inner rings
        // and multi-device CloudKit merges never collide on a single ring.
        var rings: [[MindMapNode]] = []
        var cursor = 0
        var ringIdx = 0
        while cursor < children.count {
            let capacity: Int
            switch ringIdx {
            case 0: capacity = MindMapLimits.innerRingCapacity
            case 1: capacity = MindMapLimits.outerRingCapacity
            default: capacity = MindMapLimits.overflowRingCapacity
            }
            let end = min(cursor + capacity, children.count)
            rings.append(Array(children[cursor..<end]))
            cursor = end
            ringIdx += 1
        }

        var placements: [OrbitalNodePlacement] = []
        placements.reserveCapacity(children.count)
        var positionByID: [NSManagedObjectID: CGPoint] = [:]
        positionByID.reserveCapacity(children.count)
        var ringRadii: [CGFloat] = []
        ringRadii.reserveCapacity(rings.count)

        for (ringIndex, nodesInRing) in rings.enumerated() {
            let r = radius(forRing: ringIndex)
            ringRadii.append(r)

            let count = max(nodesInRing.count, 1)
            let angleStep = (2 * Double.pi) / Double(count)
            let stagger = (ringIndex % 2 == 1) ? (angleStep / 2.0) : 0.0
            let startAngle = -Double.pi / 2.0 + stagger

            for (indexInRing, node) in nodesInRing.enumerated() {
                let angle = startAngle + Double(indexInRing) * angleStep
                let point = CGPoint(
                    x: center.x + CGFloat(cos(angle)) * r,
                    y: center.y + CGFloat(sin(angle)) * r
                )
                let placement = OrbitalNodePlacement(
                    id: node.objectID,
                    node: node,
                    ringIndex: ringIndex,
                    position: point,
                    childCount: MindMapHelpers.liveChildren(of: node).count,
                    hasNotes: MindMapHelpers.hasNonEmptyNotes(node)
                )
                placements.append(placement)
                positionByID[node.objectID] = point
            }
        }

        return OrbitalLayout(
            center: center,
            ringRadii: ringRadii,
            placements: placements,
            positionByID: positionByID,
            maxRadius: ringRadii.last ?? 0
        )
    }

    func fitScale(for viewportSize: CGSize) -> CGFloat {
        let minSide = min(viewportSize.width, viewportSize.height)
        guard minSide > 0 else { return 1.0 }
        let childHalfSize: CGFloat = 34
        let edgePadding: CGFloat = 28
        let requiredHalfExtent: CGFloat = maxRadius > 0
            ? (maxRadius + childHalfSize + edgePadding)
            : 80
        let rawFit = (minSide * 0.5) / max(requiredHalfExtent, 1)
        return min(1.0, max(0.45, rawFit))
    }
}

private struct OrbitalAnimationKey: Equatable {
    let centerID: NSManagedObjectID
    let childIDs: [NSManagedObjectID]
}

// MARK: - Mind Map List View

struct MindMapListView: View {
    @Environment(\.managedObjectContext) private var viewContext
    @Environment(\.undoManager) private var undoManager

    @FetchRequest(
        sortDescriptors: [NSSortDescriptor(keyPath: \MindMap.modifiedDate, ascending: false)]
    ) private var mindMaps: FetchedResults<MindMap>

    @StateObject private var undoProxy = MindMapUndoProxy()

    @State private var showingRenameAlert = false
    @State private var editingMindMap: MindMap?
    @State private var newMindMapName = ""
    @State private var searchText = ""
    @State private var topicCountsByMapID: [NSManagedObjectID: Int] = [:]
    @State private var deletePrompt: MindMapDeletePrompt?
    @State private var pendingUndoMap: MindMapSnapshot?
    @State private var undoGeneration: Int = 0

    var body: some View {
        // Own stack so detail pushes don't stick on ContentView's outer NavigationStack.
        NavigationStack {
            ZStack(alignment: .bottom) {
                List {
                    if filteredMindMaps.isEmpty {
                        mindMapsEmptyState
                    } else {
                        Section {
                            ForEach(filteredMindMaps, id: \.objectID) { mindMap in
                                let count = topicCountsByMapID[mindMap.objectID] ?? 0
                                NavigationLink(destination: MindMapDetailView(mindMap: mindMap)) {
                                    MindMapRow(mindMap: mindMap, topicCount: count)
                                }
                                .listRowSeparator(.hidden)
                                .listRowInsets(EdgeInsets(top: 8, leading: 16, bottom: 8, trailing: 16))
                                .listRowBackground(Color.clear)
                                .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                                    Button("Delete", role: .destructive) {
                                        requestDeleteMindMap(mindMap)
                                    }

                                    Button("Rename") {
                                        beginRename(mindMap)
                                    }
                                    .tint(DesignSystem.Colors.accent)
                                }
                                .contextMenu {
                                    Button {
                                        beginRename(mindMap)
                                    } label: {
                                        Label("Rename", systemImage: "pencil")
                                    }
                                    Button(role: .destructive) {
                                        requestDeleteMindMap(mindMap)
                                    } label: {
                                        Label("Delete", systemImage: "trash")
                                    }
                                }
                            }
                        } header: {
                            VStack(alignment: .leading, spacing: 6) {
                                Text("Mind Maps")
                                    .font(DesignSystem.Typography.title1)
                                    .foregroundColor(DesignSystem.Colors.textPrimary)
                                    .textCase(nil)

                                #if os(macOS)
                                Text("Click to open. Right-click or Control-click nodes to view, edit, add subtopics, or delete.")
                                    .font(DesignSystem.Typography.callout)
                                    .foregroundColor(DesignSystem.Colors.textSecondary)
                                    .textCase(nil)
                                #else
                                Text("Tap to open. Long-press nodes inside a map to view, edit, add subtopics, or delete.")
                                    .font(DesignSystem.Typography.callout)
                                    .foregroundColor(DesignSystem.Colors.textSecondary)
                                    .textCase(nil)
                                #endif
                            }
                            .padding(.top, 6)
                        }
                    }
                }
                .listStyle(.plain)
                .scrollContentBackground(.hidden)
                .background(DesignSystem.Colors.background.ignoresSafeArea())

                if let undoMap = pendingUndoMap {
                    UndoBannerView(
                        message: "Deleted \"\(undoMap.displayTitle)\"",
                        onUndo: restoreDeletedMindMap,
                        onDismiss: { pendingUndoMap = nil }
                    )
                    .padding(.horizontal, 16)
                    .padding(.bottom, 16)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
                }
            }
            .animation(.easeInOut(duration: 0.2), value: pendingUndoMap != nil)
            .navigationTitle("Mind Maps")
            .inkSlateSearchable(text: $searchText, prompt: "Search mind maps", drawerDisplayMode: .automatic)
            .toolbar {
                ToolbarItem(placement: .primaryAction) {
                    Button(action: createNewMindMap) {
                        Image(systemName: "plus")
                            .foregroundColor(DesignSystem.Colors.textPrimary)
                    }
                    .accessibilityLabel("New mind map")
                    .help("Create a new mind map")
                }
            }
            .alert("Rename Mind Map", isPresented: $showingRenameAlert) {
                TextField("Mind map name", text: $newMindMapName)
                Button("Cancel", role: .cancel) {
                    editingMindMap = nil
                }
                Button("Save") {
                    commitRename()
                }
                .disabled(newMindMapName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
            .alert(
                "Delete Mind Map?",
                isPresented: Binding(
                    get: { deletePrompt != nil },
                    set: { isPresented in
                        if !isPresented { deletePrompt = nil }
                    }
                ),
                presenting: deletePrompt
            ) { prompt in
                Button("Cancel", role: .cancel) {
                    deletePrompt = nil
                }
                Button("Delete", role: .destructive) {
                    deleteMindMap(prompt.mindMap)
                    deletePrompt = nil
                }
            } message: { prompt in
                Text(prompt.alertMessage)
            }
            .onAppear {
                refreshTopicCounts()
            }
            .onReceive(
                NotificationCenter.default.publisher(
                    for: .NSManagedObjectContextObjectsDidChange,
                    object: viewContext
                )
            ) { notification in
                guard MindMapHelpers.changeAffectsMindMaps(notification) else { return }
                pruneDeletedListState()
                if !viewContext.hasChanges {
                    refreshTopicCounts()
                }
            }
            .onReceive(
                NotificationCenter.default.publisher(
                    for: .NSManagedObjectContextDidSave,
                    object: viewContext
                )
            ) { notification in
                guard MindMapHelpers.changeAffectsMindMaps(notification) else { return }
                pruneDeletedListState()
                refreshTopicCounts()
            }
            .onReceive(NotificationCenter.default.publisher(for: .cloudKitDataRefreshed)) { _ in
                pruneDeletedListState()
                refreshTopicCounts()
            }
        }
    }

    private var filteredMindMaps: [MindMap] {
        let liveMaps = mindMaps.filter { MindMapHelpers.isLive($0) }
        let trimmed = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return liveMaps }
        return liveMaps.filter { mindMap in
            (mindMap.title ?? "").localizedCaseInsensitiveContains(trimmed)
        }
    }

    @ViewBuilder
    private var mindMapsEmptyState: some View {
        let isSearching = !searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        VStack(spacing: 14) {
            Image(systemName: "brain.head.profile")
                .font(.system(size: 42, weight: .light))
                .foregroundColor(DesignSystem.Colors.textTertiary)
                .padding(.bottom, 2)

            Text(isSearching ? "No results" : "No mind maps yet")
                .font(DesignSystem.Typography.title2)
                .foregroundColor(DesignSystem.Colors.textPrimary)
                .multilineTextAlignment(.center)

            Text(isSearching
                 ? "Try a different name."
                 : "Create your first mind map to start capturing ideas.")
                .font(DesignSystem.Typography.body)
                .foregroundColor(DesignSystem.Colors.textSecondary)
                .multilineTextAlignment(.center)

            if !isSearching {
                Button {
                    createNewMindMap()
                } label: {
                    Text("Create mind map")
                }
                .minimalistButton(variant: .primary, size: .large)
                .padding(.top, 4)
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 40)
        .listRowSeparator(.hidden)
        .listRowInsets(EdgeInsets(top: 0, leading: 24, bottom: 0, trailing: 24))
        .listRowBackground(Color.clear)
    }

    private func beginRename(_ mindMap: MindMap) {
        guard MindMapHelpers.isLive(mindMap) else { return }
        editingMindMap = mindMap
        newMindMapName = mindMap.title ?? ""
        showingRenameAlert = true
    }

    private func commitRename() {
        defer { editingMindMap = nil }
        guard let mindMap = editingMindMap, MindMapHelpers.isLive(mindMap) else { return }
        let trimmed = newMindMapName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        mindMap.title = trimmed
        mindMap.modifiedDate = Date()
        viewContext.inkSlateSave(module: "Mind Maps")
    }

    private func requestDeleteMindMap(_ mindMap: MindMap) {
        guard MindMapHelpers.isLive(mindMap) else { return }
        let count = topicCountsByMapID[mindMap.objectID] ?? mindMap.nodeCount
        deletePrompt = MindMapDeletePrompt(
            mindMap: mindMap,
            title: MindMapHelpers.displayTitle(of: mindMap),
            topicCount: count
        )
    }

    private func deleteMindMap(_ mindMap: MindMap) {
        guard MindMapHelpers.isLive(mindMap) else { return }
        let snapshot = MindMapSnapshot.capture(from: mindMap)

        if editingMindMap?.objectID == mindMap.objectID {
            editingMindMap = nil
            showingRenameAlert = false
        }

        viewContext.delete(mindMap)
        viewContext.inkSlateSave(module: "Mind Maps")
        refreshTopicCounts()

        presentUndoMapBanner(snapshot)
    }

    private func presentUndoMapBanner(_ snapshot: MindMapSnapshot) {
        pendingUndoMap = snapshot
        undoGeneration &+= 1
        let generation = undoGeneration

        undoManager?.registerUndo(withTarget: undoProxy) { _ in
            Task { @MainActor in
                restoreDeletedMindMap()
            }
        }
        undoManager?.setActionName("Delete Mind Map")

        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 6_000_000_000)
            if undoGeneration == generation {
                pendingUndoMap = nil
            }
        }
    }

    @MainActor
    private func restoreDeletedMindMap() {
        guard let snapshot = pendingUndoMap else { return }
        pendingUndoMap = nil
        snapshot.restore(into: viewContext)
        viewContext.inkSlateSave(module: "Mind Maps")
        refreshTopicCounts()
    }

    private func pruneDeletedListState() {
        if let editing = editingMindMap, !MindMapHelpers.isLive(editing) {
            editingMindMap = nil
            showingRenameAlert = false
        }
        if let prompt = deletePrompt, !MindMapHelpers.isLive(prompt.mindMap) {
            deletePrompt = nil
        }
    }

    /// Creates the `MindMap` and its initial `"Main Node"` root atomically in a single Core Data
    /// transaction so two devices syncing over CloudKit never race to create duplicate roots.
    private func createNewMindMap() {
        let now = Date()
        let newMindMap = MindMap(context: viewContext)
        newMindMap.id = UUID()
        newMindMap.title = "Untitled Mind Map"
        newMindMap.createdDate = now
        newMindMap.modifiedDate = now

        let rootNode = MindMapNode(context: viewContext)
        rootNode.id = UUID()
        rootNode.title = "Main Node"
        rootNode.ring = 0
        rootNode.mindMap = newMindMap
        rootNode.createdDate = now
        rootNode.modifiedDate = now

        viewContext.inkSlateSave(module: "Mind Maps")
        refreshTopicCounts()
    }

    /// Single grouped Core Data aggregate query computing topic counts for all mind maps at once,
    /// avoiding repeated full-graph BFS traversals in `MindMapRow`.
    private func refreshTopicCounts() {
        let request = NSFetchRequest<NSDictionary>(entityName: "MindMapNode")
        request.resultType = .dictionaryResultType
        request.includesPendingChanges = false
        request.predicate = NSPredicate(format: "mindMap != nil")

        let countDescription = NSExpressionDescription()
        countDescription.name = "nodeCount"
        countDescription.expression = NSExpression(
            forFunction: "count:",
            arguments: [NSExpression(forKeyPath: "mindMap")]
        )
        countDescription.expressionResultType = .integer64AttributeType

        request.propertiesToGroupBy = ["mindMap"]
        request.propertiesToFetch = ["mindMap", countDescription]

        do {
            let results = try viewContext.fetch(request)
            var counts: [NSManagedObjectID: Int] = [:]
            counts.reserveCapacity(results.count)
            for row in results {
                if let mapObjectID = row["mindMap"] as? NSManagedObjectID,
                   let countNumber = row["nodeCount"] as? NSNumber {
                    counts[mapObjectID] = countNumber.intValue
                }
            }
            topicCountsByMapID = counts
        } catch {
            mindMapLog.error("Failed to fetch mind map topic counts: \(error.localizedDescription, privacy: .public)")
        }
    }
}

private struct MindMapRow: View {
    @ObservedObject var mindMap: MindMap
    let topicCount: Int

    private static let relativeDateFormatter: RelativeDateTimeFormatter = {
        let formatter = RelativeDateTimeFormatter()
        formatter.unitsStyle = .short
        return formatter
    }()

    private var title: String {
        MindMapHelpers.displayTitle(of: mindMap)
    }

    private var subtitle: String {
        let topics = "\(topicCount) " + (topicCount == 1 ? "topic" : "topics")
        guard let date = mindMap.modifiedDate else { return topics }
        return "\(topics) • edited \(Self.relativeDateFormatter.localizedString(for: date, relativeTo: Date()))"
    }

    var body: some View {
        if MindMapHelpers.isLive(mindMap) {
            HStack(spacing: 12) {
                ZStack {
                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                        .fill(DesignSystem.Colors.backgroundSecondary)
                        .overlay(
                            RoundedRectangle(cornerRadius: 14, style: .continuous)
                                .strokeBorder(DesignSystem.Colors.borderLight, lineWidth: 0.75)
                        )
                    Image(systemName: "brain.head.profile")
                        .font(.system(size: 18, weight: .semibold))
                        .foregroundColor(DesignSystem.Colors.accent)
                }
                .frame(width: 44, height: 44)
                .accessibilityHidden(true)

                VStack(alignment: .leading, spacing: 4) {
                    Text(title)
                        .font(DesignSystem.Typography.headline)
                        .foregroundColor(DesignSystem.Colors.textPrimary)
                        .lineLimit(1)

                    Text(subtitle)
                        .font(DesignSystem.Typography.callout)
                        .foregroundColor(DesignSystem.Colors.textSecondary)
                        .lineLimit(1)
                }

                Spacer(minLength: 8)

                Text("\(topicCount)")
                    .font(DesignSystem.Typography.callout.monospacedDigit())
                    .foregroundColor(DesignSystem.Colors.textSecondary)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(DesignSystem.Colors.backgroundSecondary)
                    .clipShape(Capsule())
                    .accessibilityHidden(true)
            }
            .padding(14)
            .background(DesignSystem.Colors.surface)
            .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .strokeBorder(DesignSystem.Colors.borderLight, lineWidth: 0.75)
            )
            .shadow(color: DesignSystem.Shadows.small, radius: 3, x: 0, y: 1)
            .contentShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
            .accessibilityElement(children: .combine)
            .accessibilityLabel("\(title), \(subtitle)")
        }
    }
}

// MARK: - Mind Map Detail View

struct MindMapDetailView: View {
    @ObservedObject var mindMap: MindMap
    @Environment(\.managedObjectContext) private var viewContext
    @Environment(\.dismiss) private var dismiss
    @Environment(\.undoManager) private var undoManager
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @StateObject private var undoProxy = MindMapUndoProxy()

    @State private var currentNode: MindMapNode?
    @State private var navigationStack: [MindMapNode] = []
    @State private var selectedNodeForAction: MindMapNode?

    @State private var editRequest: NodeEditRequest?
    @State private var viewingNode: IdentifiedMindMapNode?
    @State private var deletePrompt: NodeDeletePrompt?

    @State private var showingBreadcrumbs = true
    @State private var showingSearch = false
    @State private var layoutStyle: MindMapLayoutStyle = .orbital

    @State private var userScale: CGFloat = 1.0
    @GestureState private var pinchScale: CGFloat = 1.0
    @State private var panOffset: CGSize = .zero
    @GestureState private var dragOffset: CGSize = .zero

    @State private var limitBannerMessage: String?
    @State private var limitBannerGeneration: Int = 0

    @State private var pendingUndoNode: DeletedNodeUndoState?
    @State private var undoGeneration: Int = 0

    @State private var contextRevision: Int = 0
    @State private var isReconcilingRoots = false

    init(mindMap: MindMap) {
        self._mindMap = ObservedObject(wrappedValue: mindMap)
        self._currentNode = State(initialValue: nil)
    }

    private enum MindMapLayoutStyle: String, CaseIterable {
        case orbital
        case tree

        var displayName: String {
            switch self {
            case .orbital: return "Orbital"
            case .tree: return "Tree"
            }
        }

        var iconName: String {
            switch self {
            case .orbital: return "circle.hexagongrid"
            case .tree: return "list.bullet.indent"
            }
        }
    }

    var body: some View {
        Group {
            if MindMapHelpers.isLive(mindMap) {
                VStack(spacing: 0) {
                    breadcrumbView
                    mindMapContentView
                }
                .background(DesignSystem.Colors.background.ignoresSafeArea())
                .navigationTitle(MindMapHelpers.displayTitle(of: mindMap))
                .inlineNavigationTitle()
                .toolbar {
                    if layoutStyle == .orbital && !navigationStack.isEmpty && !showingBreadcrumbs {
                        ToolbarItem(placement: .primaryAction) {
                            Button(action: navigateBack) {
                                Label("Up", systemImage: "chevron.up")
                                    .foregroundColor(DesignSystem.Colors.textPrimary)
                            }
                            .accessibilityLabel("Go up one level")
                            .help("Go up to parent topic")
                        }
                    }

                    if layoutStyle == .orbital && !navigationStack.isEmpty {
                        ToolbarItem(placement: .primaryAction) {
                            Button {
                                withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.2)) {
                                    showingBreadcrumbs.toggle()
                                }
                            } label: {
                                Image(systemName: showingBreadcrumbs ? "signpost.right.fill" : "signpost.right")
                                    .foregroundColor(
                                        showingBreadcrumbs
                                            ? DesignSystem.Colors.accent
                                            : DesignSystem.Colors.textSecondary
                                    )
                            }
                            .accessibilityLabel(showingBreadcrumbs ? "Hide breadcrumb path" : "Show breadcrumb path")
                            .help(showingBreadcrumbs ? "Hide breadcrumb path" : "Show breadcrumb path")
                        }
                    }

                    if layoutStyle == .orbital {
                        ToolbarItem(placement: .primaryAction) {
                            Button(action: resetCanvasTransform) {
                                Image(systemName: "viewfinder")
                                    .foregroundColor(
                                        isCanvasTransformed
                                            ? DesignSystem.Colors.accent
                                            : DesignSystem.Colors.textPrimary
                                    )
                            }
                            .accessibilityLabel("Reset and fit view")
                            .help("Reset zoom and center view")
                        }
                    }

                    ToolbarItem(placement: .primaryAction) {
                        Button {
                            selectedNodeForAction = nil
                            showingSearch = true
                        } label: {
                            Image(systemName: "magnifyingglass")
                                .foregroundColor(DesignSystem.Colors.textPrimary)
                        }
                        .accessibilityLabel("Search topics")
                        .help("Search topics in this mind map")
                    }

                    ToolbarItem(placement: .primaryAction) {
                        Menu {
                            Picker("Layout", selection: $layoutStyle) {
                                ForEach(MindMapLayoutStyle.allCases, id: \.rawValue) { style in
                                    Label(style.displayName, systemImage: style.iconName).tag(style)
                                }
                            }

                            if layoutStyle == .orbital {
                                Divider()
                                Button {
                                    adjustZoom(by: 1.25)
                                } label: {
                                    Label("Zoom In", systemImage: "plus.magnifyingglass")
                                }
                                Button {
                                    adjustZoom(by: 0.8)
                                } label: {
                                    Label("Zoom Out", systemImage: "minus.magnifyingglass")
                                }
                                Button {
                                    resetCanvasTransform()
                                } label: {
                                    Label("Fit to Screen", systemImage: "viewfinder")
                                }
                            }
                        } label: {
                            Image(systemName: layoutStyle.iconName)
                                .foregroundColor(DesignSystem.Colors.textPrimary)
                        }
                        .accessibilityLabel("View and layout options")
                        .help("Switch between Orbital and Tree layouts")
                    }
                }
                .onChange(of: layoutStyle) { _, newStyle in
                    selectedNodeForAction = nil
                    if newStyle == .orbital {
                        resetCanvasTransform(animated: false)
                    }
                }
                .inkSlateSheet(isPresented: $showingSearch) {
                    MindMapSearchView(
                        mindMap: mindMap,
                        onSelectNode: { node in
                            showingSearch = false
                            layoutStyle = .orbital
                            navigateToAnyNode(node)
                        }
                    )
                }
                .inkSlateSheet(item: $editRequest, onDismiss: {
                    selectedNodeForAction = nil
                    contextRevision &+= 1
                }) { request in
                    switch request.mode {
                    case .edit(let node):
                        EditNodeView(
                            mode: .edit(node),
                            focusTitleOnAppear: request.focusTitleOnAppear,
                            onSaved: {
                                contextRevision &+= 1
                            }
                        )
                    case .create(let parent, let map):
                        EditNodeView(
                            mode: .create(parent: parent, mindMap: map),
                            focusTitleOnAppear: request.focusTitleOnAppear,
                            onSaved: {
                                contextRevision &+= 1
                            }
                        )
                    }
                }
                .inkSlateSheet(item: $viewingNode, onDismiss: {
                    selectedNodeForAction = nil
                }) { item in
                    ViewNodeView(
                        node: item.node,
                        onRequestEdit: {
                            let target = item.node
                            viewingNode = nil
                            guard MindMapHelpers.isLive(target) else { return }
                            editRequest = NodeEditRequest(mode: .edit(target), focusTitleOnAppear: false)
                        }
                    )
                }
                .alert(
                    "Delete Topic?",
                    isPresented: Binding(
                        get: { deletePrompt != nil },
                        set: { isPresented in
                            if !isPresented {
                                deletePrompt = nil
                                selectedNodeForAction = nil
                            }
                        }
                    ),
                    presenting: deletePrompt
                ) { prompt in
                    Button("Cancel", role: .cancel) {
                        deletePrompt = nil
                        selectedNodeForAction = nil
                    }
                    Button("Delete", role: .destructive) {
                        deleteNode(prompt.node)
                        deletePrompt = nil
                        selectedNodeForAction = nil
                    }
                } message: { prompt in
                    Text(prompt.alertMessage)
                }
                .onAppear {
                    initializeAndReconcile()
                }
                .onReceive(
                    NotificationCenter.default.publisher(
                        for: .NSManagedObjectContextObjectsDidChange,
                        object: viewContext
                    )
                ) { notification in
                    guard MindMapHelpers.changeAffectsMindMaps(notification) else { return }
                    handleContextOrSyncChange(allowRootReconciliation: !viewContext.hasChanges)
                }
                .onReceive(
                    NotificationCenter.default.publisher(
                        for: .NSManagedObjectContextDidSave,
                        object: viewContext
                    )
                ) { notification in
                    guard MindMapHelpers.changeAffectsMindMaps(notification) else { return }
                    handleContextOrSyncChange(allowRootReconciliation: true)
                }
                .onReceive(NotificationCenter.default.publisher(for: .cloudKitDataRefreshed)) { _ in
                    handleContextOrSyncChange(allowRootReconciliation: true)
                }
            } else {
                ContentUnavailableView(
                    "Mind Map Unavailable",
                    systemImage: "brain.head.profile",
                    description: Text("This mind map was deleted.")
                )
                .background(DesignSystem.Colors.background.ignoresSafeArea())
                .onAppear {
                    dismiss()
                }
            }
        }
    }

    private var isCanvasTransformed: Bool {
        abs(userScale - 1.0) > 0.01 || abs(panOffset.width) > 1 || abs(panOffset.height) > 1
    }

    // MARK: - Initialization, Root Reconciliation & Deletion Safety

    private func initializeAndReconcile() {
        guard MindMapHelpers.isLive(mindMap) else {
            dismiss()
            return
        }

        reconcileRootNodesIfNeeded()
        reconcileNavigationState()
    }

    private func handleContextOrSyncChange(allowRootReconciliation: Bool) {
        guard MindMapHelpers.isLive(mindMap) else {
            editRequest = nil
            viewingNode = nil
            deletePrompt = nil
            selectedNodeForAction = nil
            dismiss()
            return
        }

        if allowRootReconciliation {
            reconcileRootNodesIfNeeded()
        }
        reconcileNavigationState()
        contextRevision &+= 1
    }

    /// Detects multiple `parent == nil` roots (from multi-device CloudKit sync or partial remote
    /// deletions) and merges them deterministically under the primary root without losing any
    /// titles, notes, or subtrees. Creates a root only if a legacy map has zero nodes.
    private func reconcileRootNodesIfNeeded() {
        guard !isReconcilingRoots, MindMapHelpers.isLive(mindMap) else { return }
        isReconcilingRoots = true
        defer { isReconcilingRoots = false }

        let roots = MindMapHelpers.allRootNodes(of: mindMap)

        if roots.isEmpty {
            let now = Date()
            let newRootNode = MindMapNode(context: viewContext)
            newRootNode.id = UUID()
            newRootNode.title = "Main Node"
            newRootNode.ring = 0
            newRootNode.mindMap = mindMap
            newRootNode.createdDate = now
            newRootNode.modifiedDate = now
            mindMap.modifiedDate = now
            viewContext.inkSlateSave(module: "Mind Maps")
            return
        }

        guard roots.count > 1 else { return }

        let primary = roots[0]
        var didMutate = false

        for extraRoot in roots.dropFirst() {
            guard MindMapHelpers.isLive(extraRoot), extraRoot.objectID != primary.objectID else { continue }

            let extraChildren = MindMapHelpers.sortedChildren(of: extraRoot)
            let isDefaultShell = MindMapHelpers.isDefaultRootTitle(extraRoot.title)
                && !MindMapHelpers.hasNonEmptyNotes(extraRoot)

            if isDefaultShell && extraChildren.isEmpty {
                viewContext.delete(extraRoot)
                didMutate = true
            } else if isDefaultShell {
                for child in extraChildren {
                    guard !MindMapHelpers.isDescendant(primary, of: child) else { continue }
                    child.parent = primary
                    child.mindMap = mindMap
                }
                if MindMapHelpers.liveChildren(of: extraRoot).isEmpty {
                    viewContext.delete(extraRoot)
                }
                didMutate = true
            } else if !MindMapHelpers.isDescendant(primary, of: extraRoot) {
                extraRoot.parent = primary
                extraRoot.mindMap = mindMap
                didMutate = true
            }
        }

        if didMutate {
            primary.modifiedDate = Date()
            mindMap.modifiedDate = Date()
            viewContext.inkSlateSave(module: "Mind Maps")
        }
    }

    /// Prunes deleted or detached objects from `@State`, recovers `currentNode` cleanly to the
    /// nearest surviving ancestor or primary root, and synchronizes `navigationStack` with the
    /// live parent chain.
    private func reconcileNavigationState() {
        guard MindMapHelpers.isLive(mindMap) else {
            dismiss()
            return
        }

        if let selected = selectedNodeForAction, !MindMapHelpers.isLive(selected) {
            selectedNodeForAction = nil
        }

        if let viewing = viewingNode, !MindMapHelpers.isLive(viewing.node) {
            viewingNode = nil
        }

        if let request = editRequest {
            switch request.mode {
            case .edit(let node) where !MindMapHelpers.isLive(node):
                editRequest = nil
            case .create(let parent, let map) where !MindMapHelpers.isLive(parent) || !MindMapHelpers.isLive(map):
                editRequest = nil
            default:
                break
            }
        }

        if let prompt = deletePrompt, !MindMapHelpers.isLive(prompt.node) {
            deletePrompt = nil
        }

        let liveStack = navigationStack.filter {
            MindMapHelpers.isLive($0) && $0.mindMap?.objectID == mindMap.objectID
        }

        if let existing = currentNode,
           MindMapHelpers.isLive(existing),
           existing.mindMap?.objectID == mindMap.objectID {
            let expectedAncestors = Array(MindMapHelpers.pathFromRoot(to: existing).dropLast())
            if navigationStack.map(\.objectID) != expectedAncestors.map(\.objectID) {
                navigationStack = expectedAncestors
            }
            return
        }

        if let survivingAncestor = liveStack.last {
            currentNode = survivingAncestor
            navigationStack = Array(MindMapHelpers.pathFromRoot(to: survivingAncestor).dropLast())
            selectedNodeForAction = nil
            return
        }

        navigationStack = []
        currentNode = MindMapHelpers.primaryRootNode(of: mindMap)
        selectedNodeForAction = nil
    }

    // MARK: - Navigation

    private func navigateToNode(_ node: MindMapNode) {
        guard MindMapHelpers.isLive(node), MindMapHelpers.isLive(mindMap) else {
            reconcileNavigationState()
            return
        }
        if let current = currentNode, current.objectID == node.objectID {
            selectedNodeForAction = nil
            return
        }
        let path = MindMapHelpers.pathFromRoot(to: node)
        navigationStack = Array(path.dropLast())
        currentNode = node
        selectedNodeForAction = nil
        resetCanvasTransform()
    }

    private func navigateBack() {
        guard MindMapHelpers.isLive(mindMap) else {
            dismiss()
            return
        }
        while let previousNode = navigationStack.popLast() {
            if MindMapHelpers.isLive(previousNode), previousNode.mindMap?.objectID == mindMap.objectID {
                currentNode = previousNode
                navigationStack = Array(MindMapHelpers.pathFromRoot(to: previousNode).dropLast())
                selectedNodeForAction = nil
                resetCanvasTransform()
                return
            }
        }
        currentNode = MindMapHelpers.primaryRootNode(of: mindMap)
        navigationStack = []
        selectedNodeForAction = nil
        resetCanvasTransform()
    }

    private func navigateToNodeAtIndex(_ index: Int) {
        guard MindMapHelpers.isLive(mindMap) else {
            dismiss()
            return
        }
        guard index >= 0, index < navigationStack.count else {
            navigationStack = []
            currentNode = MindMapHelpers.primaryRootNode(of: mindMap)
            selectedNodeForAction = nil
            resetCanvasTransform()
            return
        }
        let targetNode = navigationStack[index]
        guard MindMapHelpers.isLive(targetNode), targetNode.mindMap?.objectID == mindMap.objectID else {
            reconcileNavigationState()
            return
        }
        navigationStack = Array(MindMapHelpers.pathFromRoot(to: targetNode).dropLast())
        currentNode = targetNode
        selectedNodeForAction = nil
        resetCanvasTransform()
    }

    private func navigateToAnyNode(_ node: MindMapNode) {
        guard MindMapHelpers.isLive(node), MindMapHelpers.isLive(mindMap) else {
            reconcileNavigationState()
            return
        }
        let path = MindMapHelpers.pathFromRoot(to: node)
        navigationStack = Array(path.dropLast())
        currentNode = node
        selectedNodeForAction = nil
        resetCanvasTransform()
    }

    // MARK: - Canvas Zoom & Pan Helpers

    private func resetCanvasTransform(animated: Bool = true) {
        let update = {
            userScale = 1.0
            panOffset = .zero
        }
        if animated && !reduceMotion {
            withAnimation(.spring(response: 0.35, dampingFraction: 0.85)) {
                update()
            }
        } else {
            update()
        }
    }

    private func adjustZoom(by factor: CGFloat) {
        let next = min(max(userScale * factor, MindMapLimits.minZoomScale), MindMapLimits.maxZoomScale)
        if reduceMotion {
            userScale = next
        } else {
            withAnimation(.easeInOut(duration: 0.2)) {
                userScale = next
            }
        }
    }

    // MARK: - Node CRUD & Undo

    private func canDeleteNode(_ node: MindMapNode) -> Bool {
        guard MindMapHelpers.isLive(node), MindMapHelpers.isLive(mindMap) else { return false }
        if node.parent != nil && MindMapHelpers.isLive(node.parent) {
            return true
        }
        // Only allow deleting a root if multiple roots exist.
        return MindMapHelpers.allRootNodes(of: mindMap).count > 1
    }

    private func openViewSheet(for node: MindMapNode) {
        guard MindMapHelpers.isLive(node) else {
            reconcileNavigationState()
            return
        }
        selectedNodeForAction = nil
        viewingNode = IdentifiedMindMapNode(node)
    }

    private func openEditSheet(for node: MindMapNode) {
        guard MindMapHelpers.isLive(node) else {
            reconcileNavigationState()
            return
        }
        selectedNodeForAction = nil
        editRequest = NodeEditRequest(mode: .edit(node), focusTitleOnAppear: false)
    }

    private func openCreateChildSheet(for parent: MindMapNode?) {
        guard let parent, MindMapHelpers.isLive(parent), MindMapHelpers.isLive(mindMap) else {
            reconcileNavigationState()
            return
        }
        selectedNodeForAction = nil
        if let limitMessage = MindMapHelpers.addChildLimitMessage(for: parent) {
            lightHaptic()
            showLimitBanner(limitMessage)
            return
        }
        editRequest = NodeEditRequest(
            mode: .create(parent: parent, mindMap: mindMap),
            focusTitleOnAppear: true
        )
    }

    private func requestDeleteNode(_ node: MindMapNode) {
        guard canDeleteNode(node) else { return }
        let descendants = MindMapHelpers.totalDescendantCount(of: node)
        let hasNotes = MindMapHelpers.hasNonEmptyNotes(node)

        if descendants > 0 || hasNotes {
            deletePrompt = NodeDeletePrompt(
                node: node,
                title: MindMapHelpers.displayTitle(of: node),
                descendantCount: descendants,
                hasNotes: hasNotes
            )
        } else {
            deleteNode(node)
            selectedNodeForAction = nil
        }
    }

    private func deleteNode(_ node: MindMapNode) {
        guard MindMapHelpers.isLive(node), MindMapHelpers.isLive(mindMap), canDeleteNode(node) else {
            reconcileNavigationState()
            return
        }

        var visited = Set<NSManagedObjectID>()
        let snapshot = NodeSnapshot.capture(from: node, visited: &visited)
        let parentObjectID = node.parent?.objectID

        if let parent = node.parent, MindMapHelpers.isLive(parent) {
            parent.modifiedDate = Date()
        }
        mindMap.modifiedDate = Date()

        viewContext.delete(node)
        viewContext.inkSlateSave(module: "Mind Maps")

        reconcileNavigationState()
        contextRevision &+= 1
        presentUndoNodeBanner(DeletedNodeUndoState(snapshot: snapshot, parentObjectID: parentObjectID))
    }

    private func presentUndoNodeBanner(_ undoState: DeletedNodeUndoState) {
        pendingUndoNode = undoState
        undoGeneration &+= 1
        let generation = undoGeneration

        undoManager?.registerUndo(withTarget: undoProxy) { _ in
            Task { @MainActor in
                restoreDeletedNode()
            }
        }
        undoManager?.setActionName("Delete Topic")

        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 6_000_000_000)
            if undoGeneration == generation {
                pendingUndoNode = nil
            }
        }
    }

    @MainActor
    private func restoreDeletedNode() {
        guard let undoState = pendingUndoNode, MindMapHelpers.isLive(mindMap) else { return }
        pendingUndoNode = nil

        var targetParent: MindMapNode?
        if let parentID = undoState.parentObjectID,
           let fetchedParent = try? viewContext.existingObject(with: parentID) as? MindMapNode,
           MindMapHelpers.isLive(fetchedParent),
           fetchedParent.mindMap?.objectID == mindMap.objectID {
            targetParent = fetchedParent
        } else {
            targetParent = MindMapHelpers.primaryRootNode(of: mindMap)
        }

        let restored = undoState.snapshot.restore(into: viewContext, mindMap: mindMap, parent: targetParent)
        let now = Date()
        restored.modifiedDate = now
        targetParent?.modifiedDate = now
        mindMap.modifiedDate = now
        viewContext.inkSlateSave(module: "Mind Maps")
        reconcileNavigationState()
        contextRevision &+= 1
    }

    private func showLimitBanner(_ message: String) {
        limitBannerMessage = message
        limitBannerGeneration &+= 1
        let generation = limitBannerGeneration

        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 2_800_000_000)
            if limitBannerGeneration == generation {
                limitBannerMessage = nil
            }
        }
    }

    // MARK: - Subviews

    @ViewBuilder
    private var breadcrumbView: some View {
        if layoutStyle == .orbital,
           showingBreadcrumbs,
           !navigationStack.isEmpty,
           let current = currentNode,
           MindMapHelpers.isLive(current) {
            BreadcrumbNavigationView(
                mindMap: mindMap,
                navigationStack: navigationStack,
                currentNode: current,
                onStepUp: navigateBack,
                onNavigateToNode: navigateToNodeAtIndex
            )
            .transition(.move(edge: .top).combined(with: .opacity))
        }
    }

    @ViewBuilder
    private var mindMapContentView: some View {
        if layoutStyle == .tree {
            treeMindMapContentView
        } else {
            orbitalMindMapContentView
        }
    }

    @ViewBuilder
    private var orbitalMindMapContentView: some View {
        let _ = contextRevision
        GeometryReader { geometry in
            if let current = currentNode, MindMapHelpers.isLive(current) {
                let currentDepth = MindMapHelpers.nodeDepth(current)
                let children = MindMapHelpers.sortedChildren(of: current)
                let layout = OrbitalLayout.build(children: children, in: geometry.size)
                let fitScale = layout.fitScale(for: geometry.size)
                let effectiveUserScale = min(
                    max(userScale * pinchScale, MindMapLimits.minZoomScale),
                    MindMapLimits.maxZoomScale
                )
                let effectiveScale = fitScale * effectiveUserScale
                let effectiveOffset = CGSize(
                    width: panOffset.width + dragOffset.width,
                    height: panOffset.height + dragOffset.height
                )
                let animationKey = OrbitalAnimationKey(
                    centerID: current.objectID,
                    childIDs: layout.placements.map(\.id)
                )

                ZStack {
                    // Interactive pan/zoom canvas
                    ZStack {
                        DesignSystem.Colors.background
                            .ignoresSafeArea()
                            .contentShape(Rectangle())
                            .onTapGesture {
                                if selectedNodeForAction != nil {
                                    selectedNodeForAction = nil
                                }
                            }

                        ZStack {
                            orbitalConnectorsCanvas(layout: layout)
                            orbitalRingsView(layout: layout)
                            centerNodeView(
                                current: current,
                                currentDepth: currentDepth,
                                childCount: children.count,
                                layout: layout
                            )
                            childNodesView(currentDepth: currentDepth, layout: layout)
                        }
                        .frame(width: geometry.size.width, height: geometry.size.height)
                        .scaleEffect(effectiveScale, anchor: .center)
                        .offset(effectiveOffset)
                        .animation(
                            reduceMotion ? nil : .spring(response: 0.42, dampingFraction: 0.82),
                            value: animationKey
                        )
                    }
                    .contentShape(Rectangle())
                    .simultaneousGesture(
                        DragGesture(minimumDistance: 8)
                            .updating($dragOffset) { value, state, _ in
                                #if os(iOS)
                                guard value.startLocation.x > 24 else { return }
                                #endif
                                state = value.translation
                            }
                            .onEnded { value in
                                #if os(iOS)
                                guard value.startLocation.x > 24 else { return }
                                #endif
                                panOffset = CGSize(
                                    width: panOffset.width + value.translation.width,
                                    height: panOffset.height + value.translation.height
                                )
                            }
                    )
                    .simultaneousGesture(
                        MagnifyGesture()
                            .updating($pinchScale) { value, state, _ in
                                state = value.magnification
                            }
                            .onEnded { value in
                                userScale = min(
                                    max(userScale * value.magnification, MindMapLimits.minZoomScale),
                                    MindMapLimits.maxZoomScale
                                )
                            }
                    )

                    // Screen-space action bar (rendered OUTSIDE scaleEffect so buttons remain >= 44pt)
                    if let selected = selectedNodeForAction,
                       MindMapHelpers.isLive(selected),
                       (selected.objectID == current.objectID || layout.positionByID[selected.objectID] != nil) {
                        actionBarOverlay(
                            for: selected,
                            current: current,
                            layout: layout,
                            viewportSize: geometry.size,
                            effectiveScale: effectiveScale,
                            effectiveOffset: effectiveOffset
                        )
                    }

                    bottomOverlayControls(for: current)
                }
            } else {
                ProgressView()
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(DesignSystem.Colors.background.ignoresSafeArea())
            }
        }
    }

    private var treeMindMapContentView: some View {
        let _ = contextRevision
        let roots = MindMapHelpers.allRootNodes(of: mindMap)

        return ZStack(alignment: .bottom) {
            DesignSystem.Colors.background.ignoresSafeArea()

            if roots.isEmpty {
                ContentUnavailableView(
                    "No Topics Yet",
                    systemImage: "list.bullet.indent",
                    description: Text("Add a root topic to start outlining this mind map.")
                )
            } else {
                TreeMindMapView(
                    mindMap: mindMap,
                    rootNodes: roots,
                    selectedNodeID: selectedNodeForAction?.objectID,
                    onFocusInOrbital: { node in
                        layoutStyle = .orbital
                        navigateToAnyNode(node)
                    },
                    onViewNode: { node in openViewSheet(for: node) },
                    onEditNode: { node in openEditSheet(for: node) },
                    onAddChild: { node in openCreateChildSheet(for: node) },
                    onDeleteNode: { node in requestDeleteNode(node) }
                )
            }

            VStack(spacing: 8) {
                if let limitMessage = limitBannerMessage {
                    LimitBannerView(message: limitMessage)
                        .transition(.move(edge: .bottom).combined(with: .opacity))
                }
                if let undoState = pendingUndoNode {
                    UndoBannerView(
                        message: "Deleted \"\(undoState.snapshot.displayTitle)\"",
                        onUndo: restoreDeletedNode,
                        onDismiss: { pendingUndoNode = nil }
                    )
                    .transition(.move(edge: .bottom).combined(with: .opacity))
                }
            }
            .padding(.horizontal, 16)
            .padding(.bottom, 16)
            .animation(.easeInOut(duration: 0.2), value: limitBannerMessage)
            .animation(.easeInOut(duration: 0.2), value: pendingUndoNode != nil)
        }
    }

    private func orbitalConnectorsCanvas(layout: OrbitalLayout) -> some View {
        let lineColor = DesignSystem.Colors.border
        return Canvas { context, _ in
            for placement in layout.placements {
                var path = Path()
                path.move(to: layout.center)
                path.addLine(to: placement.position)
                context.stroke(
                    path,
                    with: .color(lineColor),
                    style: StrokeStyle(lineWidth: 1.5, lineCap: .round)
                )
            }
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    private func orbitalRingsView(layout: OrbitalLayout) -> some View {
        ZStack {
            ForEach(Array(layout.ringRadii.enumerated()), id: \.offset) { _, radius in
                Circle()
                    .stroke(
                        DesignSystem.Colors.accent.opacity(0.24),
                        style: StrokeStyle(lineWidth: 1.5, dash: [7, 5])
                    )
                    .frame(width: radius * 2, height: radius * 2)
                    .position(layout.center)
            }
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    private func centerNodeView(
        current: MindMapNode,
        currentDepth: Int,
        childCount: Int,
        layout: OrbitalLayout
    ) -> some View {
        let canAdd = currentDepth < MindMapLimits.maxDepth && childCount < MindMapLimits.maxChildren
        let allowDelete = canDeleteNode(current)

        return NodeBubbleView(
            node: current,
            isCenter: true,
            isSelected: selectedNodeForAction?.objectID == current.objectID,
            childCount: childCount,
            hasNotes: MindMapHelpers.hasNonEmptyNotes(current),
            canAddChild: canAdd,
            canDelete: allowDelete,
            onTap: {
                if selectedNodeForAction != nil {
                    selectedNodeForAction = nil
                }
            },
            onLongPress: {
                lightHaptic()
                selectedNodeForAction = current
            },
            onView: { openViewSheet(for: current) },
            onEdit: { openEditSheet(for: current) },
            onAddChild: { openCreateChildSheet(for: current) },
            onDelete: { requestDeleteNode(current) }
        )
        .id(current.objectID)
        .position(layout.center)
    }

    private func childNodesView(currentDepth: Int, layout: OrbitalLayout) -> some View {
        let childDepth = currentDepth + 1
        return ForEach(layout.placements) { placement in
            let child = placement.node
            let canAdd = childDepth < MindMapLimits.maxDepth && placement.childCount < MindMapLimits.maxChildren

            NodeBubbleView(
                node: child,
                isCenter: false,
                isSelected: selectedNodeForAction?.objectID == child.objectID,
                childCount: placement.childCount,
                hasNotes: placement.hasNotes,
                canAddChild: canAdd,
                canDelete: true,
                onTap: {
                    navigateToNode(child)
                },
                onLongPress: {
                    lightHaptic()
                    selectedNodeForAction = child
                },
                onView: { openViewSheet(for: child) },
                onEdit: { openEditSheet(for: child) },
                onAddChild: { openCreateChildSheet(for: child) },
                onDelete: { requestDeleteNode(child) }
            )
            .position(placement.position)
        }
    }

    private func actionBarOverlay(
        for selected: MindMapNode,
        current: MindMapNode,
        layout: OrbitalLayout,
        viewportSize: CGSize,
        effectiveScale: CGFloat,
        effectiveOffset: CGSize
    ) -> some View {
        let isSelectedCenter = selected.objectID == current.objectID
        let rawPos = isSelectedCenter
            ? layout.center
            : (layout.positionByID[selected.objectID] ?? layout.center)

        let screenX = layout.center.x + (rawPos.x - layout.center.x) * effectiveScale + effectiveOffset.width
        let screenY = layout.center.y + (rawPos.y - layout.center.y) * effectiveScale + effectiveOffset.height

        let bubbleHalfSize: CGFloat = (isSelectedCenter ? 44 : 34) * effectiveScale
        let barOffset = bubbleHalfSize + 36
        let preferredY = (screenY - barOffset < 52) ? (screenY + barOffset) : (screenY - barOffset)

        let allowDelete = canDeleteNode(selected)
        let allowAdd = MindMapHelpers.canAddChild(to: selected)
        let buttonCount = 3 + (allowDelete ? 1 : 0)
        let estimatedHalfWidth = min(max(viewportSize.width / 2 - 12, 60), CGFloat(buttonCount) * 38 + 18)

        let clampedX = min(
            max(screenX, estimatedHalfWidth + 12),
            max(estimatedHalfWidth + 12, viewportSize.width - estimatedHalfWidth - 12)
        )
        let clampedY = min(
            max(preferredY, 44),
            max(44, viewportSize.height - 96)
        )

        let viewFill = Color(
            light: Color(red: 0.16, green: 0.38, blue: 0.64),
            dark: Color(red: 0.18, green: 0.42, blue: 0.72)
        )
        let addFill = Color(
            light: Color(red: 0.16, green: 0.50, blue: 0.24),
            dark: Color(red: 0.18, green: 0.52, blue: 0.26)
        )

        return HStack(spacing: 6) {
            ActionBubbleView(
                title: "View",
                systemImage: "eye",
                color: viewFill
            ) {
                openViewSheet(for: selected)
            }

            ActionBubbleView(
                title: "Edit",
                systemImage: "pencil",
                color: DesignSystem.Colors.accent,
                foregroundColor: DesignSystem.Colors.textInverse
            ) {
                openEditSheet(for: selected)
            }

            ActionBubbleView(
                title: "Add",
                systemImage: "plus",
                color: addFill
            ) {
                openCreateChildSheet(for: selected)
            }
            .opacity(allowAdd ? 1.0 : 0.45)

            if allowDelete {
                ActionBubbleView(
                    title: "Delete",
                    systemImage: "trash",
                    color: DesignSystem.Colors.destructiveFill
                ) {
                    requestDeleteNode(selected)
                }
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
        .background(DesignSystem.Colors.surface)
        .clipShape(Capsule())
        .overlay(
            Capsule()
                .strokeBorder(DesignSystem.Colors.border, lineWidth: 1)
        )
        .shadow(color: DesignSystem.Shadows.large, radius: 10, x: 0, y: 4)
        .position(x: clampedX, y: clampedY)
        .transition(.opacity.combined(with: .scale(scale: 0.92)))
    }

    private func bottomOverlayControls(for current: MindMapNode) -> some View {
        let limitReason = MindMapHelpers.addChildLimitMessage(for: current)
        let canAdd = (limitReason == nil)

        return VStack(spacing: 10) {
            Spacer()

            if let limitMessage = limitBannerMessage {
                LimitBannerView(message: limitMessage)
                    .padding(.horizontal, 16)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }

            HStack(alignment: .bottom, spacing: 12) {
                if let undoState = pendingUndoNode {
                    UndoBannerView(
                        message: "Deleted \"\(undoState.snapshot.displayTitle)\"",
                        onUndo: restoreDeletedNode,
                        onDismiss: { pendingUndoNode = nil }
                    )
                    .transition(.move(edge: .bottom).combined(with: .opacity))
                } else {
                    Spacer(minLength: 0)
                }

                Button {
                    openCreateChildSheet(for: current)
                } label: {
                    Image(systemName: "plus")
                        .font(.system(size: 22, weight: .semibold))
                        .foregroundColor(DesignSystem.Colors.textInverse)
                        .frame(width: 56, height: 56)
                        .background(DesignSystem.Colors.accent)
                        .clipShape(Circle())
                        .overlay(
                            Circle()
                                .strokeBorder(DesignSystem.Colors.borderLight, lineWidth: 1)
                        )
                        .shadow(color: DesignSystem.Shadows.medium, radius: 6, x: 0, y: 3)
                }
                .buttonStyle(.plain)
                .opacity(canAdd ? 1.0 : 0.45)
                .accessibilityLabel("Add subtopic")
                .accessibilityHint(limitReason ?? "Adds a new subtopic to \(MindMapHelpers.displayTitle(of: current))")
                .help(limitReason ?? "Add a new subtopic")
            }
            .padding(.horizontal, 20)
            .padding(.bottom, 20)
        }
        .animation(.easeInOut(duration: 0.2), value: limitBannerMessage)
        .animation(.easeInOut(duration: 0.2), value: pendingUndoNode != nil)
    }
}

// MARK: - Inline Feedback Banners

private struct UndoBannerView: View {
    let message: String
    let onUndo: () -> Void
    let onDismiss: () -> Void

    var body: some View {
        HStack(spacing: 12) {
            Text(message)
                .font(DesignSystem.Typography.callout)
                .foregroundColor(DesignSystem.Colors.textPrimary)
                .lineLimit(1)

            Spacer(minLength: 4)

            Button("Undo", action: onUndo)
                .font(DesignSystem.Typography.button)
                .foregroundColor(DesignSystem.Colors.accent)
                .frame(minHeight: 36)

            Button(action: onDismiss) {
                Image(systemName: "xmark")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundColor(DesignSystem.Colors.textTertiary)
                    .frame(width: 28, height: 28)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Dismiss undo banner")
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .background(DesignSystem.Colors.surface)
        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(DesignSystem.Colors.border, lineWidth: 1)
        )
        .shadow(color: DesignSystem.Shadows.medium, radius: 8, x: 0, y: 3)
    }
}

private struct LimitBannerView: View {
    let message: String

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "info.circle.fill")
                .foregroundColor(DesignSystem.Colors.warning)
            Text(message)
                .font(DesignSystem.Typography.callout)
                .foregroundColor(DesignSystem.Colors.textPrimary)
                .lineLimit(2)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(DesignSystem.Colors.surface)
        .clipShape(Capsule())
        .overlay(
            Capsule()
                .strokeBorder(DesignSystem.Colors.border, lineWidth: 1)
        )
        .shadow(color: DesignSystem.Shadows.medium, radius: 6, x: 0, y: 2)
    }
}

// MARK: - Search Sheet

private struct MindMapSearchView: View {
    @ObservedObject var mindMap: MindMap
    let onSelectNode: (MindMapNode) -> Void

    @Environment(\.dismiss) private var dismiss
    @StateObject private var searchDebouncer = SearchDebouncer(delay: 0.2)

    @FetchRequest private var allNodes: FetchedResults<MindMapNode>

    init(mindMap: MindMap, onSelectNode: @escaping (MindMapNode) -> Void) {
        self._mindMap = ObservedObject(wrappedValue: mindMap)
        self.onSelectNode = onSelectNode

        let request: NSFetchRequest<MindMapNode> = MindMapNode.fetchRequest()
        request.sortDescriptors = [
            NSSortDescriptor(keyPath: \MindMapNode.modifiedDate, ascending: false),
            NSSortDescriptor(keyPath: \MindMapNode.title, ascending: true)
        ]
        request.predicate = NSPredicate(format: "mindMap == %@", mindMap)
        request.fetchBatchSize = 50
        self._allNodes = FetchRequest(fetchRequest: request, animation: .default)
    }

    private var trimmedQuery: String {
        searchDebouncer.debouncedText.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var filtered: [MindMapNode] {
        let liveNodes = allNodes.filter { MindMapHelpers.isLive($0) }
        let query = trimmedQuery
        guard !query.isEmpty else { return liveNodes }
        return liveNodes.filter { node in
            (node.title ?? "").localizedCaseInsensitiveContains(query)
                || (node.notes ?? "").localizedCaseInsensitiveContains(query)
        }
    }

    var body: some View {
        NavigationStack {
            Group {
                if !MindMapHelpers.isLive(mindMap) {
                    ContentUnavailableView(
                        "Mind Map Unavailable",
                        systemImage: "brain.head.profile"
                    )
                } else if filtered.isEmpty {
                    if !trimmedQuery.isEmpty {
                        ContentUnavailableView.search(text: trimmedQuery)
                    } else {
                        ContentUnavailableView(
                            "No Topics Yet",
                            systemImage: "magnifyingglass",
                            description: Text("Add topics to this mind map to search them here.")
                        )
                    }
                } else {
                    List {
                        ForEach(filtered, id: \.objectID) { node in
                            Button {
                                onSelectNode(node)
                            } label: {
                                VStack(alignment: .leading, spacing: 4) {
                                    Text(MindMapHelpers.displayTitle(of: node))
                                        .font(DesignSystem.Typography.headline)
                                        .foregroundColor(DesignSystem.Colors.textPrimary)

                                    Text(MindMapHelpers.ancestorPathString(for: node, in: mindMap))
                                        .font(DesignSystem.Typography.caption)
                                        .foregroundColor(DesignSystem.Colors.textTertiary)
                                        .lineLimit(1)

                                    if let notes = node.notes?.trimmingCharacters(in: .whitespacesAndNewlines),
                                       !notes.isEmpty {
                                        Text(notes)
                                            .font(DesignSystem.Typography.footnote)
                                            .foregroundColor(DesignSystem.Colors.textSecondary)
                                            .lineLimit(2)
                                    }
                                }
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(.vertical, 4)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .listStyle(.plain)
                    .scrollContentBackground(.hidden)
                }
            }
            .background(DesignSystem.Colors.background.ignoresSafeArea())
            .navigationTitle("Search Topics")
            .inlineNavigationTitle()
            .inkSlateSearchable(text: $searchDebouncer.searchText, prompt: "Search topics and notes", drawerDisplayMode: .always)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Close") { dismiss() }
                }
            }
            .onDisappear {
                searchDebouncer.reset()
            }
        }
    }
}

// MARK: - Flattened, Virtualized Tree View

private struct FlattenedTreeNode: Identifiable {
    let id: NSManagedObjectID
    let node: MindMapNode
    let depth: Int
    let childCount: Int
    let isExpanded: Bool
    let hasNotes: Bool
    let canAddChild: Bool
    let canDelete: Bool
}

private struct TreeMindMapView: View {
    let mindMap: MindMap
    let rootNodes: [MindMapNode]
    let selectedNodeID: NSManagedObjectID?
    let onFocusInOrbital: (MindMapNode) -> Void
    let onViewNode: (MindMapNode) -> Void
    let onEditNode: (MindMapNode) -> Void
    let onAddChild: (MindMapNode) -> Void
    let onDeleteNode: (MindMapNode) -> Void

    @State private var collapsedNodeIDs: Set<NSManagedObjectID> = []

    private var flattenedRows: [FlattenedTreeNode] {
        let liveRoots = rootNodes.filter { MindMapHelpers.isLive($0) }
        let allowDeletingRoot = liveRoots.count > 1

        var rows: [FlattenedTreeNode] = []
        var visited = Set<NSManagedObjectID>()
        var stack: [(node: MindMapNode, depth: Int)] = liveRoots
            .reversed()
            .map { ($0, 0) }

        while let entry = stack.popLast() {
            let node = entry.node
            guard MindMapHelpers.isLive(node),
                  entry.depth <= MindMapLimits.maxTreeTraversalDepth,
                  visited.insert(node.objectID).inserted else {
                continue
            }

            let children = MindMapHelpers.sortedChildren(of: node)
                .filter { !visited.contains($0.objectID) }
            let isExpanded = !collapsedNodeIDs.contains(node.objectID)
            let canAdd = entry.depth < MindMapLimits.maxDepth && children.count < MindMapLimits.maxChildren
            let nodeCanDelete = (entry.depth > 0) || allowDeletingRoot

            rows.append(
                FlattenedTreeNode(
                    id: node.objectID,
                    node: node,
                    depth: entry.depth,
                    childCount: children.count,
                    isExpanded: isExpanded,
                    hasNotes: MindMapHelpers.hasNonEmptyNotes(node),
                    canAddChild: canAdd,
                    canDelete: nodeCanDelete
                )
            )

            if isExpanded && !children.isEmpty && entry.depth < MindMapLimits.maxTreeTraversalDepth {
                for child in children.reversed() {
                    stack.append((child, entry.depth + 1))
                }
            }
        }
        return rows
    }

    var body: some View {
        let rows = flattenedRows
        let visibleBranchIDs = rows.compactMap { $0.childCount > 0 ? $0.id : nil }
        let hasBranches = !collapsedNodeIDs.isEmpty || !visibleBranchIDs.isEmpty

        ScrollView(.vertical) {
            LazyVStack(alignment: .leading, spacing: 8) {
                if hasBranches {
                    HStack {
                        Text("\(rows.count) visible \(rows.count == 1 ? "topic" : "topics")")
                            .font(DesignSystem.Typography.caption)
                            .foregroundColor(DesignSystem.Colors.textSecondary)

                        Spacer()

                        Button {
                            withAnimation(.easeInOut(duration: 0.2)) {
                                if collapsedNodeIDs.isEmpty {
                                    collapsedNodeIDs = Set(visibleBranchIDs)
                                } else {
                                    collapsedNodeIDs.removeAll()
                                }
                            }
                        } label: {
                            Label(
                                collapsedNodeIDs.isEmpty ? "Collapse All" : "Expand All",
                                systemImage: collapsedNodeIDs.isEmpty ? "rectangle.compress.vertical" : "rectangle.expand.vertical"
                            )
                            .font(DesignSystem.Typography.caption)
                            .foregroundColor(DesignSystem.Colors.accent)
                        }
                        .buttonStyle(.plain)
                    }
                    .padding(.bottom, 4)
                }

                ForEach(rows) { item in
                    TreeNodeRow(
                        node: item.node,
                        item: item,
                        isSelected: selectedNodeID == item.id,
                        onToggleExpand: {
                            withAnimation(.easeInOut(duration: 0.18)) {
                                if collapsedNodeIDs.contains(item.id) {
                                    collapsedNodeIDs.remove(item.id)
                                } else {
                                    collapsedNodeIDs.insert(item.id)
                                }
                            }
                        },
                        onFocusInOrbital: { onFocusInOrbital(item.node) },
                        onView: { onViewNode(item.node) },
                        onEdit: { onEditNode(item.node) },
                        onAddChild: { onAddChild(item.node) },
                        onDelete: { onDeleteNode(item.node) }
                    )
                }
            }
            .padding(16)
            .padding(.bottom, 56)
        }
    }
}

private struct TreeNodeRow: View {
    @ObservedObject var node: MindMapNode
    let item: FlattenedTreeNode
    let isSelected: Bool
    let onToggleExpand: () -> Void
    let onFocusInOrbital: () -> Void
    let onView: () -> Void
    let onEdit: () -> Void
    let onAddChild: () -> Void
    let onDelete: () -> Void

    private var cappedIndent: CGFloat {
        CGFloat(min(item.depth, MindMapLimits.maxVisualTreeIndentDepth)) * 16
    }

    var body: some View {
        if MindMapHelpers.isLive(node) {
            let title = MindMapHelpers.displayTitle(of: node)

            HStack(spacing: 8) {
                if item.childCount > 0 {
                    Button(action: onToggleExpand) {
                        Image(systemName: "chevron.right")
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundColor(DesignSystem.Colors.textSecondary)
                            .rotationEffect(.degrees(item.isExpanded ? 90 : 0))
                            .frame(width: 28, height: 32)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(item.isExpanded ? "Collapse \(title)" : "Expand \(title)")
                } else {
                    Circle()
                        .fill(DesignSystem.Colors.border)
                        .frame(width: 6, height: 6)
                        .frame(width: 28, height: 32)
                        .accessibilityHidden(true)
                }

                Button(action: onFocusInOrbital) {
                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: 6) {
                            Text(title)
                                .font(item.depth == 0 ? DesignSystem.Typography.headline : DesignSystem.Typography.body)
                                .fontWeight(item.depth == 0 ? .semibold : .medium)
                                .foregroundColor(DesignSystem.Colors.textPrimary)
                                .lineLimit(2)
                                .multilineTextAlignment(.leading)

                            if item.depth > MindMapLimits.maxVisualTreeIndentDepth {
                                Text("L\(item.depth)")
                                    .font(.system(size: 10, weight: .semibold).monospacedDigit())
                                    .foregroundColor(DesignSystem.Colors.textTertiary)
                                    .padding(.horizontal, 5)
                                    .padding(.vertical, 2)
                                    .background(DesignSystem.Colors.backgroundSecondary)
                                    .clipShape(Capsule())
                            }
                        }

                        if item.hasNotes, let notes = node.notes?.trimmingCharacters(in: .whitespacesAndNewlines) {
                            HStack(spacing: 4) {
                                Image(systemName: "note.text")
                                    .font(.system(size: 10))
                                    .foregroundColor(DesignSystem.Colors.textTertiary)
                                Text(notes)
                                    .font(DesignSystem.Typography.caption)
                                    .foregroundColor(DesignSystem.Colors.textSecondary)
                                    .lineLimit(1)
                            }
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)

                HStack(spacing: 6) {
                    if item.childCount > 0 {
                        Text("\(item.childCount)")
                            .font(DesignSystem.Typography.caption.monospacedDigit())
                            .fontWeight(.semibold)
                            .foregroundColor(DesignSystem.Colors.textSecondary)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 4)
                            .background(DesignSystem.Colors.backgroundSecondary)
                            .clipShape(Capsule())
                            .accessibilityHidden(true)
                    }

                    Button(action: onAddChild) {
                        Image(systemName: "plus")
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundColor(
                                item.canAddChild
                                    ? DesignSystem.Colors.accent
                                    : DesignSystem.Colors.textTertiary
                            )
                            .frame(width: 32, height: 32)
                            .background(DesignSystem.Colors.backgroundSecondary)
                            .clipShape(Circle())
                    }
                    .buttonStyle(.plain)
                    .opacity(item.canAddChild ? 1.0 : 0.45)
                    .accessibilityLabel("Add subtopic to \(title)")
                    .help("Add subtopic")

                    Button(action: onEdit) {
                        Image(systemName: "pencil")
                            .font(.system(size: 12, weight: .medium))
                            .foregroundColor(DesignSystem.Colors.textSecondary)
                            .frame(width: 32, height: 32)
                            .background(DesignSystem.Colors.backgroundSecondary)
                            .clipShape(Circle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Edit \(title)")
                    .help("Edit topic")
                }
            }
            .padding(.vertical, 10)
            .padding(.horizontal, 12)
            .background(DesignSystem.Colors.surface)
            .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder(
                        isSelected ? DesignSystem.Colors.accent : DesignSystem.Colors.borderLight,
                        lineWidth: isSelected ? 1.75 : 1
                    )
            )
            .padding(.leading, cappedIndent)
            .contextMenu {
                Button(action: onView) {
                    Label("View", systemImage: "eye")
                }
                Button(action: onEdit) {
                    Label("Edit", systemImage: "pencil")
                }
                Button(action: onAddChild) {
                    Label("Add Subtopic", systemImage: "plus.circle")
                }
                .disabled(!item.canAddChild)
                Button(action: onFocusInOrbital) {
                    Label("Focus in Orbital View", systemImage: "circle.hexagongrid")
                }
                if item.canDelete {
                    Divider()
                    Button(role: .destructive, action: onDelete) {
                        Label("Delete", systemImage: "trash")
                    }
                }
            }
            .accessibilityElement(children: .contain)
            .accessibilityAction(named: "View", onView)
            .accessibilityAction(named: "Edit", onEdit)
            .accessibilityAction(named: "Add Subtopic", onAddChild)
            .accessibilityAction(named: "Delete") {
                if item.canDelete {
                    onDelete()
                }
            }
        }
    }
}

// MARK: - Orbital Node Bubble

struct NodeBubbleView: View {
    @ObservedObject var node: MindMapNode
    let isCenter: Bool
    var isSelected: Bool = false
    var childCount: Int = 0
    var hasNotes: Bool = false
    var canAddChild: Bool = true
    var canDelete: Bool = true
    let onTap: () -> Void
    let onLongPress: () -> Void
    var onView: () -> Void = {}
    var onEdit: () -> Void = {}
    var onAddChild: () -> Void = {}
    var onDelete: () -> Void = {}

    @ScaledMetric(relativeTo: .caption) private var scaledMinFont: CGFloat = 10
    @ScaledMetric(relativeTo: .callout) private var scaledCenterMaxFont: CGFloat = 16
    @ScaledMetric(relativeTo: .footnote) private var scaledChildMaxFont: CGFloat = 13.5
    @State private var cachedFontSize: CGFloat?

    private var bubbleSize: CGFloat {
        isCenter ? 88 : 68
    }

    private var effectiveMinFontSize: CGFloat {
        max(10, min(12, scaledMinFont))
    }

    private var effectiveMaxFontSize: CGFloat {
        if isCenter {
            return max(13, min(19, scaledCenterMaxFont))
        } else {
            return max(11, min(16, scaledChildMaxFont))
        }
    }

    private var fontSize: CGFloat {
        if let cachedFontSize { return max(10, cachedFontSize) }
        let size = calculateOptimalFontSize()
        guard size.isFinite && size >= 10 else {
            return effectiveMinFontSize
        }
        return size
    }

    private func calculateOptimalFontSize() -> CGFloat {
        let title = MindMapHelpers.displayTitle(of: node)
        let maxFontSize = effectiveMaxFontSize
        let minFontSize = effectiveMinFontSize

        guard !title.isEmpty else {
            return maxFontSize
        }

        let horizontalPadding: CGFloat = 8
        let verticalPadding: CGFloat = 6
        let availableWidth = bubbleSize - (horizontalPadding * 2) - 6
        let availableHeight = bubbleSize - (verticalPadding * 2) - 6

        guard availableWidth > 0 && availableHeight > 0 else {
            return minFontSize
        }

        let charCount = CGFloat(title.count)
        if charCount <= 7 {
            return maxFontSize
        }

        let avgCharWidthRatio: CGFloat = 0.56
        let estimatedWidthAtMaxSize = charCount * (maxFontSize * avgCharWidthRatio)
        let estimatedLines = max(1, ceil(estimatedWidthAtMaxSize / max(1, availableWidth)))

        var optimalSize: CGFloat = maxFontSize
        if estimatedLines <= 3 {
            let heightPerLine = availableHeight / max(1, estimatedLines)
            let fontSizeByHeight = heightPerLine * 0.82
            let avgCharsPerLine = charCount / max(1, estimatedLines)
            let fontSizeByWidth = (availableWidth / max(1, avgCharsPerLine)) / avgCharWidthRatio
            optimalSize = min(fontSizeByHeight, fontSizeByWidth, maxFontSize)
        } else {
            optimalSize = maxFontSize * (3.0 / max(1, estimatedLines))
        }

        let words = title.components(separatedBy: .whitespacesAndNewlines)
        let maxWordLength = words.map(\.count).max() ?? 0
        if maxWordLength > 9 {
            optimalSize -= CGFloat(maxWordLength - 9) * 0.25
        }

        if !optimalSize.isFinite {
            return minFontSize
        }
        return max(minFontSize, min(maxFontSize, optimalSize))
    }

    private var childSurfaceFill: Color {
        Color(
            light: .white,
            dark: Color(red: 0.20, green: 0.20, blue: 0.22)
        )
    }

    var body: some View {
        if MindMapHelpers.isLive(node) {
            let title = MindMapHelpers.displayTitle(of: node)
            let currentFont = fontSize
            let safeMinScale: CGFloat = currentFont > 10 ? max(10.0 / currentFont, 0.82) : 1.0

            let backgroundContent = ZStack {
                Circle()
                    .fill(isCenter ? DesignSystem.Colors.accent : childSurfaceFill)

                if isCenter {
                    Circle()
                        .fill(
                            RadialGradient(
                                colors: [Color.white.opacity(0.18), Color.clear],
                                center: .topLeading,
                                startRadius: 4,
                                endRadius: bubbleSize * 0.65
                            )
                        )
                }
            }

            let strokeColor: Color = {
                if isSelected {
                    return DesignSystem.Colors.accent
                }
                return isCenter ? DesignSystem.Colors.accent.opacity(0.9) : DesignSystem.Colors.border
            }()
            let strokeWidth: CGFloat = isSelected ? 2.5 : (isCenter ? 2 : 1.5)
            let shadowColor = isCenter
                ? DesignSystem.Colors.accent.opacity(0.28)
                : DesignSystem.Shadows.medium
            let shadowRadius: CGFloat = isCenter ? 8 : 4

            Text(title)
                .font(.system(size: currentFont, weight: isCenter ? .semibold : .medium))
                .foregroundColor(isCenter ? DesignSystem.Colors.textInverse : DesignSystem.Colors.textPrimary)
                .multilineTextAlignment(.center)
                .lineLimit(3)
                .minimumScaleFactor(safeMinScale)
                .padding(.horizontal, 8)
                .padding(.vertical, 6)
                .frame(width: bubbleSize, height: bubbleSize)
                .background(backgroundContent)
                .overlay(Circle().strokeBorder(strokeColor, lineWidth: strokeWidth))
                .overlay(alignment: .topTrailing) {
                    if childCount > 0 {
                        Text("\(childCount)")
                            .font(.system(size: 10, weight: .bold).monospacedDigit())
                            .foregroundColor(
                                isCenter ? DesignSystem.Colors.textPrimary : DesignSystem.Colors.textInverse
                            )
                            .padding(.horizontal, 5)
                            .frame(minWidth: 19, minHeight: 19)
                            .background(
                                isCenter ? DesignSystem.Colors.surface : DesignSystem.Colors.accent
                            )
                            .clipShape(Capsule())
                            .overlay(
                                Capsule()
                                    .strokeBorder(
                                        isCenter ? DesignSystem.Colors.accent : DesignSystem.Colors.background,
                                        lineWidth: 1.5
                                    )
                            )
                            .offset(x: 4, y: -4)
                            .accessibilityHidden(true)
                    }
                }
                .overlay(alignment: .bottomTrailing) {
                    if hasNotes {
                        Image(systemName: "note.text")
                            .font(.system(size: 9, weight: .bold))
                            .foregroundColor(
                                isCenter ? DesignSystem.Colors.textPrimary : DesignSystem.Colors.textSecondary
                            )
                            .frame(width: 18, height: 18)
                            .background(DesignSystem.Colors.surface)
                            .clipShape(Circle())
                            .overlay(
                                Circle()
                                    .strokeBorder(DesignSystem.Colors.border, lineWidth: 1)
                            )
                            .offset(x: 2, y: 2)
                            .accessibilityHidden(true)
                    }
                }
                .shadow(color: shadowColor, radius: shadowRadius, x: 0, y: 2)
                .contentShape(Circle())
                .onTapGesture {
                    onTap()
                }
                .onLongPressGesture(minimumDuration: 0.45) {
                    onLongPress()
                }
                #if os(macOS)
                .contextMenu {
                    Button(action: onView) {
                        Label("View", systemImage: "eye")
                    }
                    Button(action: onEdit) {
                        Label("Edit", systemImage: "pencil")
                    }
                    Button(action: onAddChild) {
                        Label("Add Subtopic", systemImage: "plus.circle")
                    }
                    .disabled(!canAddChild)
                    if !isCenter {
                        Button(action: onTap) {
                            Label("Open Subtopics", systemImage: "arrow.down.right.circle")
                        }
                    }
                    if canDelete {
                        Divider()
                        Button(role: .destructive, action: onDelete) {
                            Label("Delete", systemImage: "trash")
                        }
                    }
                }
                #endif
                .onAppear {
                    cachedFontSize = calculateOptimalFontSize()
                }
                .onChange(of: node.title) { _, _ in
                    cachedFontSize = calculateOptimalFontSize()
                }
                .onChange(of: scaledCenterMaxFont) { _, _ in
                    cachedFontSize = calculateOptimalFontSize()
                }
                .onChange(of: scaledChildMaxFont) { _, _ in
                    cachedFontSize = calculateOptimalFontSize()
                }
                .accessibilityElement(children: .ignore)
                .accessibilityAddTraits(.isButton)
                .accessibilityLabel(accessibilityLabelText(for: title))
                .accessibilityHint(
                    isCenter
                        ? "Current focused topic. Use actions to view, edit, or add subtopics."
                        : "Double-tap to focus this topic, or use actions to view, edit, or delete."
                )
                .accessibilityAction(named: "View", onView)
                .accessibilityAction(named: "Edit", onEdit)
                .accessibilityAction(named: "Add Subtopic") {
                    if canAddChild {
                        onAddChild()
                    }
                }
                .accessibilityAction(named: "Delete") {
                    if canDelete {
                        onDelete()
                    }
                }
        }
    }

    private func accessibilityLabelText(for title: String) -> String {
        var parts = [title]
        parts.append(isCenter ? "current topic" : "subtopic")
        if childCount > 0 {
            parts.append("\(childCount) " + (childCount == 1 ? "subtopic" : "subtopics"))
        }
        if hasNotes {
            parts.append("has notes")
        }
        return parts.joined(separator: ", ")
    }
}

// MARK: - Action Bubble

struct ActionBubbleView: View {
    let title: String
    var systemImage: String? = nil
    let color: Color
    var foregroundColor: Color = .white
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 4) {
                if let systemImage {
                    Image(systemName: systemImage)
                        .font(.system(size: 12, weight: .semibold))
                }
                Text(title)
                    .font(.system(size: 12, weight: .semibold))
                    .lineLimit(1)
            }
            .foregroundColor(foregroundColor)
            .padding(.horizontal, 12)
            .frame(minWidth: 44, minHeight: 44)
            .background(color)
            .clipShape(Capsule())
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(title)
    }
}

// MARK: - Edit / Create Node Sheet

struct EditNodeView: View {
    enum Mode {
        case edit(MindMapNode)
        case create(parent: MindMapNode, mindMap: MindMap)
    }

    let mode: Mode
    var focusTitleOnAppear: Bool = false
    var onSaved: () -> Void = {}

    @State private var title: String
    @State private var notes: String
    @Environment(\.dismiss) private var dismiss
    @Environment(\.managedObjectContext) private var viewContext

    private enum FocusField: Hashable {
        case title
        case notes
    }

    @FocusState private var focusedField: FocusField?

    init(mode: Mode, focusTitleOnAppear: Bool = false, onSaved: @escaping () -> Void = {}) {
        self.mode = mode
        self.focusTitleOnAppear = focusTitleOnAppear
        self.onSaved = onSaved
        switch mode {
        case .edit(let node):
            self._title = State(initialValue: MindMapHelpers.isLive(node) ? (node.title ?? "") : "")
            self._notes = State(initialValue: MindMapHelpers.isLive(node) ? (node.notes ?? "") : "")
        case .create:
            self._title = State(initialValue: "")
            self._notes = State(initialValue: "")
        }
    }

    private var isCreating: Bool {
        if case .create = mode { return true }
        return false
    }

    private var isTargetLive: Bool {
        switch mode {
        case .edit(let node):
            return MindMapHelpers.isLive(node)
        case .create(let parent, let mindMap):
            return MindMapHelpers.isLive(parent) && MindMapHelpers.isLive(mindMap)
        }
    }

    private var trimmedTitle: String {
        title.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var canSave: Bool {
        !trimmedTitle.isEmpty && isTargetLive
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: DesignSystem.Spacing.xl) {
                VStack(alignment: .leading, spacing: DesignSystem.Spacing.sm) {
                    Text("Topic Name")
                        .font(DesignSystem.Typography.callout)
                        .fontWeight(.medium)
                        .foregroundColor(DesignSystem.Colors.textPrimary)

                    FocusableModernTaskTextField(
                        text: $title,
                        placeholder: "Topic name",
                        isMultiline: false,
                        focusTag: .title,
                        focusedField: $focusedField
                    )
                    .submitLabel(.done)
                    .onSubmit {
                        saveAndDismiss()
                    }
                }

                VStack(alignment: .leading, spacing: DesignSystem.Spacing.sm) {
                    Text("Notes")
                        .font(DesignSystem.Typography.callout)
                        .fontWeight(.medium)
                        .foregroundColor(DesignSystem.Colors.textPrimary)

                    FocusableModernTaskTextField(
                        text: $notes,
                        placeholder: "Add notes for this topic...",
                        isMultiline: true,
                        focusTag: .notes,
                        focusedField: $focusedField
                    )
                    .frame(minHeight: 150)
                }

                Spacer()
            }
            .padding(DesignSystem.Spacing.lg)
            .background(DesignSystem.Colors.background)
            .inkSlateFormContainer()
            .keyboardDismissToolbar()
            .navigationTitle(isCreating ? "New Topic" : "Edit Topic")
            .inlineNavigationTitle()
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") {
                        dismiss()
                    }
                }

                ToolbarItem(placement: .primaryAction) {
                    Button("Save") {
                        saveAndDismiss()
                    }
                    .fontWeight(.semibold)
                    .disabled(!canSave)
                }
            }
            .onAppear {
                guard isTargetLive else {
                    dismiss()
                    return
                }
                if focusTitleOnAppear {
                    focusedField = .title
                }
            }
            .onReceive(
                NotificationCenter.default.publisher(
                    for: .NSManagedObjectContextObjectsDidChange,
                    object: viewContext
                )
            ) { notification in
                guard MindMapHelpers.changeAffectsMindMaps(notification) else { return }
                if !isTargetLive {
                    dismiss()
                }
            }
        }
    }

    private func saveAndDismiss() {
        let resolvedTitle = trimmedTitle
        guard !resolvedTitle.isEmpty else { return }
        let now = Date()

        switch mode {
        case .edit(let node):
            // The node may have been deleted on another device while this sheet was open.
            guard MindMapHelpers.isLive(node) else {
                dismiss()
                return
            }
            node.title = resolvedTitle
            node.notes = notes
            node.modifiedDate = now
            if let mindMap = node.mindMap, MindMapHelpers.isLive(mindMap) {
                mindMap.modifiedDate = now
            }
            viewContext.inkSlateSave(module: "Mind Maps")
            onSaved()
            dismiss()

        case .create(let parent, let mindMap):
            guard MindMapHelpers.isLive(parent),
                  MindMapHelpers.isLive(mindMap),
                  MindMapHelpers.canAddChild(to: parent) else {
                dismiss()
                return
            }
            let existingCount = MindMapHelpers.liveChildren(of: parent).count
            let newNode = MindMapNode(context: viewContext)
            newNode.id = UUID()
            newNode.title = resolvedTitle
            newNode.notes = notes
            newNode.parent = parent
            newNode.mindMap = mindMap
            newNode.ring = Int16(existingCount < MindMapLimits.innerRingCapacity ? 0 : 1)
            newNode.createdDate = now
            newNode.modifiedDate = now

            parent.modifiedDate = now
            mindMap.modifiedDate = now
            viewContext.inkSlateSave(module: "Mind Maps")
            onSaved()
            dismiss()
        }
    }
}

// MARK: - View Node Sheet

struct ViewNodeView: View {
    @ObservedObject var node: MindMapNode
    var onRequestEdit: (() -> Void)? = nil
    @Environment(\.dismiss) private var dismiss
    @Environment(\.managedObjectContext) private var viewContext

    var body: some View {
        NavigationStack {
            Group {
                if MindMapHelpers.isLive(node) {
                    let displayTitle = MindMapHelpers.displayTitle(of: node)
                    let trimmedNotes = (node.notes ?? "").trimmingCharacters(in: .whitespacesAndNewlines)

                    ScrollView {
                        VStack(alignment: .leading, spacing: 20) {
                            VStack(alignment: .leading, spacing: 8) {
                                Text("Title")
                                    .font(DesignSystem.Typography.callout)
                                    .fontWeight(.medium)
                                    .foregroundColor(DesignSystem.Colors.textSecondary)

                                Text(displayTitle)
                                    .font(DesignSystem.Typography.title2)
                                    .fontWeight(.semibold)
                                    .foregroundColor(DesignSystem.Colors.textPrimary)
                                    .padding()
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .background(DesignSystem.Colors.backgroundSecondary)
                                    .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                                    .overlay(
                                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                                            .strokeBorder(DesignSystem.Colors.borderLight, lineWidth: 1)
                                    )
                            }

                            VStack(alignment: .leading, spacing: 8) {
                                Text("Notes")
                                    .font(DesignSystem.Typography.callout)
                                    .fontWeight(.medium)
                                    .foregroundColor(DesignSystem.Colors.textSecondary)

                                Text(trimmedNotes.isEmpty ? "No notes added yet." : (node.notes ?? ""))
                                    .font(DesignSystem.Typography.body)
                                    .foregroundColor(
                                        trimmedNotes.isEmpty
                                            ? DesignSystem.Colors.textTertiary
                                            : DesignSystem.Colors.textPrimary
                                    )
                                    .padding()
                                    .frame(maxWidth: .infinity, minHeight: 150, alignment: .topLeading)
                                    .background(DesignSystem.Colors.backgroundSecondary)
                                    .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                                    .overlay(
                                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                                            .strokeBorder(DesignSystem.Colors.borderLight, lineWidth: 1)
                                    )
                            }
                        }
                        .padding()
                    }
                } else {
                    ContentUnavailableView(
                        "Topic Deleted",
                        systemImage: "trash",
                        description: Text("This topic is no longer available.")
                    )
                }
            }
            .background(DesignSystem.Colors.background.ignoresSafeArea())
            .inkSlateFormContainer()
            .navigationTitle("View Topic")
            .inlineNavigationTitle()
            .toolbar {
                if let onRequestEdit, MindMapHelpers.isLive(node) {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("Edit") {
                            onRequestEdit()
                        }
                    }
                }

                ToolbarItem(placement: .primaryAction) {
                    Button("Done") {
                        dismiss()
                    }
                    .fontWeight(.semibold)
                }
            }
            .onAppear {
                if !MindMapHelpers.isLive(node) {
                    dismiss()
                }
            }
            .onReceive(
                NotificationCenter.default.publisher(
                    for: .NSManagedObjectContextObjectsDidChange,
                    object: viewContext
                )
            ) { notification in
                guard MindMapHelpers.changeAffectsMindMaps(notification) else { return }
                if !MindMapHelpers.isLive(node) {
                    dismiss()
                }
            }
        }
    }
}

// MARK: - Breadcrumb Navigation

struct BreadcrumbNavigationView: View {
    @ObservedObject var mindMap: MindMap
    let navigationStack: [MindMapNode]
    @ObservedObject var currentNode: MindMapNode
    let onStepUp: () -> Void
    let onNavigateToNode: (Int) -> Void

    private var liveAncestors: [(index: Int, node: MindMapNode)] {
        var seen = Set<NSManagedObjectID>()
        var items: [(index: Int, node: MindMapNode)] = []
        for (index, node) in navigationStack.enumerated() {
            guard MindMapHelpers.isLive(node),
                  node.objectID != currentNode.objectID,
                  seen.insert(node.objectID).inserted else {
                continue
            }
            items.append((index: index, node: node))
        }
        return items
    }

    var body: some View {
        let ancestors = liveAncestors
        let mapTitle = MindMapHelpers.displayTitle(of: mindMap)

        HStack(spacing: 8) {
            Button(action: onStepUp) {
                HStack(spacing: 4) {
                    Image(systemName: "chevron.up")
                        .font(.system(size: 12, weight: .semibold))
                    Text("Up")
                        .font(DesignSystem.Typography.callout)
                        .fontWeight(.medium)
                }
                .foregroundColor(DesignSystem.Colors.accent)
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .background(DesignSystem.Colors.backgroundSecondary)
                .clipShape(Capsule())
                .overlay(
                    Capsule()
                        .strokeBorder(DesignSystem.Colors.borderLight, lineWidth: 1)
                )
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Go up one level")
            .help("Go up to parent topic")

            ScrollViewReader { proxy in
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) {
                        ForEach(ancestors, id: \.node.objectID) { entry in
                            if entry.index > (ancestors.first?.index ?? 0) {
                                Image(systemName: "chevron.right")
                                    .font(.system(size: 11, weight: .medium))
                                    .foregroundColor(DesignSystem.Colors.textTertiary)
                                    .accessibilityHidden(true)
                            }

                            ObservedBreadcrumbNodeItem(
                                node: entry.node,
                                rootFallbackTitle: (entry.node.parent == nil) ? mapTitle : nil,
                                isActive: false,
                                isLast: false
                            ) {
                                onNavigateToNode(entry.index)
                            }
                            .id(entry.node.objectID)
                        }

                        if MindMapHelpers.isLive(currentNode) {
                            if !ancestors.isEmpty {
                                Image(systemName: "chevron.right")
                                    .font(.system(size: 11, weight: .medium))
                                    .foregroundColor(DesignSystem.Colors.textTertiary)
                                    .accessibilityHidden(true)
                            }

                            ObservedBreadcrumbNodeItem(
                                node: currentNode,
                                rootFallbackTitle: (currentNode.parent == nil) ? mapTitle : nil,
                                isActive: true,
                                isLast: true
                            ) {}
                            .id(currentNode.objectID)
                        }
                    }
                    .padding(.vertical, 4)
                }
                .onChange(of: currentNode.objectID) { _, newID in
                    withAnimation(.easeInOut(duration: 0.2)) {
                        proxy.scrollTo(newID, anchor: .trailing)
                    }
                }
                .onAppear {
                    proxy.scrollTo(currentNode.objectID, anchor: .trailing)
                }
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .background(DesignSystem.Colors.background)
        .overlay(
            Rectangle()
                .frame(height: 0.5)
                .foregroundColor(DesignSystem.Colors.border),
            alignment: .bottom
        )
    }
}

private struct ObservedBreadcrumbNodeItem: View {
    @ObservedObject var node: MindMapNode
    let rootFallbackTitle: String?
    let isActive: Bool
    let isLast: Bool
    let onTap: () -> Void

    private var resolvedTitle: String {
        guard MindMapHelpers.isLive(node) else { return rootFallbackTitle ?? "Untitled" }
        if let rootFallbackTitle, MindMapHelpers.isDefaultRootTitle(node.title) {
            return rootFallbackTitle
        }
        return MindMapHelpers.displayTitle(of: node)
    }

    var body: some View {
        BreadcrumbItemView(
            title: resolvedTitle,
            isActive: isActive,
            isLast: isLast,
            onTap: onTap
        )
    }
}

struct BreadcrumbItemView: View {
    let title: String
    let isActive: Bool
    let isLast: Bool
    let onTap: () -> Void

    var body: some View {
        Button(action: onTap) {
            Text(title)
                .font(DesignSystem.Typography.callout)
                .fontWeight(isActive ? .semibold : .medium)
                .foregroundColor(
                    isActive
                        ? DesignSystem.Colors.textPrimary
                        : DesignSystem.Colors.textSecondary
                )
                .lineLimit(1)
                .padding(.horizontal, 8)
                .padding(.vertical, 5)
                .background(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .fill(isActive ? DesignSystem.Colors.backgroundSecondary : Color.clear)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .strokeBorder(
                            isActive ? DesignSystem.Colors.borderLight : Color.clear,
                            lineWidth: 0.75
                        )
                )
        }
        .disabled(isLast)
        .buttonStyle(.plain)
        .accessibilityLabel(isActive ? "\(title), current topic" : "Jump to \(title)")
    }
}
