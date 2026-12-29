import Foundation
import CoreData
import os

private let recipeServiceLog = Logger(subsystem: "com.lucas.InkSlateNew", category: "RecipeService")


enum RecipeServiceError: LocalizedError {
    case invalidAmount
    case parseError(String)
    
    var errorDescription: String? {
        switch self {
        case .invalidAmount:
            return "Invalid amount format"
        case .parseError(let message):
            return "Parse error: \(message)"
        }
    }
}

struct RecipeService {
    // MARK: - Amount Parsing & Culinary Formatting

    private static let maxValidAmount: Double = 1_000_000_000

    private static let amountRangeRegex = try! NSRegularExpression(
        pattern: #"^(.+?)\s*(-|–|—|\bto\b)\s*(.+)$"#,
        options: [.caseInsensitive]
    )

    private static let nonScalableUnits: Set<String> = [
        "pinch", "pinches",
        "dash", "dashes",
        "to taste", "taste",
        "as needed", "optional",
        "for garnish", "garnish",
        "for serving", "splash", "drizzle"
    ]

    private static let culinaryFractions: [(value: Double, glyph: String)] = [
        (1.0 / 8.0, "⅛"),
        (1.0 / 4.0, "¼"),
        (1.0 / 3.0, "⅓"),
        (3.0 / 8.0, "⅜"),
        (1.0 / 2.0, "½"),
        (5.0 / 8.0, "⅝"),
        (2.0 / 3.0, "⅔"),
        (3.0 / 4.0, "¾"),
        (7.0 / 8.0, "⅞")
    ]

    static func parseAmountString(_ text: String) -> Double? {
        let normalized = RecipeParser.normalizeAmountText(text)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !normalized.isEmpty else { return nil }

        if let single = parseSingleNumericAmount(normalized) {
            return single
        }
        if let range = parseAmountRange(normalized) {
            return range.low
        }
        return nil
    }

    private static func parseSingleNumericAmount(_ trimmed: String) -> Double? {
        guard !trimmed.isEmpty else { return nil }

        if let value = Double(trimmed) {
            guard value.isFinite, value >= 0, value < maxValidAmount else { return nil }
            return value
        }

        let components = trimmed.split(whereSeparator: { $0.isWhitespace })
        if components.count == 2,
           let whole = Double(components[0]),
           whole.isFinite, whole >= 0, whole < maxValidAmount,
           let fraction = parseFraction(String(components[1])) {
            let total = whole + fraction
            guard total.isFinite, total >= 0, total < maxValidAmount else { return nil }
            return total
        }

        return parseFraction(trimmed)
    }

    private static func parseAmountRange(_ text: String) -> (low: Double, high: Double, separator: String)? {
        let normalized = RecipeParser.normalizeAmountText(text)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !normalized.isEmpty else { return nil }

        let nsText = normalized as NSString
        let fullRange = NSRange(location: 0, length: nsText.length)
        guard let match = amountRangeRegex.firstMatch(in: normalized, options: [], range: fullRange),
              match.numberOfRanges >= 4 else {
            return nil
        }

        let lhsText = nsText.substring(with: match.range(at: 1)).trimmingCharacters(in: .whitespaces)
        let sepText = nsText.substring(with: match.range(at: 2)).trimmingCharacters(in: .whitespaces)
        let rhsText = nsText.substring(with: match.range(at: 3)).trimmingCharacters(in: .whitespaces)

        guard let low = parseSingleNumericAmount(lhsText),
              let high = parseSingleNumericAmount(rhsText) else {
            return nil
        }
        let separator = sepText.lowercased() == "to" ? " to " : "–"
        return (low, high, separator)
    }

    private static func parseFraction(_ text: String) -> Double? {
        let parts = text.split(separator: "/")
        guard parts.count == 2,
              let numerator = Double(parts[0].trimmingCharacters(in: .whitespaces)),
              let denominator = Double(parts[1].trimmingCharacters(in: .whitespaces)),
              numerator.isFinite, denominator.isFinite,
              denominator != 0 else {
            return nil
        }
        let value = numerator / denominator
        guard value.isFinite, value >= 0, value < maxValidAmount else { return nil }
        return value
    }

    /// Formats a positive culinary quantity using crisp Unicode fractions (⅛, ¼, ⅓, ½, ⅔, ¾)
    /// and clean trimmed decimals with no ugly trailing zeros.
    static func formatCulinaryAmount(_ value: Double) -> String {
        guard value.isFinite, value > 0, value < maxValidAmount else {
            return ""
        }

        let whole = floor(value)
        let fraction = value - whole
        let tolerance = 0.02

        if fraction < tolerance {
            if whole >= 1 {
                return String(Int(whole))
            }
            return formatTrimmedDecimal(value)
        }

        if 1.0 - fraction < tolerance {
            return String(Int(whole) + 1)
        }

        var bestMatch: (diff: Double, glyph: String)?
        for candidate in culinaryFractions {
            let diff = abs(fraction - candidate.value)
            if diff <= tolerance, bestMatch == nil || diff < bestMatch!.diff {
                bestMatch = (diff, candidate.glyph)
            }
        }

        if let bestMatch {
            if whole >= 1 {
                return "\(Int(whole)) \(bestMatch.glyph)"
            }
            return bestMatch.glyph
        }

        return formatTrimmedDecimal(value)
    }

    private static func formatTrimmedDecimal(_ value: Double) -> String {
        var formatted = String(format: "%.2f", value)
        while formatted.contains(".") && (formatted.hasSuffix("0") || formatted.hasSuffix(".")) {
            formatted.removeLast()
        }
        if formatted == "0" && value > 0 {
            return String(format: "%.3f", value)
                .replacingOccurrences(of: #"0+$"#, with: "", options: .regularExpression)
        }
        return formatted
    }

    private static func isNonScalable(amount: String, unit: String) -> Bool {
        let lowerUnit = unit.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if !lowerUnit.isEmpty && nonScalableUnits.contains(lowerUnit) {
            return true
        }
        let lowerAmount = amount.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if !lowerAmount.isEmpty {
            if nonScalableUnits.contains(lowerAmount) { return true }
            if lowerAmount.contains("to taste") || lowerAmount.contains("pinch") || lowerAmount.contains("dash") {
                return true
            }
        }
        return false
    }

    static func scaledAmountString(for ingredient: RecipeIngredient, multiplier: Double) -> String {
        let rawAmount = ingredient.rawAmountString
        let unit = ingredient.unit ?? ""
        guard !rawAmount.isEmpty,
              !isNonScalable(amount: rawAmount, unit: unit) else {
            return rawAmount
        }
        guard multiplier != 1.0, multiplier.isFinite, multiplier > 0 else {
            return rawAmount
        }

        if let range = parseAmountRange(rawAmount) {
            let scaledLow = range.low * multiplier
            let scaledHigh = range.high * multiplier
            guard scaledLow.isFinite, scaledHigh.isFinite,
                  scaledLow >= 0, scaledHigh >= 0,
                  scaledHigh < maxValidAmount else {
                return rawAmount
            }
            let lowStr = formatCulinaryAmount(scaledLow)
            let highStr = formatCulinaryAmount(scaledHigh)
            if !lowStr.isEmpty && !highStr.isEmpty {
                return "\(lowStr)\(range.separator)\(highStr)"
            }
            return rawAmount
        }

        let normalized = RecipeParser.normalizeAmountText(rawAmount)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard let baseAmount = parseSingleNumericAmount(normalized) else {
            return rawAmount
        }
        let scaled = baseAmount * multiplier
        guard scaled.isFinite, scaled >= 0, scaled < maxValidAmount else {
            return rawAmount
        }
        return formatCulinaryAmount(scaled)
    }

    // MARK: - Smart Shopping Category Inference

    static func inferredShoppingCategory(for ingredientName: String) -> ShoppingCategory {
        let name = ingredientName.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !name.isEmpty else { return .general }

        func matchesAny(_ terms: [String]) -> Bool {
            for term in terms {
                if name == term || name.contains(term) {
                    return true
                }
            }
            return false
        }

        // 1. Frozen qualifier takes priority (e.g. "frozen berries", "frozen peas")
        if matchesAny(["frozen", "ice cream", "sorbet", "gelato", "edamame", "popsicle"]) {
            return .frozen
        }

        // 2. Pantry staples & spices/oils/sauces/broths checked before produce/meat/dairy
        // so "garlic powder", "olive oil", "chicken broth", "peanut butter", "coconut milk" categorize accurately.
        if matchesAny([
            "powder", "dried", "seasoning", "spice", "flakes", "extract",
            "olive oil", "vegetable oil", "canola oil", "sesame oil", "coconut oil", "avocado oil", "cooking oil", "oil",
            "vinegar", "soy sauce", "tamari", "fish sauce", "worcestershire", "hot sauce", "sriracha",
            "ketchup", "mustard", "mayo", "mayonnaise", "bbq sauce", "teriyaki", "hoisin", "oyster sauce",
            "tomato paste", "tomato sauce", "crushed tomato", "diced tomato", "marinara", "salsa", "pesto",
            "broth", "stock", "bouillon", "coconut milk", "condensed milk", "evaporated milk",
            "peanut butter", "almond butter", "cashew butter", "tahini", "nutella", "jam", "jelly", "marmalade",
            "flour", "sugar", "salt", "peppercorn", "black pepper", "white pepper", "cayenne",
            "paprika", "cumin", "turmeric", "cinnamon", "nutmeg", "cardamom", "coriander",
            "oregano", "curry", "garam masala", "bay leaf", "bay leaves", "saffron", "allspice", "cloves",
            "honey", "maple syrup", "syrup", "molasses", "agave", "vanilla",
            "baking soda", "baking powder", "yeast", "cornstarch", "arrowroot", "gelatin", "cocoa", "chocolate",
            "pasta", "spaghetti", "penne", "macaroni", "fusilli", "linguine", "fettuccine", "rigatoni", "noodle", "ramen",
            "rice", "quinoa", "oats", "oatmeal", "couscous", "barley", "farro", "bulgur", "polenta", "cornmeal",
            "lentil", "chickpea", "garbanzo", "black bean", "kidney bean", "pinto bean", "cannellini", "beans",
            "almond", "walnut", "pecan", "cashew", "peanut", "pistachio", "pine nut", "hazelnut",
            "sesame", "chia", "flax", "sunflower seed", "pumpkin seed", "raisin", "caper", "olive", "pickle", "anchovy paste"
        ]) {
            return .pantry
        }

        // 3. Bakery
        if matchesAny([
            "bread", "baguette", "sourdough", "brioche", "ciabatta", "bun", "roll", "bagel",
            "tortilla", "pita", "naan", "flatbread", "croissant", "muffin", "english muffin",
            "pie crust", "pizza dough", "puff pastry", "phyllo", "breadcrumb", "panko", "crouton", "biscuit"
        ]) {
            return .bakery
        }

        // 4. Beverages
        if matchesAny([
            "water", "soda", "cola", "juice", "coffee", "espresso", "tea", "matcha",
            "wine", "beer", "cider", "kombucha", "lemonade", "champagne", "prosecco",
            "bourbon", "whiskey", "rum", "vodka", "gin", "tequila", "brandy", "liqueur", "sake"
        ]) {
            return .beverages
        }

        // 5. Dairy & Eggs
        if matchesAny([
            "milk", "butter", "cheese", "cheddar", "mozzarella", "parmesan", "parmigiano",
            "feta", "ricotta", "brie", "gouda", "gruyere", "swiss", "provolone", "pecorino", "mascarpone",
            "cream", "half and half", "half-and-half", "buttermilk", "yogurt", "kefir", "ghee",
            "egg", "eggs", "margarine", "whey"
        ]) {
            return .dairy
        }

        // 6. Meat & Seafood
        if matchesAny([
            "chicken", "beef", "pork", "steak", "turkey", "lamb", "veal", "duck", "venison",
            "bacon", "sausage", "ham", "salami", "prosciutto", "pepperoni", "chorizo", "pancetta",
            "brisket", "ribs", "tenderloin", "sirloin", "ribeye", "ground meat", "meatball",
            "salmon", "tuna", "shrimp", "prawn", "cod", "tilapia", "halibut", "trout", "mackerel",
            "crab", "lobster", "scallop", "clam", "mussel", "oyster", "squid", "calamari", "fish", "anchovy", "sardine"
        ]) {
            return .meat
        }

        // 7. Produce
        if matchesAny([
            "apple", "banana", "berry", "berries", "blueberry", "strawberry", "raspberry", "blackberry",
            "lemon", "lime", "orange", "grapefruit", "tangerine", "avocado", "mango", "pineapple",
            "grape", "peach", "pear", "plum", "cherry", "melon", "watermelon", "cantaloupe", "kiwi", "pomegranate", "fig",
            "tomato", "potato", "sweet potato", "yam", "onion", "shallot", "scallion", "green onion", "leek", "garlic",
            "carrot", "celery", "broccoli", "cauliflower", "spinach", "kale", "lettuce", "arugula", "chard", "cabbage", "bok choy",
            "cucumber", "bell pepper", "jalapeno", "jalapeño", "serrano", "habanero", "poblano", "chili", "chile", "pepper",
            "cilantro", "parsley", "basil", "thyme", "rosemary", "mint", "dill", "chive", "sage", "tarragon", "herb",
            "ginger", "mushroom", "zucchini", "squash", "pumpkin", "eggplant", "aubergine", "asparagus",
            "green bean", "snap pea", "snow pea", "pea", "corn", "radish", "beet", "turnip", "fennel", "artichoke", "okra", "sprout", "salad"
        ]) {
            return .produce
        }

        return .general
    }

    // MARK: - Unit Normalization & Quantity Merging

    private enum UnitDimension {
        case volumeImperial // base: tsp
        case volumeMetric   // base: ml
        case weightMetric   // base: g
        case weightImperial // base: oz
    }

    private struct UnitInfo {
        let canonical: String
        let dimension: UnitDimension?
        let factorToBase: Double
    }

    private static func unitInfo(for rawUnit: String) -> UnitInfo {
        let cleaned = rawUnit
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
            .replacingOccurrences(of: ".", with: "")
            .replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)

        switch cleaned {
        case "":
            return UnitInfo(canonical: "", dimension: nil, factorToBase: 1)
        case "tsp", "tsps", "teaspoon", "teaspoons":
            return UnitInfo(canonical: "tsp", dimension: .volumeImperial, factorToBase: 1)
        case "tbsp", "tbsps", "tbs", "tablespoon", "tablespoons":
            return UnitInfo(canonical: "tbsp", dimension: .volumeImperial, factorToBase: 3)
        case "fl oz", "fluid ounce", "fluid ounces":
            return UnitInfo(canonical: "fl oz", dimension: .volumeImperial, factorToBase: 6)
        case "cup", "cups", "c":
            return UnitInfo(canonical: "cups", dimension: .volumeImperial, factorToBase: 48)
        case "pt", "pts", "pint", "pints":
            return UnitInfo(canonical: "pt", dimension: .volumeImperial, factorToBase: 96)
        case "qt", "qts", "quart", "quarts":
            return UnitInfo(canonical: "qt", dimension: .volumeImperial, factorToBase: 192)
        case "gal", "gals", "gallon", "gallons":
            return UnitInfo(canonical: "gal", dimension: .volumeImperial, factorToBase: 768)
        case "ml", "milliliter", "milliliters":
            return UnitInfo(canonical: "ml", dimension: .volumeMetric, factorToBase: 1)
        case "l", "liter", "liters":
            return UnitInfo(canonical: "L", dimension: .volumeMetric, factorToBase: 1000)
        case "g", "gram", "grams":
            return UnitInfo(canonical: "g", dimension: .weightMetric, factorToBase: 1)
        case "kg", "kilogram", "kilograms":
            return UnitInfo(canonical: "kg", dimension: .weightMetric, factorToBase: 1000)
        case "oz", "ounce", "ounces":
            return UnitInfo(canonical: "oz", dimension: .weightImperial, factorToBase: 1)
        case "lb", "lbs", "pound", "pounds":
            return UnitInfo(canonical: "lbs", dimension: .weightImperial, factorToBase: 16)
        case "clove", "cloves":
            return UnitInfo(canonical: "cloves", dimension: nil, factorToBase: 1)
        case "slice", "slices":
            return UnitInfo(canonical: "slices", dimension: nil, factorToBase: 1)
        case "piece", "pieces", "pcs":
            return UnitInfo(canonical: "pieces", dimension: nil, factorToBase: 1)
        case "can", "cans":
            return UnitInfo(canonical: "cans", dimension: nil, factorToBase: 1)
        case "jar", "jars":
            return UnitInfo(canonical: "jars", dimension: nil, factorToBase: 1)
        case "bunch", "bunches":
            return UnitInfo(canonical: "bunches", dimension: nil, factorToBase: 1)
        case "head", "heads":
            return UnitInfo(canonical: "heads", dimension: nil, factorToBase: 1)
        case "stalk", "stalks":
            return UnitInfo(canonical: "stalks", dimension: nil, factorToBase: 1)
        case "sprig", "sprigs":
            return UnitInfo(canonical: "sprigs", dimension: nil, factorToBase: 1)
        case "stick", "sticks":
            return UnitInfo(canonical: "sticks", dimension: nil, factorToBase: 1)
        case "package", "packages", "pkg", "pkgs":
            return UnitInfo(canonical: "pkg", dimension: nil, factorToBase: 1)
        case "packet", "packets":
            return UnitInfo(canonical: "packets", dimension: nil, factorToBase: 1)
        case "bag", "bags":
            return UnitInfo(canonical: "bags", dimension: nil, factorToBase: 1)
        case "box", "boxes":
            return UnitInfo(canonical: "boxes", dimension: nil, factorToBase: 1)
        case "bottle", "bottles":
            return UnitInfo(canonical: "bottles", dimension: nil, factorToBase: 1)
        case "pinch", "pinches":
            return UnitInfo(canonical: "pinch", dimension: nil, factorToBase: 1)
        case "dash", "dashes":
            return UnitInfo(canonical: "dash", dimension: nil, factorToBase: 1)
        case "drop", "drops":
            return UnitInfo(canonical: "drops", dimension: nil, factorToBase: 1)
        default:
            return UnitInfo(canonical: cleaned, dimension: nil, factorToBase: 1)
        }
    }

    /// Combines two quantities when their units match or share a convertible culinary dimension.
    /// Returns `nil` when units are incompatible so separate items aren't corrupted.
    static func mergedQuantity(
        existingAmount: String,
        existingUnit: String,
        addedAmount: String,
        addedUnit: String
    ) -> (amount: String, unit: String, didChange: Bool)? {
        let trimmedExistingAmount = existingAmount.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedAddedAmount = addedAmount.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedExistingUnit = existingUnit.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedAddedUnit = addedUnit.trimmingCharacters(in: .whitespacesAndNewlines)

        let existingInfo = unitInfo(for: trimmedExistingUnit)
        let addedInfo = unitInfo(for: trimmedAddedUnit)

        let sameCanonicalUnit = existingInfo.canonical == addedInfo.canonical
        let sameDimension = existingInfo.dimension != nil && existingInfo.dimension == addedInfo.dimension

        // If existing item has no amount and no unit, adopt the incoming quantity directly.
        if trimmedExistingAmount.isEmpty && trimmedExistingUnit.isEmpty {
            if trimmedAddedAmount.isEmpty && trimmedAddedUnit.isEmpty {
                return (trimmedExistingAmount, trimmedExistingUnit, false)
            }
            return (trimmedAddedAmount, trimmedAddedUnit, true)
        }

        // If incoming ingredient has no amount/unit, keep existing untouched (already on list).
        if trimmedAddedAmount.isEmpty && trimmedAddedUnit.isEmpty {
            return (trimmedExistingAmount, trimmedExistingUnit, false)
        }

        guard sameCanonicalUnit || sameDimension else {
            return nil
        }

        guard let existingVal = parseAmountString(trimmedExistingAmount),
              let addedVal = parseAmountString(trimmedAddedAmount) else {
            // Same unit, non-numeric amounts (e.g. "to taste"): keep existing cleanly.
            if sameCanonicalUnit {
                return (trimmedExistingAmount, trimmedExistingUnit.isEmpty ? trimmedAddedUnit : trimmedExistingUnit, false)
            }
            return nil
        }

        if sameCanonicalUnit {
            let sum = existingVal + addedVal
            let displayUnit = trimmedExistingUnit.isEmpty ? trimmedAddedUnit : trimmedExistingUnit
            return (formatCulinaryAmount(sum), displayUnit, true)
        }

        // Same convertible dimension (e.g., tbsp + tsp, g + kg): express in the larger unit
        let totalBase = existingVal * existingInfo.factorToBase + addedVal * addedInfo.factorToBase
        let targetInfo = existingInfo.factorToBase >= addedInfo.factorToBase ? existingInfo : addedInfo
        let converted = totalBase / targetInfo.factorToBase
        return (formatCulinaryAmount(converted), targetInfo.canonical, true)
    }

    // MARK: - Recipe Creation Helpers
    
    static func createRecipe(
        in context: NSManagedObjectContext,
        name: String,
        description: String?,
        category: RecipeCategory,
        rating: Int16,
        prepTime: Int16,
        cookTime: Int16,
        servings: Int,
        imageData: Data?,
        imagePath: String?,
        ingredients: [RecipeIngredientData],
        steps: [RecipeStep],
        notes: String,
        dietaryTags: Set<DietaryTag>
    ) throws -> Recipe {
        let recipe = Recipe(context: context)
        recipe.id = UUID()
        recipe.createdDate = Date()
        recipe.isFavorite = false
        recipe.modifiedDate = Date()
        recipe.name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedDescription = description?.trimmingCharacters(in: .whitespacesAndNewlines)
        recipe.recipeDescription = (trimmedDescription?.isEmpty == false) ? trimmedDescription : nil
        recipe.cuisine = category.rawValue
        recipe.rating = rating
        recipe.prepTime = prepTime
        recipe.cookTime = cookTime
        recipe.servings = String(servings)
        
        if let data = imageData, let recipeID = recipe.id {
            do {
                let path = try RecipeImageStore.saveImage(
                    data: data,
                    for: recipeID,
                    replacing: nil
                )
                recipe.imageUrl = path
            } catch {
                recipeServiceLog.error("Recipe image save failed: \(error.localizedDescription)")
            }
        } else if let existingPath = imagePath {
            recipe.imageUrl = existingPath
        }
        
        recipe.updateDetails(steps: steps, notes: notes)
        recipe.updateDietaryTags(dietaryTags)
        
        for (index, ingredientData) in ingredients.filter(\.hasName).enumerated() {
            let ingredient = RecipeIngredient(context: context)
            ingredient.id = UUID()
            ingredient.createdDate = Date()
            ingredient.modifiedDate = Date()
            ingredient.name = ingredientData.name.trimmingCharacters(in: .whitespacesAndNewlines)
            let rawAmount = ingredientData.amount.trimmingCharacters(in: .whitespacesAndNewlines)
            ingredient.amount = parseAmountString(rawAmount) ?? 0.0
            ingredient.notes = rawAmount
            ingredient.unit = ingredientData.unit.trimmingCharacters(in: .whitespacesAndNewlines)
            ingredient.sortOrder = Int16(min(index, Int(Int16.max)))
            ingredient.recipe = recipe
        }
        
        return recipe
    }
    
    // MARK: - Shopping List Helpers
    
    /// Adds recipe ingredients to the shopping list, summing quantities for matching/compatible
    /// unchecked items (including duplicates within the same recipe) and inferring grocery aisles.
    @discardableResult
    static func addRecipeIngredientsToShoppingList(
        recipe: Recipe,
        in context: NSManagedObjectContext,
        ingredients selectedIngredients: [RecipeIngredient]? = nil,
        servingsMultiplier: Double = 1.0
    ) throws -> Int {
        let ingredients = selectedIngredients ?? recipe.ingredientsArray
        let now = Date()
        let recipeTitle = recipe.name?.trimmingCharacters(in: .whitespacesAndNewlines)

        let fetchRequest: NSFetchRequest<ShoppingItemEntity> = ShoppingItemEntity.fetchRequest()
        fetchRequest.includesPendingChanges = true
        let existingItems = (try? context.fetch(fetchRequest)) ?? []

        // Group existing rows by normalized name so incompatible units don't collide.
        var itemsByName: [String: [ShoppingItemEntity]] = [:]
        for item in existingItems {
            let key = (item.name ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            guard !key.isEmpty else { continue }
            itemsByName[key, default: []].append(item)
        }

        var affectedCount = 0

        for ingredient in ingredients {
            let displayName = (ingredient.name ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let normalized = displayName.lowercased()
            guard !normalized.isEmpty else { continue }

            let scaledAmount = scaledAmountString(for: ingredient, multiplier: servingsMultiplier)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let incomingUnit = (ingredient.unit ?? "").trimmingCharacters(in: .whitespacesAndNewlines)

            let candidates = itemsByName[normalized] ?? []

            // 1. Try merging into an existing unchecked item with a compatible unit.
            if let match = candidates.first(where: { item in
                !item.isChecked && mergedQuantity(
                    existingAmount: item.wrappedAmount,
                    existingUnit: item.wrappedUnit,
                    addedAmount: scaledAmount,
                    addedUnit: incomingUnit
                ) != nil
            }), let merged = mergedQuantity(
                existingAmount: match.wrappedAmount,
                existingUnit: match.wrappedUnit,
                addedAmount: scaledAmount,
                addedUnit: incomingUnit
            ) {
                if merged.didChange {
                    match.amount = merged.amount
                    match.unit = merged.unit
                    match.fromRecipe = combinedRecipeSource(existing: match.fromRecipe, adding: recipeTitle)
                    match.modifiedDate = now
                    affectedCount += 1
                }
                continue
            }

            // 2. Otherwise, if a checked item exists for this ingredient, uncheck and reuse it
            // without wiping its unit when the incoming ingredient has no unit.
            if let checkedMatch = candidates.first(where: { $0.isChecked }) {
                checkedMatch.isChecked = false
                checkedMatch.amount = scaledAmount
                if !incomingUnit.isEmpty {
                    checkedMatch.unit = incomingUnit
                }
                if (checkedMatch.category ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    checkedMatch.category = inferredShoppingCategory(for: displayName).rawValue
                }
                checkedMatch.fromRecipe = recipeTitle
                checkedMatch.modifiedDate = now
                affectedCount += 1
                continue
            }

            // 3. Create a brand new shopping list row with inferred grocery aisle.
            let item = ShoppingItemEntity(context: context)
            item.id = UUID()
            item.createdDate = now
            item.modifiedDate = now  // Critical for CloudKit sync
            item.name = displayName
            item.amount = scaledAmount
            item.unit = incomingUnit
            item.category = inferredShoppingCategory(for: displayName).rawValue
            item.fromRecipe = recipeTitle
            item.isChecked = false

            itemsByName[normalized, default: []].append(item)
            affectedCount += 1
        }
        
        do {
            try context.saveWithCloudKitSync()
            if affectedCount > 0 {
                PersistenceController.shared.pingSyncToPeers()
            }
            return affectedCount
        } catch {
            context.rollback()
            throw error
        }
    }

    private static func combinedRecipeSource(existing: String?, adding recipeName: String?) -> String? {
        let trimmedNew = recipeName?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let trimmedExisting = existing?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if trimmedNew.isEmpty { return trimmedExisting.isEmpty ? nil : trimmedExisting }
        if trimmedExisting.isEmpty { return trimmedNew }
        let parts = trimmedExisting.components(separatedBy: ", ")
        if parts.contains(where: { $0.caseInsensitiveCompare(trimmedNew) == .orderedSame }) {
            return trimmedExisting
        }
        return "\(trimmedExisting), \(trimmedNew)"
    }
    
    /// Adds a single recipe ingredient to the shopping list.
    @discardableResult
    static func addIngredientToShoppingList(
        _ ingredient: RecipeIngredient,
        recipe: Recipe,
        in context: NSManagedObjectContext,
        servingsMultiplier: Double = 1.0
    ) throws -> Int {
        try addRecipeIngredientsToShoppingList(
            recipe: recipe,
            in: context,
            ingredients: [ingredient],
            servingsMultiplier: servingsMultiplier
        )
    }

    /// Adds an out-of-stock or low pantry item to the shopping list, unchecking an existing row if present.
    /// Returns `true` if the item was added or reactivated, `false` if already unchecked on the list.
    @discardableResult
    static func addPantryItemToShoppingList(
        _ pantryItem: PantryItemEntity,
        in context: NSManagedObjectContext
    ) throws -> Bool {
        let displayName = pantryItem.wrappedName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !displayName.isEmpty else { return false }

        let now = Date()
        let fetchRequest: NSFetchRequest<ShoppingItemEntity> = ShoppingItemEntity.fetchRequest()
        fetchRequest.predicate = NSPredicate(format: "name ==[cd] %@", displayName)
        fetchRequest.sortDescriptors = [NSSortDescriptor(keyPath: \ShoppingItemEntity.isChecked, ascending: true)]
        fetchRequest.fetchLimit = 1

        if let existing = (try? context.fetch(fetchRequest))?.first {
            if !existing.isChecked {
                return false
            }
            existing.isChecked = false
            let pantryUnit = pantryItem.wrappedUnit.trimmingCharacters(in: .whitespacesAndNewlines)
            if !pantryUnit.isEmpty && existing.wrappedUnit.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                existing.unit = pantryUnit
            }
            existing.modifiedDate = now
        } else {
            let item = ShoppingItemEntity(context: context)
            item.id = UUID()
            item.createdDate = now
            item.modifiedDate = now
            item.name = displayName
            item.amount = "1"
            item.unit = pantryItem.wrappedUnit.trimmingCharacters(in: .whitespacesAndNewlines)
            item.category = inferredShoppingCategory(for: displayName).rawValue
            item.isChecked = false
        }

        do {
            try context.saveWithCloudKitSync()
            PersistenceController.shared.pingSyncToPeers()
            return true
        } catch {
            context.rollback()
            throw error
        }
    }
    
    // MARK: - Search Helpers

    static func recipeMatchesQuery(_ recipe: Recipe, query: String) -> Bool {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return true }

        if recipe.name?.localizedCaseInsensitiveContains(trimmed) == true {
            return true
        }
        if recipe.recipeDescription?.localizedCaseInsensitiveContains(trimmed) == true {
            return true
        }
        if recipe.ingredientsArray.contains(where: { $0.name?.localizedCaseInsensitiveContains(trimmed) == true }) {
            return true
        }
        // Decode JSON details only once per recipe.
        let details = recipe.decodedDetails
        if details.notes.localizedCaseInsensitiveContains(trimmed) {
            return true
        }
        if details.steps.contains(where: { $0.instruction.localizedCaseInsensitiveContains(trimmed) }) {
            return true
        }
        return false
    }
    
    static func searchRecipes(
        _ recipes: [Recipe],
        searchText: String,
        category: RecipeCategory?,
        favoritesOnly: Bool
    ) -> [Recipe] {
        var filtered = recipes
        
        let trimmedQuery = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedQuery.isEmpty {
            filtered = filtered.filter { recipe in
                recipeMatchesQuery(recipe, query: trimmedQuery)
            }
        }
        
        if let category = category {
            filtered = filtered.filter { $0.cuisine == category.rawValue }
        }
        
        if favoritesOnly {
            filtered = filtered.filter { $0.isFavorite }
        }
        
        return filtered
    }
    
    static func sortRecipes(_ recipes: [Recipe], by option: SortOption) -> [Recipe] {
        var sorted = recipes
        
        switch option {
        case .dateNewest:
            sorted.sort { ($0.createdDate ?? Date.distantPast) > ($1.createdDate ?? Date.distantPast) }
        case .dateOldest:
            sorted.sort { ($0.createdDate ?? Date.distantPast) < ($1.createdDate ?? Date.distantPast) }
        case .nameAZ:
            sorted.sort { ($0.name ?? "") < ($1.name ?? "") }
        case .nameZA:
            sorted.sort { ($0.name ?? "") > ($1.name ?? "") }
        case .ratingHigh:
            sorted.sort { $0.rating > $1.rating }
        case .ratingLow:
            sorted.sort { $0.rating < $1.rating }
        case .quickest:
            sorted.sort { (Int($0.prepTime) + Int($0.cookTime)) < (Int($1.prepTime) + Int($1.cookTime)) }
        }
        
        return sorted
    }
}

