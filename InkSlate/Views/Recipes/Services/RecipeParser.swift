import Foundation

struct RecipeParser {
    // MARK: - Precompiled Regular Expressions

    private static let leadingStepMarkerRegex = try! NSRegularExpression(
        pattern: #"^(?:\d+[\.\)]\s*|[-*•]\s*)"#,
        options: []
    )
    private static let leadingBulletRegex = try! NSRegularExpression(
        pattern: #"^[•\-*]\s*"#,
        options: []
    )
    private static let commaDecimalRegex = try! NSRegularExpression(
        pattern: #"(?<!\d)(\d+),(\d{1,2})(?!\d)"#,
        options: []
    )
    private static let leadingAmountRegex = try! NSRegularExpression(
        pattern: #"^(?:\d+\s+\d+/\d+|\d+/\d+|\d+\.\d+|\.\d+|\d+)(?:\s*(?:-|–|—|\bto\b)\s*(?:\d+\s+\d+/\d+|\d+/\d+|\d+\.\d+|\.\d+|\d+))?(?!-[a-zA-Z])"#,
        options: [.caseInsensitive]
    )
    private static let multiWordUnitRegex = try! NSRegularExpression(
        pattern: #"^(?:fl\.?\s+oz\.?|fluid\s+ounces?)(?=\s|$|[.,;)])"#,
        options: [.caseInsensitive]
    )
    private static let hoursAndMinutesRegex = try! NSRegularExpression(
        pattern: #"\b(\d+)\s*(?:hours?|hrs?)\s*(?:and\s*)?(\d+)\s*(?:minutes?|mins?)\b"#,
        options: [.caseInsensitive]
    )
    private static let hoursOnlyRegex = try! NSRegularExpression(
        pattern: #"\b(\d+\s+\d+/\d+|\d+/\d+|\d+\.\d+|\d+)(?:\s*(?:-|–|—|\bto\b)\s*(?:\d+\s+\d+/\d+|\d+/\d+|\d+\.\d+|\d+))?\s*(?:hours?|hrs?)\b"#,
        options: [.caseInsensitive]
    )
    private static let minutesOnlyRegex = try! NSRegularExpression(
        pattern: #"\b(\d+)(?:\s*(?:-|–|—|\bto\b)\s*\d+)?\s*(?:minutes?|mins?)\b"#,
        options: [.caseInsensitive]
    )

    private static let knownUnits: Set<String> = [
        "cup", "cups", "c",
        "tablespoon", "tablespoons", "tbsp", "tbsps", "tbs",
        "teaspoon", "teaspoons", "tsp", "tsps", "t",
        "ounce", "ounces", "oz",
        "pound", "pounds", "lb", "lbs",
        "gram", "grams", "g",
        "kilogram", "kilograms", "kg",
        "milliliter", "milliliters", "ml",
        "liter", "liters", "l",
        "pint", "pints", "pt", "pts",
        "quart", "quarts", "qt", "qts",
        "gallon", "gallons", "gal", "gals",
        "pinch", "pinches", "dash", "dashes", "drop", "drops",
        "clove", "cloves", "slice", "slices", "piece", "pieces", "pcs",
        "can", "cans", "jar", "jars", "bunch", "bunches", "head", "heads",
        "stalk", "stalks", "sprig", "sprigs", "stick", "sticks",
        "package", "packages", "pkg", "pkgs", "packet", "packets",
        "bag", "bags", "box", "boxes", "bottle", "bottles",
        "whole"
    ]

    private static let unicodeFractionMap: [Character: String] = [
        "½": "1/2",
        "¼": "1/4",
        "¾": "3/4",
        "⅓": "1/3",
        "⅔": "2/3",
        "⅛": "1/8",
        "⅜": "3/8",
        "⅝": "5/8",
        "⅞": "7/8",
        "⅕": "1/5",
        "⅖": "2/5",
        "⅗": "3/5",
        "⅘": "4/5",
        "⅙": "1/6",
        "⅚": "5/6",
        "⅐": "1/7",
        "⅑": "1/9",
        "⅒": "1/10"
    ]

    /// Parses a block of text into individual recipe ingredients.
    /// Handles formats like "1 1/2 cups all-purpose flour", "2-3 tbsp olive oil", "½ tsp salt", "1,5 kg potatoes".
    static func parseIngredients(from text: String) -> [RecipeIngredientData] {
        let lines = text.components(separatedBy: .newlines)
            .map { stripLeadingBullet($0) }
            .filter { !$0.isEmpty }
        return lines.map { parseSingleIngredient($0) }
    }

    /// Parses a block of text into cooking steps and automatically extracts embedded timer durations.
    static func parseSteps(from text: String) -> [RecipeStep] {
        let lines = text.components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespaces) }

        let cleanLines = lines.map { line -> String in
            let cleaned = removingFirstMatch(of: leadingStepMarkerRegex, in: line)
            return cleaned.trimmingCharacters(in: .whitespaces)
        }
        .filter { !$0.isEmpty }

        return cleanLines.map { instruction in
            RecipeStep(instruction: instruction, timerMinutes: extractTimerMinutes(from: instruction))
        }
    }

    /// Extracts an embedded duration in minutes (e.g. "bake 25 minutes", "simmer for 10 min", "1 hour 30 minutes").
    static func extractTimerMinutes(from instruction: String) -> Int? {
        let normalized = normalizeAmountText(instruction)
        let nsText = normalized as NSString
        let fullRange = NSRange(location: 0, length: nsText.length)

        if let match = hoursAndMinutesRegex.firstMatch(in: normalized, options: [], range: fullRange),
           match.numberOfRanges >= 3 {
            let hours = Int(nsText.substring(with: match.range(at: 1))) ?? 0
            let mins = Int(nsText.substring(with: match.range(at: 2))) ?? 0
            let total = hours * 60 + mins
            if total > 0 {
                return min(720, total)
            }
        }

        if let match = hoursOnlyRegex.firstMatch(in: normalized, options: [], range: fullRange),
           match.numberOfRanges >= 2 {
            let hoursToken = nsText.substring(with: match.range(at: 1))
            if let hoursValue = RecipeService.parseAmountString(hoursToken), hoursValue > 0 {
                let total = Int((hoursValue * 60.0).rounded())
                if total > 0 {
                    return min(720, total)
                }
            }
        }

        if let match = minutesOnlyRegex.firstMatch(in: normalized, options: [], range: fullRange),
           match.numberOfRanges >= 2 {
            let minutesToken = nsText.substring(with: match.range(at: 1))
            if let mins = Int(minutesToken), mins > 0 {
                return min(720, mins)
            }
        }

        return nil
    }

    static func parseSingleIngredient(_ line: String) -> RecipeIngredientData {
        let stripped = stripLeadingBullet(line)
        var name = normalizeAmountText(stripped)
        var amount = ""
        var unit = ""

        // 1. Extract leading numeric amount or range (e.g. "1 1/2", "2-3", "1 1/2 to 2", "1.5")
        let fullRange = NSRange(name.startIndex..<name.endIndex, in: name)
        if let match = leadingAmountRegex.firstMatch(in: name, options: [], range: fullRange),
           let swiftRange = Range(match.range, in: name) {
            amount = String(name[swiftRange]).trimmingCharacters(in: .whitespaces)
            name.removeSubrange(swiftRange)
            name = name.trimmingCharacters(in: .whitespaces)
        }

        // 2. Only extract a unit when an amount was parsed (so "Whole milk" isn't split into unit "whole" + "milk")
        if !amount.isEmpty {
            let unitRange = NSRange(name.startIndex..<name.endIndex, in: name)
            if let multiMatch = multiWordUnitRegex.firstMatch(in: name, options: [], range: unitRange),
               let swiftRange = Range(multiMatch.range, in: name) {
                unit = "fl oz"
                name.removeSubrange(swiftRange)
                name = name.trimmingCharacters(in: .whitespaces)
            } else {
                let rawFirstWord = name.components(separatedBy: .whitespaces).first ?? ""
                let cleanFirstWord = rawFirstWord.trimmingCharacters(in: .punctuationCharacters)
                let lowerFirstWord = cleanFirstWord.lowercased()

                let matchedUnit: String?
                if cleanFirstWord == "T" {
                    matchedUnit = "tbsp"
                } else if knownUnits.contains(lowerFirstWord) {
                    matchedUnit = lowerFirstWord == "t" ? "tsp" : lowerFirstWord
                } else {
                    matchedUnit = nil
                }

                if let matchedUnit {
                    unit = matchedUnit
                    if let wordRange = name.range(of: rawFirstWord, options: [.anchored]) {
                        name.removeSubrange(wordRange)
                        name = name.trimmingCharacters(in: .whitespaces)
                    }
                }
            }
        }

        // Remove leading connecting word "of"
        if name.lowercased().hasPrefix("of ") {
            name.removeFirst(3)
            name = name.trimmingCharacters(in: .whitespaces)
        }

        // Avoid duplicating amount + unit into name when a line contains only a quantity (e.g. "2 cups").
        if name.isEmpty {
            let fallbackName = stripped.isEmpty ? line.trimmingCharacters(in: .whitespacesAndNewlines) : stripped
            return RecipeIngredientData(
                id: UUID(),
                name: fallbackName,
                amount: "",
                unit: ""
            )
        }

        return RecipeIngredientData(
            id: UUID(),
            name: name,
            amount: amount,
            unit: unit
        )
    }

    /// Normalizes Unicode fractions, fraction slashes, non-breaking spaces, and European comma decimals.
    static func normalizeAmountText(_ text: String) -> String {
        let spaceNormalized = text
            .replacingOccurrences(of: "\u{00A0}", with: " ")
            .replacingOccurrences(of: "\u{2007}", with: " ")
            .replacingOccurrences(of: "\u{202F}", with: " ")
            .replacingOccurrences(of: "\u{2044}", with: "/")
            .replacingOccurrences(of: "\u{2215}", with: "/")

        var expanded = ""
        expanded.reserveCapacity(spaceNormalized.count + 8)
        let chars = Array(spaceNormalized)
        for index in chars.indices {
            let ch = chars[index]
            if let replacement = unicodeFractionMap[ch] {
                if let last = expanded.last, last.isNumber {
                    expanded.append(" ")
                }
                expanded.append(replacement)
                if index + 1 < chars.count, chars[index + 1].isLetter {
                    expanded.append(" ")
                }
            } else {
                expanded.append(ch)
            }
        }

        let range = NSRange(expanded.startIndex..<expanded.endIndex, in: expanded)
        return commaDecimalRegex.stringByReplacingMatches(
            in: expanded,
            options: [],
            range: range,
            withTemplate: "$1.$2"
        )
    }

    private static func stripLeadingBullet(_ line: String) -> String {
        let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
        return removingFirstMatch(of: leadingBulletRegex, in: trimmed)
            .trimmingCharacters(in: .whitespaces)
    }

    private static func removingFirstMatch(of regex: NSRegularExpression, in text: String) -> String {
        let range = NSRange(text.startIndex..<text.endIndex, in: text)
        guard let match = regex.firstMatch(in: text, options: [], range: range),
              let swiftRange = Range(match.range, in: text) else {
            return text
        }
        var copy = text
        copy.removeSubrange(swiftRange)
        return copy
    }
}
