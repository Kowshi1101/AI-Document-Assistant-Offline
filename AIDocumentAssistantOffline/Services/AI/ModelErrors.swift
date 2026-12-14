import Foundation
import FoundationModels

/// Recognises model errors on iOS 26 (`LanguageModelSession.GenerationError`)
/// and iOS 27 (`LanguageModelError`), which report the same problems with
/// different types.
///
/// `LanguageModelError` exists only in the iOS 27 SDK (Xcode 27, Swift 6.4).
/// `#available` is a run-time check, so Xcode 26 would still fail to compile a
/// line that names it; `#if compiler(>=6.4)` hides those lines from older
/// compilers. An app built with Xcode 26 but run on iOS 27 can still receive a
/// `LanguageModelError`, so the error's case name is also checked by text.
nonisolated enum ModelErrors {
    static func isContextTooLong(_ error: Error) -> Bool {
        if case LanguageModelSession.GenerationError.exceededContextWindowSize = error { return true }
        #if compiler(>=6.4)
        if #available(iOS 27.0, *), let error = error as? LanguageModelError {
            if case .contextSizeExceeded = error { return true }
            return false
        }
        #endif
        return caseName(of: error, isOneOf: ["contextSizeExceeded", "exceededContextWindowSize"])
    }

    /// The safety filter blocked the reply ("May contain sensitive content").
    static func isGuardrail(_ error: Error) -> Bool {
        if case LanguageModelSession.GenerationError.guardrailViolation = error { return true }
        if case LanguageModelSession.GenerationError.refusal = error { return true }
        #if compiler(>=6.4)
        if #available(iOS 27.0, *), let error = error as? LanguageModelError {
            switch error {
            case .guardrailViolation, .refusal: return true
            default: return false
            }
        }
        #endif
        return caseName(of: error, isOneOf: ["guardrailViolation", "refusal"])
    }

    /// True when a Foundation Models error is one of these enum cases. The case
    /// name comes from reflection (a case with a payload is the mirror's first
    /// child label), else from the error's text ("….guardrailViolation(…)").
    /// Only errors from the FoundationModels module are checked, so an
    /// unrelated error whose text happens to say "refusal" is not matched.
    static func caseName(of error: Error, isOneOf names: Set<String>) -> Bool {
        let typeName = String(reflecting: type(of: error))
        guard typeName.hasPrefix("FoundationModels.") else { return false }
        let mirror = Mirror(reflecting: error)
        if mirror.displayStyle == .enum, let label = mirror.children.first?.label {
            return names.contains(label)
        }
        let text = String(describing: error)
        return names.contains { name in
            text.range(of: #"(^|\.)"# + name + #"(\(|$)"#, options: .regularExpression) != nil
        }
    }
}
