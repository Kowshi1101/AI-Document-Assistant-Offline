import Foundation
import FoundationModels

/// Recognises model errors on iOS 26 (`LanguageModelSession.GenerationError`)
/// and iOS 27 (`LanguageModelError`), which report the same problems with
/// different types.
nonisolated enum ModelErrors {
    static func isContextTooLong(_ error: Error) -> Bool {
        if case LanguageModelSession.GenerationError.exceededContextWindowSize = error { return true }
        if #available(iOS 27.0, *), let error = error as? LanguageModelError, case .contextSizeExceeded = error { return true }
        return false
    }

    /// The safety filter blocked the reply ("May contain sensitive content").
    static func isGuardrail(_ error: Error) -> Bool {
        if case LanguageModelSession.GenerationError.guardrailViolation = error { return true }
        if case LanguageModelSession.GenerationError.refusal = error { return true }
        if #available(iOS 27.0, *), let error = error as? LanguageModelError {
            switch error {
            case .guardrailViolation, .refusal: return true
            default: return false
            }
        }
        return false
    }
}
