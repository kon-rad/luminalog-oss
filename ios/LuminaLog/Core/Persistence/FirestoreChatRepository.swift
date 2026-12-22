import Foundation
import FirebaseFirestore

enum RecordingSaveError: Int, CustomNSError {
    case sourceDeleted = 1

    static var errorDomain: String { "ArgoRecordingSave" }
    var errorCode: Int { rawValue }

    static func wasDeleted(_ error: Error) -> Bool {
        let nsError = error as NSError
        if nsError.domain == errorDomain { return nsError.code == sourceDeleted.rawValue }
        // An already-deleted chat has no owner field, so the client rules can
        // refuse the read before the transaction can report a missing document.
        return nsError.domain == FirestoreErrorDomain &&
            (nsError.code == FirestoreErrorCode.notFound.rawValue ||
             nsError.code == FirestoreErrorCode.permissionDenied.rawValue)
    }
}
