import Foundation

struct BudgetDefaultCategorySpec {
    let name: String
    let icon: String
    let color: String
    let subcategories: [(name: String, icon: String)]
}

enum BudgetDefaultSubcategories {
    static let availableCategoryIcons: [String] = [
        "dollarsign.circle",
        "house.fill",
        "car.fill",
        "cart.fill",
        "fork.knife",
        "banknote.fill",
        "doc.plaintext.fill",
        "tv.fill",
        "graduationcap.fill",
        "cross.case.fill",
        "gift.fill",
        "sparkles",
        "airplane",
        "pawprint.fill",
        "ellipsis.circle.fill"
    ]

    static let availableCategoryColors: [String] = [
        "#8B4513",
        "#2196F3",
        "#FF9800",
        "#4CAF50",
        "#E91E63",
        "#9C27B0",
        "#00BCD4",
        "#3F51B5",
        "#F44336",
        "#FF5722",
        "#607D8B"
    ]

    static let availableSubcategoryIcons: [String] = [
        "tag",
        "cart.fill",
        "fork.knife",
        "house.fill",
        "bolt.fill",
        "car.fill",
        "bus.fill",
        "fuelpump.fill",
        "phone.fill",
        "wifi",
        "shield.fill",
        "creditcard.fill",
        "banknote.fill",
        "doc.plaintext.fill",
        "bag.fill",
        "person.fill",
        "gift.fill",
        "ticket.fill",
        "gamecontroller.fill",
        "tv.fill",
        "music.note",
        "star.fill",
        "heart.fill",
        "cross.case.fill",
        "graduationcap.fill",
        "airplane",
        "figure.walk",
        "pawprint.fill",
        "wrench.and.screwdriver.fill",
        "sparkles"
    ]

    static let defaultCategories: [BudgetDefaultCategorySpec] = [
        BudgetDefaultCategorySpec(
            name: "🏠 Housing",
            icon: "house.fill",
            color: "#2196F3",
            subcategories: [
                ("Rent / Mortgage", "house.fill"),
                ("Utilities", "bolt.fill")
            ]
        ),
        BudgetDefaultCategorySpec(
            name: "🍽️ Food",
            icon: "fork.knife",
            color: "#4CAF50",
            subcategories: [
                ("Groceries", "cart.fill"),
                ("Dining Out", "fork.knife")
            ]
        ),
        BudgetDefaultCategorySpec(
            name: "🚗 Transportation",
            icon: "car.fill",
            color: "#8B4513",
            subcategories: [
                ("Fuel / Gas", "fuelpump.fill"),
                ("Car / Transit", "car.fill")
            ]
        ),
        BudgetDefaultCategorySpec(
            name: "🧾 Bills",
            icon: "doc.plaintext.fill",
            color: "#FF9800",
            subcategories: [
                ("Phone", "phone.fill"),
                ("Internet", "wifi"),
                ("Insurance", "shield.fill")
            ]
        ),
        BudgetDefaultCategorySpec(
            name: "🛍️ Shopping",
            icon: "cart.fill",
            color: "#FF5722",
            subcategories: [
                ("Household", "bag.fill"),
                ("Personal", "person.fill")
            ]
        ),
        BudgetDefaultCategorySpec(
            name: "💰 Savings",
            icon: "banknote.fill",
            color: "#E91E63",
            subcategories: [
                ("Emergency Fund", "cross.case.fill"),
                ("Goals", "star.fill")
            ]
        ),
        BudgetDefaultCategorySpec(
            name: "🎉 Fun",
            icon: "sparkles",
            color: "#9C27B0",
            subcategories: [
                ("Entertainment", "ticket.fill"),
                ("Hobbies", "gamecontroller.fill")
            ]
        ),
        BudgetDefaultCategorySpec(
            name: "📺 Subscriptions",
            icon: "tv.fill",
            color: "#00BCD4",
            subcategories: [
                ("Netflix", "tv.fill"),
                ("Hulu", "tv.fill"),
                ("Disney+", "tv.fill"),
                ("Max", "tv.fill"),
                ("Prime Video", "tv.fill"),
                ("Apple TV+", "tv.fill"),
                ("Paramount+", "tv.fill"),
                ("Peacock", "tv.fill"),
                ("YouTube Premium", "tv.fill"),
                ("Spotify", "music.note"),
                ("Crunchyroll", "tv.fill"),
                ("ESPN+", "tv.fill")
            ]
        ),
        BudgetDefaultCategorySpec(
            name: "📝 Misc",
            icon: "ellipsis.circle.fill",
            color: "#607D8B",
            subcategories: [
                ("General", "tag")
            ]
        )
    ]

    static let defaults: [String: [String]] = Dictionary(
        uniqueKeysWithValues: defaultCategories.map { spec in
            (spec.name, spec.subcategories.map(\.name))
        }
    )

    static func subcategories(for categoryName: String) -> [String] {
        let trimmed = categoryName.trimmingCharacters(in: .whitespacesAndNewlines)
        if let exact = defaults[trimmed] {
            return exact
        }
        return defaultCategories.first {
            $0.name.caseInsensitiveCompare(trimmed) == .orderedSame
        }?.subcategories.map(\.name) ?? []
    }
}
