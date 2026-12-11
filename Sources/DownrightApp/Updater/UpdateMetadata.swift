import Foundation

struct UpdateMetadata: Equatable {
    /// `CFBundleVersion` of the target build — Sparkle's ordering key.
    var versionString: String
    var displayVersionString: String
    var title: String?
    var itemDescription: String?
    var releaseNotesURL: URL?
    var infoURL: URL?
    var fullReleaseNotesURL: URL? = nil
    var contentLength: UInt64
    var isInformationOnly: Bool
    var isMajorUpgrade: Bool
    var isCritical: Bool
    var minimumSystemVersion: String?
}

struct UpdateFailure: Equatable {
    var message: String
    var technicalDetail: String?
    var code: Int
    var retryable: Bool

    static var generic: UpdateFailure {
        UpdateFailure(
            message: L10n.tr("Downright couldn't update."),
            technicalDetail: nil,
            code: -1,
            retryable: true
        )
    }

    init(error: Error) {
        let nsError = error as NSError
        message = nsError.localizedDescription.isEmpty
            ? L10n.tr("Downright couldn't update.")
            : nsError.localizedDescription
        technicalDetail = nsError.localizedRecoverySuggestion
            ?? nsError.localizedFailureReason
        code = nsError.code
        retryable = true
    }

    init(message: String, technicalDetail: String?, code: Int, retryable: Bool) {
        self.message = message
        self.technicalDetail = technicalDetail
        self.code = code
        self.retryable = retryable
    }
}
