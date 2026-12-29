import Foundation

// MARK: - Enums
enum SortBy: String, CaseIterable {
    case title = "title"
    case creationDate = "creationDate"
    case modificationDate = "modificationDate"
    case pin = "pin"

    static func fromProjectSettings(_ raw: String?) -> SortBy {
        switch raw {
        case "creationDate", "createdDate": return .creationDate
        case "title": return .title
        case "pin": return .pin
        default: return .modificationDate
        }
    }

    var projectSettingsValue: String {
        switch self {
        case .modificationDate: return "modifiedDate"
        case .creationDate: return "creationDate"
        case .title: return "title"
        case .pin: return "pin"
        }
    }
}

enum SortDirection: String, CaseIterable {
    case ascending = "ascending"
    case descending = "descending"

    static func fromProjectSettings(_ raw: String?) -> SortDirection {
        raw == "ascending" ? .ascending : .descending
    }
}
