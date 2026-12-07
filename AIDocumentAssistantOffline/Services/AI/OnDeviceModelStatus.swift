import Foundation
import FoundationModels

nonisolated enum OnDeviceModelStatus: Equatable, Sendable {
    case available
    /// Apple Intelligence is supported but switched off or still downloading.
    case notReady(String)
    /// This iPhone cannot run Apple's on-device model.
    case unsupported(String)

    var isAvailable: Bool { self == .available }

    var title: String {
        switch self {
        case .available: return "Apple on-device model ready"
        case .notReady: return "Apple on-device model not ready"
        case .unsupported: return "Apple on-device model unsupported"
        }
    }

    var detail: String {
        switch self {
        case .available:
            return "Answers are generated on this iPhone. No document text or questions leave the device."
        case .notReady(let reason), .unsupported(let reason):
            return reason + " Answers use the offline extractive engine, which quotes the PDF directly."
        }
    }

    static func current() -> OnDeviceModelStatus {
        switch SystemLanguageModel.default.availability {
        case .available:
            return .available
        case .unavailable(.appleIntelligenceNotEnabled):
            return .notReady("Turn on Apple Intelligence in Settings › Apple Intelligence & Siri.")
        case .unavailable(.modelNotReady):
            return .notReady("Apple Intelligence is still downloading its model. Keep the iPhone on Wi-Fi and power, then check again.")
        case .unavailable(.deviceNotEligible):
            return .unsupported("This device does not support Apple Intelligence.")
        case .unavailable:
            return .notReady("Apple's on-device model is currently unavailable.")
        }
    }
}
