import ClashYuerHelperProtocol
import Foundation

public enum AppError: Error, LocalizedError, Sendable, Equatable {
    case invalidInput(String)
    case notFound(String)
    case notConfigured(String)
    case coreProcessFailed(String)
    case coreValidationFailed(String)
    case coreAPIError(statusCode: Int, message: String)
    case network(String)
    case helper(String)
    case helperFault(HelperFault)
    case helperProtocolMismatch(helperVersion: Int, appVersion: Int)
    case storage(String)
    case decryption(String)
    case unsupported(String)
    case cancelled

    public var httpStatusCode: Int? {
        if case .coreAPIError(let statusCode, _) = self {
            return statusCode
        }
        return nil
    }

    public var helperFaultCode: HelperFaultCode? {
        if case .helperFault(let fault) = self {
            return fault.code
        }
        return nil
    }

    public var isHelperProtocolMismatch: Bool {
        if case .helperProtocolMismatch = self {
            return true
        }
        return false
    }

    public var errorDescription: String? {
        switch self {
        case .invalidInput(let msg): msg
        case .notFound(let msg): msg
        case .notConfigured(let msg): msg
        case .coreProcessFailed(let msg): msg
        case .coreValidationFailed(let msg): msg
        case .coreAPIError(let statusCode, let message):
            "Core API error (\(statusCode)): \(message)"
        case .network(let msg): msg
        case .helper(let msg): msg
        case .helperFault(let fault): fault.message
        case .helperProtocolMismatch(let helperVersion, let appVersion):
            "Privileged Helper protocol mismatch (helper v\(helperVersion), app v\(appVersion)). Please re-authorize the Helper."
        case .storage(let msg): msg
        case .decryption(let msg): msg
        case .unsupported(let msg): msg
        case .cancelled: "Operation was cancelled."
        }
    }
}
