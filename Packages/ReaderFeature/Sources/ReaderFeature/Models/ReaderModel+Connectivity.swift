import Foundation
import CoreKit

// MARK: - Offline treatment

/// The reader's offline treatment for the half of the story that still works.
@MainActor
extension ReaderModel {

    /// Re-reads the connectivity probe and the outbox.
    public func refreshOfflineTreatment() async {
        // Implemented in the fix commit.
    }

    /// Starts watching connectivity while a chapter is on screen.
    func startConnectivityWatch() {
        // Implemented in the fix commit.
    }

    /// Stops the connectivity watch.
    func stopConnectivityWatch() {
        // Implemented in the fix commit.
    }
}
