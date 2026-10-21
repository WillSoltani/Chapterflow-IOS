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
/// the outbox.
///
/// WP-EXT-02 changed what the app does, so it changed what the copy may say.
/// The app now imports each staged row into the signed-in account's own capture
/// store on the next open, and surfaces a row it could not attribute for the
/// reader to place. Both screens therefore name that destination, and this
/// guard requires the sentences that state it — pinned in the source AND in the
/// catalog that ships them, because a screen and its strings can drift apart.
///
/// What is still forbidden is what the build still does not do: nothing lands
/// in a Notebook. A book-scoped notebook entry needs a book and a chapter, which
/// a capture from another app does not carry, and D2-NOTEBOOK-SCOPE's safe
/// default is to preserve the content rather than send an incompatible write.
///
/// The guard remains two-sided: it fails if the copy outruns the app again, and
/// it fails if the importer is removed while the copy still promises placement.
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

    /// What both screens say: the destination the app actually reaches.
    private static let placedOnNextOpen =
        "ChapterFlow will add it to your captures the next time you open the app."

    /// The same promise for a capture no account could be named for: it is
    /// held, and the reader is asked. It still does not say the reader is
    /// signed out, because the extension cannot see that.
    private static let asksOnNextOpen =
        "ChapterFlow couldn't tell which account is signed in, so it's holding this "
        + "capture on this device and will ask where it belongs the next time you open the app."

    /// Outcomes no surface may state while nothing in the app performs them.
    ///
    /// Shorter than it was, and only because the app grew: "next time you open"
    /// and the which-account question are now things the importer does, and are
    /// required above rather than forbidden here. The Notebook entries are not,
    /// and stay forbidden.
    private static let unperformedPromises = [
        "in your Notebook",
        "Saved to Notebook",
        "filed into a book automatically",
        // CR2-third-party-extensions-policy-05: neither extension runs an Ask.
        "Ask ChapterFlow",
    ]

    // MARK: - The Action extension saves; it does not ask

    /// Every file that speaks for the Action extension: its screen, the
    /// controller that hosts it, the catalog that ships the screen's strings,
    /// and the Info.plist whose display name is the row a reader taps in the
    /// share sheet.
    private static let actionSurfaces = [
        "ActionExtension/ActionView.swift",
        "ActionExtension/ActionViewController.swift",
        "ActionExtension/Localizable.xcstrings",
        "ActionExtension/Info.plist",
    ]

    /// What the Action extension may not say, matched case-insensitively.
    ///
    /// The extension stages the selected question in the App Group outbox and
    /// the app files it with the reader's captures. Ask-the-Book is book-scoped
    /// (`POST /book/books/{bookId}/ask`) and runs only in the app, behind its
    /// own consent (OD-09); a question from another app carries no book, so
    /// nothing asks it and nothing answers it. The brain glyph read as "this
    /// gets answered", and `chapterflow://ask` was a route `DeepLink` never had.
    private static let unperformedAskPromises = [
        "Ask ChapterFlow",
        "ask about",
        "answer",
        "brain.head.profile",
        "chapterflow://ask",
    ]

    /// The share-sheet row: it names the save and the app it goes to.
    private static let actionDisplayName = "Save Question to ChapterFlow"
    /// The screen title and the primary button: the question is saved to the
    /// reader's captures, which `placedOnNextOpen` then locates exactly.
    private static let actionTitle = "Save Question"
    private static let actionPrimaryButton = "Save to Captures"

    // MARK: - Guards

    @Test("no extension screen promises a placement the app does not perform")
    func destinationCopyStatesOnlyWhatTheBuildDoes() throws {
        try requireTheAppImportsStagedCaptures()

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

    @Test("both screens name the destination the app actually reaches")
    func destinationCopySaysWhereTheCaptureActuallyIs() throws {
        try requireTheAppImportsStagedCaptures()

        // A reader is owed a destination; it just has to be the real one. Both
        // sentences are pinned exactly, in the source AND in the catalog that
        // ships them, because a screen and its strings can drift apart.
        for path in Self.screens + Self.catalogs {
            let text = try AppGroupSurfaceGuardTests.source(at: path)
            for sentence in [Self.placedOnNextOpen, Self.asksOnNextOpen] {
                #expect(text.contains(sentence), "\(path) no longer says: \(sentence)")
            }
        }
    }

    /// The other half of the promise: the app has the surface that fulfils it.
    ///
    /// Both screens now tell the reader they will be ASKED where an
    /// unattributed capture belongs. That sentence is only true while a screen
    /// exists that asks, so the question is pinned here next to the promise.
    @Test("the app has the screen the unattributed promise commits it to")
    func theAppAsksWhereAnUnattributedCaptureBelongs() throws {
        let screen = try AppGroupSurfaceGuardTests.source(
            at: "Packages/AppFeature/Sources/AppFeature/CapturedItemsView.swift"
        )
        #expect(
            screen.contains("Where should these go?"),
            "Nothing in the app asks where an unattributed capture belongs."
        )
        #expect(
            screen.contains("Add to this account"),
            "The reader is asked but given no way to answer."
        )
    }

    /// A store this process could not open is not an empty one, and the screen
    /// must have somewhere to say so.
    ///
    /// The read path used to answer an unaddressable App Group with no rows and
    /// no flag, so the captures screen drew its EMPTY state — "Nothing captured
    /// yet" — for a reader the share sheet had told "Saved". The state that
    /// replaces it is pinned here beside the copy it displaces, because a
    /// designed state that quietly goes away is the bug coming back.
    @Test("the app has a state for a shared store it could not read")
    func unreadableSharedStorageHasItsOwnState() throws {
        let screen = try AppGroupSurfaceGuardTests.source(
            at: "Packages/AppFeature/Sources/AppFeature/CapturedItemsView.swift"
        )
        #expect(
            screen.contains("Can't check your saved items"),
            "an App Group the app could not open has no state of its own on the captures screen"
        )
        #expect(
            screen.contains("sharedStorageIsUnavailable"),
            "the captures screen no longer distinguishes an unreachable store from an empty one"
        )
        // And the two states are not the same state.
        #expect(screen.contains("Nothing captured yet"))
    }

    /// A capture held because the account is not open yet must not be described
    /// as one waiting for a sign-in.
    ///
    /// `UnattributedCaptureReason.noPublishedIdentity` is documented at length
    /// for refusing exactly this inference; the screen made it anyway, for a
    /// session that is merely still preparing and — persistently — for one whose
    /// scope failed to build.
    @Test("nothing tells a reader to sign in for an account that is merely not open")
    func accountNotReadyIsNotDescribedAsSignedOut() throws {
        let screen = try AppGroupSurfaceGuardTests.source(
            at: "Packages/AppFeature/Sources/AppFeature/CapturedItemsView.swift"
        )
        #expect(
            screen.contains("Waiting for your account to open"),
            "an account that has not opened yet is still shown as a sign-in problem"
        )
        #expect(screen.contains("hasn't finished opening your account on this device"))
        #expect(screen.contains("Waiting for you to sign in"))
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

    /// CR2-third-party-extensions-policy-05.
    ///
    /// The Action extension was labelled "Ask ChapterFlow" and, after staging
    /// the question, called `extensionContext.open` on a `chapterflow://ask`
    /// link. Apple documents that call for the Today and iMessage extension
    /// points, not for Action extensions, and the app has no ask route anyway,
    /// so no ask ever ran. The extension now says what it
    /// does (it saves the question to the reader's captures) and simply closes
    /// once the outbox has confirmed the row.
    @Test("the Action screen, its catalog and Info.plist promise no ask or answer, and ActionViewController contains no extensionContext.open")
    func actionExtensionPromisesNoAskOrAnswer() throws {
        for path in Self.actionSurfaces {
            let text = try AppGroupSurfaceGuardTests.source(at: path).lowercased()
            for promise in Self.unperformedAskPromises {
                #expect(
                    !text.contains(promise.lowercased()),
                    "\(path) still implies an ask or an answer: \(promise)"
                )
            }
        }

        // The share-sheet row says what the extension does.
        let plistData = Data(try AppGroupSurfaceGuardTests.source(at: "ActionExtension/Info.plist").utf8)
        let plist = try PropertyListSerialization.propertyList(from: plistData, format: nil) as? [String: Any]
        #expect(
            plist?["CFBundleDisplayName"] as? String == Self.actionDisplayName,
            "the Action extension's share-sheet name no longer says it saves the question"
        )

        // So do the title and the button, in the screen AND in the catalog
        // that ships them (quoted, so "Save Question" does not match as a
        // prefix of a longer key).
        for path in ["ActionExtension/ActionView.swift", "ActionExtension/Localizable.xcstrings"] {
            let text = try AppGroupSurfaceGuardTests.source(at: path)
            for label in [Self.actionTitle, Self.actionPrimaryButton] {
                #expect(text.contains("\"\(label)\""), "\(path) no longer says: \(label)")
            }
        }

        // No attempt to launch the app from an Action extension: no open call
        // in any spelling, no responder-chain openURL, no app link.
        let controller = try AppGroupSurfaceGuardTests.source(
            at: "ActionExtension/ActionViewController.swift"
        )
        #expect(!controller.contains("extensionContext?.open"))
        #expect(!controller.contains("extensionContext!.open"))
        #expect(!controller.contains("extensionContext.open"))
        #expect(controller.range(of: #"\.open\s*\("#, options: .regularExpression) == nil)
        #expect(!controller.contains("openURL"))
        #expect(!controller.contains("chapterflow://"))
        // It still finishes the request, so a confirmed save closes the sheet.
        #expect(controller.contains("completeRequest("))
    }

    // MARK: - The precondition the copy is written for

    /// Fails if the importer goes away while the copy still promises placement.
    ///
    /// The inverse of the guard this replaced. That one fired when an importer
    /// LANDED, because the copy then described a build that no longer existed;
    /// this one fires when the importer LEAVES, for exactly the same reason.
    /// Either way the sentence and the behaviour move together.
    private func requireTheAppImportsStagedCaptures() throws {
        let drain = try AppGroupSurfaceGuardTests.source(
            at: "Packages/AppFeature/Sources/AppFeature/AppModel+Extensions.swift"
        )
        #expect(
            drain.contains("importStagedCaptures"),
            """
            Nothing in the app imports a staged capture any more, but the Share \
            and Action copy still tells the reader their capture will be added \
            to their captures on the next open.
            """
        )
    }
}
