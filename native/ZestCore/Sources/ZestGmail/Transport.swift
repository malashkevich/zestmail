import ZestCore
import Foundation

/// Translation of transport errors into `BackendError`. Cancellation stays cancellation.
func mapTransportError(_ error: any Error) -> any Error {
    if error is CancellationError || error is BackendError { return error }
    if let urlError = error as? URLError {
        if urlError.code == .cancelled { return CancellationError() }
        return BackendError.offline
    }
    return BackendError.server(status: 0, message: String(describing: type(of: error)))
}
