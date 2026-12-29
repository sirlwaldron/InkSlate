import Foundation
import CoreData
import CryptoKit
import os

private let recipeExtensionsLog = Logger(subsystem: "com.lucas.InkSlateNew", category: "RecipeExtensions")

private func deterministicUUID(namespace: String, key: String) -> UUID {
    let digest = SHA256.hash(data: Data("\(namespace).\(key)".utf8))
    var bytes = Array(digest.prefix(16))
    bytes[6] = (bytes[6] & 0x0F) | 0x40
    bytes[8] = (bytes[8] & 0x3F) | 0x80
    let tuple: uuid_t = (
        bytes[0], bytes[1], bytes[2], bytes[3],
        bytes[4], bytes[5], bytes[6], bytes[7],
        bytes[8], bytes[9], bytes[10], bytes[11],
        bytes[12], bytes[13], bytes[14], bytes[15]
    )
    return UUID(uuid: tuple)
}

// MARK: - Recipe Extensions

extension Recipe {
    var totalTime: Int {
        return Int(prepTime) + Int(cookTime)
    }
    
    var ingredientsArray: [RecipeIngredient] {
        let all = (ingredients?.allObjects as? [RecipeIngredient]) ?? []
        return all.sorted {
            ($0.sortOrder, $0.name ?? "") < ($1.sortOrder, $1.name ?? "")
        }
    }
    
    fileprivate var recipeDetails: StoredRecipeDetails {
        if let instructions = instructions,
           let data = instructions.data(using: .utf8),
           let details = try? JSONDecoder().decode(StoredRecipeDetails.self, from: data) {
            return details
        }
        
        if let instructions = instructions, !instructions.isEmpty {
            let recipeKey = id?.uuidString ?? objectID.uriRepresentation().absoluteString
            let stableStepID = deterministicUUID(namespace: "InkSlate.recipePlainStep", key: "\(recipeKey).0")
            return StoredRecipeDetails(
                steps: [StoredRecipeStep(id: stableStepID, instruction: instructions, timerMinutes: nil)],
                notes: nil
            )
        }
        
        return StoredRecipeDetails(steps: [], notes: nil)
    }
    
    /// Decodes steps and notes in a single JSONDecoder pass (avoids double-decoding during search).
    var decodedDetails: (steps: [RecipeStep], notes: String) {
        let details = recipeDetails
        let steps = details.steps.map {
            RecipeStep(id: $0.id, instruction: $0.instruction, timerMinutes: $0.timerMinutes)
        }
        return (steps, details.notes ?? "")
    }
    
    var recipeSteps: [RecipeStep] {
        recipeDetails.steps.map {
            RecipeStep(id: $0.id, instruction: $0.instruction, timerMinutes: $0.timerMinutes)
        }
    }
    
    var recipeNotes: String {
        recipeDetails.notes ?? ""
    }
    
    var dietaryTagsSet: Set<DietaryTag> {
        guard
            let source = source,
            let data = source.data(using: .utf8),
            let rawValues = try? JSONDecoder().decode([String].self, from: data)
        else { return [] }
        
        return Set(rawValues.compactMap { DietaryTag(rawValue: $0) })
    }
    
    func updateDetails(steps: [RecipeStep], notes: String) {
        let storedSteps = steps.map { step in
            StoredRecipeStep(id: step.id, instruction: step.instruction, timerMinutes: step.timerMinutes)
        }
        
        let trimmedNotes = notes.trimmingCharacters(in: .whitespacesAndNewlines)
        let storedDetails = StoredRecipeDetails(
            steps: storedSteps,
            notes: trimmedNotes.isEmpty ? nil : trimmedNotes
        )
        
        do {
            let data = try JSONEncoder().encode(storedDetails)
            guard let json = String(data: data, encoding: .utf8) else {
                recipeExtensionsLog.error("Failed to convert encoded recipe details to UTF-8; preserving existing instructions.")
                return
            }
            instructions = json
        } catch {
            recipeExtensionsLog.error("Failed to encode recipe details: \(error.localizedDescription, privacy: .public); preserving existing instructions.")
        }
    }
    
    func updateDietaryTags(_ tags: Set<DietaryTag>) {
        let rawValues = tags.map { $0.rawValue }
        if let data = try? JSONEncoder().encode(rawValues),
           let json = String(data: data, encoding: .utf8) {
            source = json
        } else {
            source = nil
        }
    }
}

extension RecipeIngredient {
    var rawAmountString: String {
        if let notes {
            let trimmed = notes.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                return trimmed
            }
        }
        return formattedAmount
    }
    
    var formattedAmount: String {
        guard amount.isFinite, amount > 0, abs(amount) < 1_000_000_000 else {
            return ""
        }
        return RecipeService.formatCulinaryAmount(amount)
    }
}

// MARK: - Shopping Item Extensions

extension ShoppingItemEntity {
    var itemID: UUID {
        id ?? deterministicUUID(namespace: "InkSlate.shoppingItem", key: objectID.uriRepresentation().absoluteString)
    }
    var wrappedName: String { name ?? "" }
    var wrappedAmount: String { amount ?? "" }
    var wrappedUnit: String { unit ?? "" }
    var wrappedCategory: String {
        let trimmed = (category ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? ShoppingCategory.general.rawValue : trimmed
    }
    var recipeSource: String? {
        guard let fromRecipe, !fromRecipe.isEmpty else { return nil }
        return fromRecipe
    }
    var createdAt: Date { createdDate ?? Date() }
}

// MARK: - Pantry Item Extensions

extension PantryItemEntity {
    var itemID: UUID {
        id ?? deterministicUUID(namespace: "InkSlate.pantryItem", key: objectID.uriRepresentation().absoluteString)
    }
    var wrappedName: String { name ?? "" }
    var wrappedQuantity: String { quantity ?? "" }
    var wrappedUnit: String { unit ?? "" }
    var wrappedNotes: String { notes ?? "" }
    var wrappedCategory: PantryCategory {
        PantryCategory(rawValue: category ?? PantryCategory.pantry.rawValue) ?? .pantry
    }
    var createdAt: Date { createdDate ?? Date() }
}

// MARK: - Persistence Helpers

fileprivate struct StoredRecipeStep: Codable {
    let id: UUID
    let instruction: String
    let timerMinutes: Int?
}

fileprivate struct StoredRecipeDetails: Codable {
    var steps: [StoredRecipeStep]
    var notes: String?
}

