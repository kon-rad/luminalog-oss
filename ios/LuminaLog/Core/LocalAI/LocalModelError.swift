import Foundation

enum LocalModelError: LocalizedError, Equatable, Sendable {
    case unknownModel
    case signedOut
    case deviceUnavailable
    case insufficientMemory
    case insufficientStorage
    case notInstalled
    case downloadInProgress
    case downloadFailed
    case integrityCheckFailed
    case fileOperationFailed
    case engineBusy
    case invalidMessages
    case invalidTokenBudget
    case contextTooLong
    case modelLoadFailed
    case generationFailed

    var errorDescription: String? {
        switch self {
        case .unknownModel: "This local model is unavailable in this version of Argo."
        case .signedOut: "Sign in to choose how Argo replies."
        case .deviceUnavailable: "Local replies require a supported physical iPhone."
        case .insufficientMemory: "This iPhone has too little memory for this model and activity."
        case .insufficientStorage: "Free up more storage to download this model."
        case .notInstalled: "Download this local model before continuing."
        case .downloadInProgress: "A local model download is already in progress."
        case .downloadFailed: "The model download failed. Check your connection and try again."
        case .integrityCheckFailed: "The downloaded files could not be verified. Try the download again."
        case .fileOperationFailed: "Argo could not access the model files. Try again."
        case .engineBusy: "Another local reply is running. Try again when it finishes."
        case .invalidMessages: "The local model needs a user message to reply to."
        case .invalidTokenBudget: "The local reply has an invalid length limit."
        case .contextTooLong: "The message is too long for this local model. Shorten it and try again."
        case .modelLoadFailed: "Argo could not load the local model. Remove it and download it again."
        case .generationFailed: "The local model could not complete the reply. Try again."
        }
    }
}
