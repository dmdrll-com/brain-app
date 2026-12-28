import Foundation

public enum FoodPhotoSource: String, Codable, CaseIterable, Sendable {
    case userSelected
    case authorizedNewAssetStream
}

public struct FoodPhotoCandidate: Identifiable, Codable, Equatable, Sendable {
    public static let currentSchemaVersion = 1

    public let schemaVersion: Int
    public let id: UUID
    public let source: FoodPhotoSource
    public let assetFingerprint: String
    public let capturedAt: Date
    public let foodConfidence: Double
    public let classifierIdentifier: String

    public init(
        schemaVersion: Int = FoodPhotoCandidate.currentSchemaVersion,
        id: UUID = UUID(),
        source: FoodPhotoSource,
        assetFingerprint: String,
        capturedAt: Date,
        foodConfidence: Double,
        classifierIdentifier: String
    ) {
        self.schemaVersion = schemaVersion
        self.id = id
        self.source = source
        self.assetFingerprint = assetFingerprint
        self.capturedAt = capturedAt
        self.foodConfidence = foodConfidence
        self.classifierIdentifier = classifierIdentifier
    }
}

public struct NutritionEstimateRange: Codable, Equatable, Sendable {
    public let minimum: Double
    public let expected: Double
    public let maximum: Double
    public let unit: String

    public init(minimum: Double, expected: Double, maximum: Double, unit: String) {
        self.minimum = minimum
        self.expected = expected
        self.maximum = maximum
        self.unit = unit
    }
}

public struct FoodPhotoNutritionEstimate: Codable, Equatable, Sendable {
    public let mealDescription: String
    public let calories: NutritionEstimateRange
    public let protein: NutritionEstimateRange
    public let fat: NutritionEstimateRange
    public let carbohydrates: NutritionEstimateRange
    public let estimatorIdentifier: String

    public init(
        mealDescription: String,
        calories: NutritionEstimateRange,
        protein: NutritionEstimateRange,
        fat: NutritionEstimateRange,
        carbohydrates: NutritionEstimateRange,
        estimatorIdentifier: String
    ) {
        self.mealDescription = mealDescription
        self.calories = calories
        self.protein = protein
        self.fat = fat
        self.carbohydrates = carbohydrates
        self.estimatorIdentifier = estimatorIdentifier
    }
}

public enum GymLogMealMatch: Equatable, Sendable {
    case none
    case possible(existingRecordIDs: [String])
    case exact(existingRecordID: String)
}

public struct GymLogNutritionProposal: Identifiable, Codable, Equatable, Sendable {
    public let id: UUID
    public let sourceCandidateID: UUID
    public let sourceAssetFingerprint: String
    public let measuredAt: Date
    public let estimate: FoodPhotoNutritionEstimate
    public let idempotencyKey: String

    public init(
        id: UUID = UUID(),
        sourceCandidateID: UUID,
        sourceAssetFingerprint: String,
        measuredAt: Date,
        estimate: FoodPhotoNutritionEstimate,
        idempotencyKey: String
    ) {
        self.id = id
        self.sourceCandidateID = sourceCandidateID
        self.sourceAssetFingerprint = sourceAssetFingerprint
        self.measuredAt = measuredAt
        self.estimate = estimate
        self.idempotencyKey = idempotencyKey
    }
}

public enum FoodPhotoReviewDecision: Equatable, Sendable {
    case ignoredNotFood
    case alreadyLogged(existingRecordID: String)
    case reconcilePossibleLogs(existingRecordIDs: [String])
    case nutritionEstimateRequired
    case reviewRequired(GymLogNutritionProposal)
    case blocked(FoodPhotoReviewBlockReason)
}

public enum FoodPhotoReviewBlockReason: String, Equatable, Sendable {
    case unsupportedSchemaVersion
    case invalidAssetFingerprint
    case invalidConfidence
    case missingClassifierIdentifier
    case invalidNutritionEstimate
}

public enum FoodPhotoReviewPolicy {
    public static let minimumFoodConfidence = 0.70

    public static func evaluate(
        candidate: FoodPhotoCandidate,
        match: GymLogMealMatch,
        estimate: FoodPhotoNutritionEstimate?
    ) -> FoodPhotoReviewDecision {
        if candidate.schemaVersion != FoodPhotoCandidate.currentSchemaVersion {
            return .blocked(.unsupportedSchemaVersion)
        }
        guard isLowercaseSHA256(candidate.assetFingerprint) else {
            return .blocked(.invalidAssetFingerprint)
        }
        guard candidate.foodConfidence.isFinite,
              (0...1).contains(candidate.foodConfidence) else {
            return .blocked(.invalidConfidence)
        }
        guard !candidate.classifierIdentifier.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return .blocked(.missingClassifierIdentifier)
        }

        switch match {
        case let .exact(existingRecordID):
            return .alreadyLogged(existingRecordID: existingRecordID)
        case let .possible(existingRecordIDs):
            let normalized = Array(Set(existingRecordIDs.filter { !$0.isEmpty })).sorted()
            if !normalized.isEmpty {
                return .reconcilePossibleLogs(existingRecordIDs: normalized)
            }
        case .none:
            break
        }

        guard candidate.foodConfidence >= minimumFoodConfidence else {
            return .ignoredNotFood
        }
        guard let estimate else {
            return .nutritionEstimateRequired
        }
        guard isValid(estimate) else {
            return .blocked(.invalidNutritionEstimate)
        }

        return .reviewRequired(
            GymLogNutritionProposal(
                sourceCandidateID: candidate.id,
                sourceAssetFingerprint: candidate.assetFingerprint,
                measuredAt: candidate.capturedAt,
                estimate: estimate,
                idempotencyKey: "brain-food-photo:\(candidate.assetFingerprint):\(candidate.capturedAt.timeIntervalSince1970.bitPattern)"
            )
        )
    }

    private static func isValid(_ estimate: FoodPhotoNutritionEstimate) -> Bool {
        guard !estimate.mealDescription.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              !estimate.estimatorIdentifier.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return false
        }
        return [estimate.calories, estimate.protein, estimate.fat, estimate.carbohydrates]
            .allSatisfy(isValid)
            && estimate.calories.unit == "kcal"
            && [estimate.protein.unit, estimate.fat.unit, estimate.carbohydrates.unit].allSatisfy { $0 == "g" }
    }

    private static func isValid(_ range: NutritionEstimateRange) -> Bool {
        [range.minimum, range.expected, range.maximum].allSatisfy { $0.isFinite && $0 >= 0 }
            && range.minimum <= range.expected
            && range.expected <= range.maximum
            && !range.unit.isEmpty
    }

    private static func isLowercaseSHA256(_ value: String) -> Bool {
        value.utf8.count == 64 && value.utf8.allSatisfy { byte in
            (48...57).contains(byte) || (97...102).contains(byte)
        }
    }
}
