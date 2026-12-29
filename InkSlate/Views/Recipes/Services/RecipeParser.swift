import Foundation
import NaturalLanguage

struct RecipeParser {
    
    /// Parses a block of text into individual recipe ingredients.
    /// It handles common formats like "1 1/2 cups all-purpose flour"
    static func parseIngredients(from text: String) -> [RecipeIngredientData] {
        let lines = text.components(separatedBy: .newlines)
            .map { stripLeadingBullet($0) }
            .filter { !$0.isEmpty }
            
        return lines.map { parseSingleIngredient($0) }
    }
    
    /// Parses a block of text into steps.
    static func parseSteps(from text: String) -> [RecipeStep] {
        let lines = text.components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespaces) }
        
        // Remove leading numbers or bullets (e.g. "1. ", "- ", "• ", "* ")
        let cleanLines = lines.map { line -> String in
            var cleaned = line
            if let match = cleaned.range(of: #"^(\d+[\.\)]\s*|[-*•]\s*)"#, options: .regularExpression) {
                cleaned.removeSubrange(match)
            }
            return cleaned.trimmingCharacters(in: .whitespaces)
        }
        .filter { !$0.isEmpty }
        
        return cleanLines.map { RecipeStep(instruction: $0) }
    }
    
    static func parseSingleIngredient(_ line: String) -> RecipeIngredientData {
        // Known lowercase units (uppercase "T" -> "tbsp" is checked before lowercasing)
        let units: Set<String> = [
            "cup", "cups", "c",
            "tablespoon", "tablespoons", "tbsp", "tbsps", "tbs",
            "teaspoon", "teaspoons", "tsp", "tsps", "t",
            "ounce", "ounces", "oz",
            "pound", "pounds", "lb", "lbs",
            "gram", "grams", "g",
            "kilogram", "kilograms", "kg",
            "milliliter", "milliliters", "ml",
            "liter", "liters", "l",
            "pint", "pints", "pt",
            "quart", "quarts", "qt",
            "gallon", "gallons", "gal",
            "pinch", "pinches", "dash", "dashes",
            "clove", "cloves", "slice", "slices", "piece", "pieces",
            "whole"
        ]
        
        let stripped = stripLeadingBullet(line)
        var name = normalizeUnicodeFractions(stripped)
        var amount = ""
        var unit = ""
        
        // 1. Extract amount at the beginning
        // Pattern matches numbers like "1", "1/2", "1 1/2", "1.5"
        let amountPattern = #"^(\d+\s+\d+/\d+|\d+/\d+|\d*\.?\d+)"#
        if let range = name.range(of: amountPattern, options: .regularExpression) {
            amount = String(name[range]).trimmingCharacters(in: .whitespaces)
            name.removeSubrange(range)
            name = name.trimmingCharacters(in: .whitespaces)
        }
        
        // 2. Only extract a unit when an amount was parsed (so "Whole milk" isn't split into unit "whole" + "milk")
        if !amount.isEmpty {
            let rawFirstWord = name.components(separatedBy: .whitespaces).first ?? ""
            let cleanFirstWord = rawFirstWord.trimmingCharacters(in: .punctuationCharacters)
            let lowerFirstWord = cleanFirstWord.lowercased()
            
            let matchedUnit: String?
            if cleanFirstWord == "T" {
                matchedUnit = "tbsp"
            } else if units.contains(lowerFirstWord) {
                matchedUnit = lowerFirstWord == "t" ? "tsp" : lowerFirstWord
            } else {
                matchedUnit = nil
            }
            
            if let matchedUnit {
                unit = matchedUnit
                if let unitRange = name.range(of: rawFirstWord, options: [.anchored]) {
                    name.removeSubrange(unitRange)
                    name = name.trimmingCharacters(in: .whitespaces)
                }
            }
        }
        
        // Remove leading connecting word "of"
        if name.lowercased().hasPrefix("of ") {
            name.removeFirst(3)
            name = name.trimmingCharacters(in: .whitespaces)
        }
        
        let fallbackName = stripped.isEmpty ? line.trimmingCharacters(in: .whitespaces) : stripped
        return RecipeIngredientData(
            id: UUID(),
            name: name.isEmpty ? fallbackName : name,
            amount: amount,
            unit: unit
        )
    }

    private static func stripLeadingBullet(_ line: String) -> String {
        var cleaned = line.trimmingCharacters(in: .whitespacesAndNewlines)
        if let bulletRange = cleaned.range(of: #"^[•\-*]\s*"#, options: .regularExpression) {
            cleaned.removeSubrange(bulletRange)
            cleaned = cleaned.trimmingCharacters(in: .whitespaces)
        }
        return cleaned
    }

    private static func normalizeUnicodeFractions(_ text: String) -> String {
        let fractionMap: [Character: String] = [
            "½": "1/2",
            "¼": "1/4",
            "¾": "3/4",
            "⅓": "1/3",
            "⅔": "2/3",
            "⅛": "1/8",
            "⅜": "3/8",
            "⅝": "5/8",
            "⅞": "7/8"
        ]
        var result = ""
        result.reserveCapacity(text.count)
        for ch in text {
            if let replacement = fractionMap[ch] {
                if let last = result.last, last.isNumber {
                    result.append(" ")
                }
                result.append(replacement)
            } else {
                result.append(ch)
            }
        }
        return result
    }
}
