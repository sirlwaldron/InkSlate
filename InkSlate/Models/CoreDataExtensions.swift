import Foundation
import CoreData
import os.log


// MARK: - Video / media links (TikTok, YouTube, etc.)
enum MediaLink {
    /// Trims and adds `https://` when the scheme is missing. Only accepts `http` and `https`
    /// URLs with a non-empty host; rejects other schemes such as `file:`, `tel:`, `javascript:`.
    static func storedString(from raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        let candidate: String
        if let schemeRange = trimmed.range(of: ":") {
            let prefix = String(trimmed[..<schemeRange.lowerBound])
            let rest = trimmed[schemeRange.upperBound...]
            let isValidSchemePrefix = !prefix.isEmpty
                && prefix.first?.isLetter == true
                && prefix.allSatisfy { $0.isLetter || $0.isNumber || $0 == "+" || $0 == "-" || $0 == "." }
            if rest.hasPrefix("//") {
                let lower = prefix.lowercased()
                guard lower == "http" || lower == "https" else { return nil }
                candidate = trimmed
            } else if isValidSchemePrefix && !prefix.contains(".") {
                return nil
            } else {
                candidate = "https://\(trimmed)"
            }
        } else {
            candidate = "https://\(trimmed)"
        }

        guard let components = URLComponents(string: candidate),
              let scheme = components.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              let host = components.host,
              !host.isEmpty else {
            return nil
        }
        return components.url?.absoluteString ?? candidate
    }
    
    static func url(from raw: String?) -> URL? {
        guard let stored = storedString(from: raw ?? ""),
              let url = URL(string: stored),
              let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https" else {
            return nil
        }
        return url
    }
    
    static func displayHost(from raw: String?) -> String? {
        guard let url = url(from: raw) else { return nil }
        return url.host?.replacingOccurrences(of: "www.", with: "") ?? url.absoluteString
    }
}

// MARK: - Notes Extensions
extension Notes {
    var isMarkedAsDeleted: Bool {
        return isMarkedDeleted
    }
    
    var displayTitle: String {
        return title?.isEmpty == false ? title! : "Untitled Note"
    }
    
    var contentPreview: String {
        if let preview = preview?.trimmingCharacters(in: .whitespacesAndNewlines), !preview.isEmpty {
            return preview.count > 100 ? String(preview.prefix(100)) + "..." : preview
        }
        guard let content = content, !content.isEmpty else {
            return "No content"
        }
        let plain = MarkdownSerialization.plainText(from: content)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !plain.isEmpty else {
            return "No content"
        }
        return plain.count > 100 ? String(plain.prefix(100)) + "..." : plain
    }
    
    var formattedCreatedDate: String {
        guard let date = createdDate else { return "Unknown" }
        return date.formatted(date: .abbreviated, time: .shortened)
    }
    
    var formattedModifiedDate: String {
        guard let date = modifiedDate else { return "Unknown" }
        return date.formatted(date: .abbreviated, time: .shortened)
    }
}

// MARK: - Quote Extensions
extension Quote {
    var displayText: String {
        return text?.isEmpty == false ? text! : "No quote text"
    }
    
    var displayAuthor: String {
        return author?.isEmpty == false ? author! : "Unknown"
    }
    
    var displayCategory: String {
        return category?.isEmpty == false ? category! : "Uncategorized"
    }
}

// MARK: - WantToWatchItem Extensions
extension WantToWatchItem {
    var displayTitle: String {
        return title?.isEmpty == false ? title! : "Unknown Title"
    }
    
    var mediaTypeDisplay: String {
        if let category = mediaCategory {
            switch category {
            case "anime": return "Anime"
            case "cartoon": return "TV Show"
            case "tv": return "TV Show"
            case "movie": return "Movie"
            default: return isMovie ? "Movie" : "TV Show"
            }
        }
        return isMovie ? "Movie" : "TV Show"
    }
    
    var category: String {
        if let category = mediaCategory, !category.isEmpty {
            return category
        }
        return isMovie ? "movie" : "tv"
    }

    var watchShelfCategory: String {
        let raw = category
        return raw == "cartoon" ? "tv" : raw
    }
    
    var posterURL: URL? {
        guard let posterPath = posterPath else { return nil }
        return URL(string: "https://image.tmdb.org/t/p/w500\(posterPath)")
    }
    
    var backdropURL: URL? {
        guard let backdropPath = backdropPath else { return nil }
        return URL(string: "https://image.tmdb.org/t/p/w1280\(backdropPath)")
    }
    
    var formattedReleaseDate: String {
        guard let date = releaseDate else { return "TBA" }
        return date.formatted(date: .abbreviated, time: .omitted)
    }
    
    var formattedWatchedDate: String {
        guard let date = watchedDate else { return "Not watched" }
        return date.formatted(date: .abbreviated, time: .omitted)
    }
}

// MARK: - Recipe Extensions
extension Recipe {
    var displayName: String {
        return name?.isEmpty == false ? name! : "Untitled Recipe"
    }
    
    var totalTimeInMinutes: Int {
        return Int(prepTime) + Int(cookTime)
    }
    
    var formattedTotalTime: String {
        let total = totalTimeInMinutes
        if total < 60 {
            return "\(total) min"
        } else {
            let hours = total / 60
            let minutes = total % 60
            return minutes > 0 ? "\(hours)h \(minutes)m" : "\(hours)h"
        }
    }
    
    var difficultyDisplay: String {
        return difficulty?.capitalized ?? "Easy"
    }
}

// MARK: - Place Extensions
extension Place {
    var displayName: String {
        return name?.isEmpty == false ? name! : "Unnamed Place"
    }
    
    var fullAddress: String {
        var components: [String] = []
        
        if let address = address, !address.isEmpty {
            components.append(address)
        }
        if let city = city, !city.isEmpty {
            components.append(city)
        }
        if let state = state, !state.isEmpty {
            components.append(state)
        }
        if let postalCode = postalCode, !postalCode.isEmpty {
            components.append(postalCode)
        }
        if let country = country, !country.isEmpty {
            components.append(country)
        }
        
        return components.joined(separator: ", ")
    }
    
    var ratingDisplay: String {
        let effectiveRating = overallRating > 0 ? overallRating : rating
        guard effectiveRating > 0 else { return "" }
        return "\(effectiveRating)/10"
    }
    
    var visitStatus: String {
        return isVisited ? "Visited" : "Not Visited"
    }
}

// MARK: - JournalEntry Extensions
extension JournalEntry {
    var displayTitle: String {
        return title?.isEmpty == false ? title! : "Untitled Entry"
    }
    
    var wordCount: Int {
        guard let content = content, !content.isEmpty else { return 0 }
        var count = 0
        var inWord = false
        for scalar in content.unicodeScalars {
            if CharacterSet.whitespacesAndNewlines.contains(scalar) {
                inWord = false
            } else if !inWord {
                inWord = true
                count += 1
            }
        }
        return count
    }
    
    var formattedDate: String {
        guard let date = createdDate else { return "Unknown" }
        return date.formatted(date: .complete, time: .omitted)
    }
}

// MARK: - JournalBook Extensions
extension JournalBook {
    var displayTitle: String {
        return title?.isEmpty == false ? title! : "Untitled Journal"
    }
    
    var entryCount: Int {
        return entries?.count ?? 0
    }
}

// MARK: - TodoTask Extensions
extension TodoTask {
    var displayTitle: String {
        return title?.isEmpty == false ? title! : "Untitled Task"
    }
    
    var priorityDisplay: String {
        return priority?.capitalized ?? "Medium"
    }
    
    var formattedDueDate: String {
        guard let date = dueDate else { return "No due date" }
        return date.formatted(date: .abbreviated, time: .omitted)
    }
    
    var formattedCompletedDate: String {
        guard let date = completedDate else { return "Not completed" }
        return date.formatted(date: .abbreviated, time: .omitted)
    }
}

// MARK: - TodoTab Extensions
extension TodoTab {
    var displayName: String {
        return name?.isEmpty == false ? name! : "Untitled Tab"
    }
    
    var taskCount: Int {
        return tasks?.count ?? 0
    }
    
    var completedTaskCount: Int {
        return tasks?.filter { ($0 as? TodoTask)?.isCompleted == true }.count ?? 0
    }
}

// MARK: - BudgetItem Extensions
extension BudgetItem {
    var displayName: String {
        return name?.isEmpty == false ? name! : "Untitled Item"
    }
    
    var formattedAmount: String {
        let safeAmount = amount.isFinite ? amount : 0
        return Decimal(safeAmount).formatted(.currency(code: Locale.current.currency?.identifier ?? "USD"))
    }
    
    var formattedDate: String {
        guard let date = date else { return "No date" }
        return date.formatted(date: .abbreviated, time: .omitted)
    }
}

// MARK: - BudgetSubcategory Extensions
extension BudgetSubcategory {
    var displayName: String {
        return name?.isEmpty == false ? name! : "Untitled Subcategory"
    }
    
    var formattedBudgetAmount: String {
        let safeAmount = budgetAmount.isFinite ? budgetAmount : 0
        return Decimal(safeAmount).formatted(.currency(code: Locale.current.currency?.identifier ?? "USD"))
    }
    
    var itemCount: Int {
        return items?.count ?? 0
    }
}

// MARK: - BudgetCategory Extensions
extension BudgetCategory {
    var displayName: String {
        return name?.isEmpty == false ? name! : "Untitled Category"
    }
    
    var subcategoryCount: Int {
        return subcategories?.count ?? 0
    }
}

// MARK: - MindMap Extensions
extension MindMap {
    var displayTitle: String {
        return title?.isEmpty == false ? title! : "Untitled Mind Map"
    }
    
    /// `rootNodes` really holds every node of the map (child nodes are linked to the map too, so
    /// search works), and an NSSet has no stable order. The real root is the node without a parent;
    /// if sync produced several, the oldest one wins so every device picks the same one.
    var primaryRootNode: MindMapNode? {
        let all = (rootNodes?.allObjects as? [MindMapNode]) ?? []
        let roots = all.filter { $0.parent == nil && !$0.isDeleted }
        return roots.min { a, b in
            let da = a.createdDate ?? .distantFuture
            let db = b.createdDate ?? .distantFuture
            if da != db { return da < db }
            return (a.id?.uuidString ?? "") < (b.id?.uuidString ?? "")
        }
    }

    /// Unique nodes in the map. Every node is in `rootNodes`, so summing per-root subtree counts
    /// counted each node once per ancestor.
    var nodeCount: Int {
        var seen = Set<NSManagedObjectID>()
        var pending = (rootNodes?.allObjects as? [MindMapNode]) ?? []
        while let node = pending.popLast() {
            guard seen.insert(node.objectID).inserted else { continue }
            pending.append(contentsOf: (node.children?.allObjects as? [MindMapNode]) ?? [])
        }
        return seen.count
    }
}

// MARK: - MindMapNode Extensions
extension MindMapNode {
    var displayTitle: String {
        return title?.isEmpty == false ? title! : "New Node"
    }
    
    var childCount: Int {
        return children?.count ?? 0
    }
    
    var depthLevel: Int {
        return Int(ring)
    }
}

// MARK: - CloudKit Sync Helpers
protocol CloudKitSyncable {
    var id: UUID? { get set }
    var createdDate: Date? { get set }
    var modifiedDate: Date? { get set }
}

extension NSManagedObject {
    func ensureCloudKitMetadata() {
        if entity.attributesByName["id"] != nil, value(forKey: "id") == nil {
            setValue(UUID(), forKey: "id")
        }

        if entity.attributesByName["createdDate"] != nil, value(forKey: "createdDate") == nil {
            setValue(Date(), forKey: "createdDate")
        }

        if entity.attributesByName["modifiedDate"] != nil, value(forKey: "modifiedDate") == nil {
            setValue(Date(), forKey: "modifiedDate")
        }
    }

    /// Updates `modifiedDate` only when at least one non-relationship, non-metadata attribute
    /// actually changed, avoiding spurious timestamps on inverse-relationship maintenance.
    func stampModifiedDateIfContentChanged() {
        guard entity.attributesByName["modifiedDate"] != nil else { return }
        let changed = changedValues()
        guard !changed.isEmpty else { return }
        let hasContentAttributeChange = changed.keys.contains { key in
            entity.attributesByName[key] != nil
                && key != "modifiedDate"
                && key != "createdDate"
                && key != "id"
        }
        if hasContentAttributeChange {
            setValue(Date(), forKey: "modifiedDate")
        }
    }
}

// MARK: - MindMap CloudKit Helpers
extension MindMap {
    func initializeForCloudKit() {
        if id == nil { id = UUID() }
        if createdDate == nil { createdDate = Date() }
        modifiedDate = Date()
    }
}

extension MindMapNode {
    func initializeForCloudKit() {
        if id == nil { id = UUID() }
        if createdDate == nil { createdDate = Date() }
        modifiedDate = Date()
    }
}

// MARK: - Context Save Helper
extension NSManagedObjectContext {
    func saveWithCloudKitSync() throws {
        for object in insertedObjects {
            object.ensureCloudKitMetadata()
        }

        for object in updatedObjects {
            object.stampModifiedDateIfContentChanged()
        }

        guard hasChanges else { return }
        try save()
    }

    func saveQuietly(module: String = "InkSlate") {
        guard hasChanges else { return }
        for object in insertedObjects {
            object.ensureCloudKitMetadata()
        }
        for object in updatedObjects {
            object.stampModifiedDateIfContentChanged()
        }
        do {
            try save()
        } catch {
            Logger(subsystem: "com.lucas.InkSlateNew", category: "CoreData")
                .error("saveQuietly failed in \(module, privacy: .public): \(error.localizedDescription, privacy: .public)")
            ErrorHandlingService.shared.reportSaveFailure(error, module: module)
        }
    }
}
