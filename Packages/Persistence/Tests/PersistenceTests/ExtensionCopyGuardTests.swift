import Foundation
import Testing
@testable import Persistence

// MARK: - ExtensionCopyGuardTests

/// What the Share and Action screens are allowed to tell a reader about where
/// their capture goes.
///
/// WP-EXT-01 makes the *save* truthful: nothing says "Saved" until the row is in
/// the App Group outbox and a re-read found it there. This suite guards the
/// sentence that comes after it — the destination — against the same failure in
/// the other direction. Naming a destination is a claim about the app, not about
/// the outbox, and the app currently performs no placement: the only production
/// consumer of `extension.outbox` reads the rows, keeps them for WP-EXT-02 to
/// attribute, and shows nothing. Copy that promises a Notebook entry or a
/// which-account question on the next open states a checkable outcome this build
/// does not produce, and a reader who checks finds nothing.
///
/// The guard is deliberately two-sided. It fails if the copy promises placement
/// while nothing places, AND it fails when an importer lands, because the
/// held-on-this-device wording is written for a build that places nothing and
/// must be revisited in the same change that makes placement real.
@Suite("Extension destination copy")
struct ExtensionCopyGuardTests {

    /// The two screens that speak to the reader about a capture.
    private static let screens = [
        "ShareExtension/ShareView.swift",
        "ActionExtension/ActionView.swift",
    ]

    /// The shipped strings. A stale catalog entry is still shippable copy, and
    /// a translator works from the catalog, not from the Swift file.
    private static let catalogs = [
        "ShareExtension/Localizable.xcstrings",
        "ActionExtension/Localizable.xcstrings",
    ]

    /// What both screens say instead: where the capture actually is right now.
    private static let heldForAccount =
        "ChapterFlow is holding it on this device for the account signed in here, "
        + "until it can place it."

    /// The same fact for a capture no account could be named for. It does not
    /// say the reader is signed out, because the extension cannot see that.
    private static let heldUnattributed =
        "ChapterFlow couldn't tell which account is signed in, so it's holding this "
        + "capture on this device rather than filing it under the wrong account."

    /// Outcomes no surface may state while nothing in the app performs them.
    private static let unperformedPromises = [
        "in your Notebook",
        "Saved to Notebook",
        "will ask which account",
        "next time you open",
        "ask it within the app",
    ]

    // MARK: - Guards

    @Test("no extension screen promises a placement the app does not perform")
    func destinationCopyStatesOnlyWhatTheBuildDoes() throws {
        try requireTheOutboxIsStillOnlyHeld()

        for path in Self.screens + Self.catalogs {
            let text = try AppGroupSurfaceGuardTests.source(at: path)
            for promise in Self.unperformedPromises {
                #expect(
                    !text.contains(promise),
                    "\(path) still tells the reader: \(promise)"
                )
            }
        }
    }

    @Test("both screens say what is true instead: the capture is held here")
    func destinationCopySaysWhereTheCaptureActuallyIs() throws {
        try requireTheOutboxIsStillOnlyHeld()

        // A reader is owed a destination; it just has to be the real one. Both
        // sentences are pinned exactly, in the source AND in the catalog that
        // ships them, because a screen and its strings can drift apart.
        for path in Self.screens + Self.catalogs {
            let text = try AppGroupSurfaceGuardTests.source(at: path)
            for sentence in [Self.heldForAccount, Self.heldUnattributed] {
                #expect(text.contains(sentence), "\(path) no longer says: \(sentence)")
            }
        }
    }

    /// An absent published fingerprint is not an observation that nobody is
    /// signed in — the extension cannot see sign-in state at all — so no screen
    /// may say so, and the reason itself is named for what was read.
    @Test("nothing tells a reader they are signed out on an inference")
    func absentIdentityIsNeverReportedAsSignedOut() throws {
        for path in Self.screens + Self.catalogs + ["SharedExtensionKit/ExtensionTokenCheck.swift"] {
            let text = try AppGroupSurfaceGuardTests.source(at: path)
            #expect(
                !text.contains("Nobody is signed in"),
                "\(path) states as fact something the extension cannot observe"
            )
        }
        // Named by raw value on purpose: the guard is about the spelling that
        // reaches disk and the reader, so it must not compile away with a rename.
        #expect(!UnattributedCaptureReason.allCases.contains { $0.rawValue.contains("StoredSession") })
        #expect(UnattributedCaptureReason.allCases.contains { $0.rawValue == "noPublishedIdentity" })
    }

    // MARK: - The precondition the copy is written for

    /// Fails once anything imports a staged row.
    ///
    /// If you are here because you just wrote the importer (WP-EXT-02): that is
    /// the change that makes a destination sentence sayable. Update the Share
    /// and Action copy and the catalogs in the same commit, then update this
    /// guard to require the new sentence rather than forbid the old one.
    private func requireTheOutboxIsStillOnlyHeld() throws {
        let drain = try AppGroupSurfaceGuardTests.source(
            at: "Packages/AppFeature/Sources/AppFeature/AppModel+Extensions.swift"
        )
        #expect(
            drain.contains("preserving for account attribution"),
            """
            The extension outbox is no longer merely held for attribution. \
            The Share and Action destination copy is written for a build that \
            places nothing and must be revisited in the same change.
            """
        )
    }
}
