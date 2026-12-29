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
    // MARK: - Amount Parsing

    private static let maxValidAmount: Double = 1_000_000_000
    
    static func parseAmountString(_ text: String) -> Double? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        
        if let value = Double(trimmed) {
            guard value.isFinite, value >= 0, value < maxValidAmount else { return nil }
            return value
        }
        
        let components = trimmed.split(separator: " ")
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

    static func scaledAmountString(for ingredient: RecipeIngredient, multiplier: Double) -> String {
        let rawAmount = ingredient.rawAmountString
        guard multiplier != 1.0,
              multiplier.isFinite, multiplier > 0,
              let baseAmount = parseAmountString(rawAmount) else {
            return rawAmount
        }
        let scaled = baseAmount * multiplier
        guard scaled.isFinite, scaled >= 0, scaled < maxValidAmount else {
            return rawAmount
        }
        if scaled == 0 {
            return ""
        }
        if scaled.truncatingRemainder(dividingBy: 1) == 0 {
            return String(Int(scaled))
        }
        var formatted = String(format: "%.2f", scaled)
        while formatted.contains(".") && (formatted.hasSuffix("0") || formatted.hasSuffix(".")) {
            formatted.removeLast()
        }
        return formatted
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
        recipe.name = name
        recipe.recipeDescription = description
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
    
    /// Adds recipe ingredients to the shopping list.
    /// - Parameters:
    ///   - ingredients: When non-nil, only these ingredients are added; otherwise all recipe ingredients.
    ///   - servingsMultiplier: Scale factor applied to ingredient amounts (defaults to 1.0).
    @discardableResult
    static func addRecipeIngredientsToShoppingList(
        recipe: Recipe,
        in context: NSManagedObjectContext,
        ingredients selectedIngredients: [RecipeIngredient]? = nil,
        servingsMultiplier: Double = 1.0
    ) throws -> Int {
        let ingredients = selectedIngredients ?? recipe.ingredientsArray
        let now = Date()

        // Dedupe against any existing item (checked or not). Re-adding a checked
        // "Milk" unchecks/updates it instead of creating a second row.
        let existingByName: [String: ShoppingItemEntity] = {
            let fetchRequest: NSFetchRequest<ShoppingItemEntity> = ShoppingItemEntity.fetchRequest()
            fetchRequest.includesPendingChanges = true
            let results = (try? context.fetch(fetchRequest)) ?? []
            var map: [String: ShoppingItemEntity] = [:]
            for item in results {
                let key = (item.name ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                guard !key.isEmpty else { continue }
                // Prefer an unchecked row if both somehow exist.
                if let prior = map[key], prior.isChecked == false { continue }
                map[key] = item
            }
            return map
        }()

        var seenNames = Set(existingByName.keys)
        var addedCount = 0
        
        for ingredient in ingredients {
            let normalized = (ingredient.name ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            guard !normalized.isEmpty else { continue }
            let scaledAmount = scaledAmountString(for: ingredient, multiplier: servingsMultiplier)

            if let existing = existingByName[normalized] {
                if existing.isChecked {
                    existing.isChecked = false
                    existing.amount = scaledAmount
                    existing.unit = ingredient.unit ?? existing.unit
                    existing.fromRecipe = recipe.name
                    existing.modifiedDate = now
                    addedCount += 1
                }
                continue
            }
            if seenNames.contains(normalized) {
                continue
            }
            seenNames.insert(normalized)
            
            let item = ShoppingItemEntity(context: context)
            item.id = UUID()
            item.createdDate = now
            item.modifiedDate = now  // Critical for CloudKit sync
            item.name = ingredient.name ?? ""
            item.amount = scaledAmount
            item.unit = ingredient.unit ?? ""
            item.category = "Groceries"
            item.fromRecipe = recipe.name
            item.isChecked = false
            addedCount += 1
        }
        
        do {
            try context.saveWithCloudKitSync()
            if addedCount > 0 {
                PersistenceController.shared.pingSyncToPeers()
            }
            return addedCount
        } catch {
            context.rollback()
            throw error
        }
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
        if recipe.recipeNotes.localizedCaseInsensitiveContains(trimmed) {
            return true
        }
        if recipe.recipeSteps.contains(where: { $0.instruction.localizedCaseInsensitiveContains(trimmed) }) {
            return true
        }
        if recipe.ingredientsArray.contains(where: { $0.name?.localizedCaseInsensitiveContains(trimmed) == true }) {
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

