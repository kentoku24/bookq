import BookqCore

extension ImagePipelineError {
    /// nil when the load was called off or never began: that says nothing
    /// about the page.
    var cause: PageFailure.Cause? {
        switch self {
        case .decodeFailed: return .undecodable
        case .unavailable(let status?): return .status(status)
        case .unavailable(nil): return .noAnswer
        case .notConfigured, .cancelled: return nil
        }
    }

    init(_ cause: PageFailure.Cause) {
        switch cause {
        case .undecodable: self = .decodeFailed
        case .status(let status): self = .unavailable(status: status)
        case .noAnswer: self = .unavailable(status: nil)
        }
    }
}

extension PageFailure {
    /// What an error of `ImagePipeline.image` means to the reader.
    init(_ error: any Error) {
        self = (error as? ImagePipelineError)?.cause.map(PageFailure.init) ?? .temporary
    }
}
