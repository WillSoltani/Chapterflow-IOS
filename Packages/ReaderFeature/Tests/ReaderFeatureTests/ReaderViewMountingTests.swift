import SwiftUI
import Testing
import Foundation
import CoreKit
import DesignSystem
import Models
import Persistence
@testable import ReaderFeature

// MARK: - What the reader actually mounts

/// The state the reader *shows*, as opposed to the state it holds.
///
/// `ReaderOfflineTreatmentTests` proves the model reaches the offline state and
/// counts the queued writes. Nothing proved the screen puts that on screen — and
/// an unmounted DS-00 treatment is exactly the defect WP-READER-02 exists to fix
/// (AGENTS §3: no visible control that is unwired, and no state treatment that is
/// specified but not mounted).
///
/// The render guards next door cannot close this: `ImageRenderer` answers a
/// bitmap, and a bitmap only proves the screen laid out. Deleting
/// `.overlay(alignment: .top) { syncStateTreatment }` from `ReaderView.loadedView`
/// leaves every one of them green. These tests read the view tree the reader
/// actually builds, so that deletion turns this file red.
///
/// The walk finds `OfflineBannerView` because `.overlay(alignment:content:)`
/// stores the built overlay in the view value rather than a closure — the same
/// reason the check stays honest if the treatment is moved or re-wrapped, and
/// fails the moment it stops being built at all.
@MainActor
@Suite("Reader view mounting")
struct ReaderViewMountingTests {

    // MARK: - Helpers

    /// The first view of type `T` in `value`'s reflected tree, if any.
    private func firstView<T>(_ type: T.Type, in value: Any, depth: Int = 0) -> T? {
        if let match = value as? T { return match }
        // SwiftUI trees are wide but shallow; the bound keeps a pathological
        // structure from turning a failed search into a hang.
        guard depth < 24 else { return nil }
        for child in Mirror(reflecting: value).children {
            if let match = firstView(type, in: child.value, depth: depth + 1) { return match }
        }
        return nil
    }

    private func reader(
        suite: String,
        chapterResponse: Result<ChapterResponse, Error>? = nil,
        isOffline: Bool,
        queuedWrites: Int = 0
    ) async -> ReaderModel {
        let repository = chapterResponse.map { FakeReaderRepository(chapterResponse: $0) }
            ?? FakeReaderRepository()
        let model = ReaderModel(
            bookId: "b-atomic-habits",
            chapterNumber: 1,
            variantFamily: .emh,
            repository: repository,
            preferences: AppPreferences(defaults: UserDefaults(suiteName: suite)),
            isConnected: { !isOffline }
        )
        model.load()
        await waitUntil(timeout: .seconds(5)) {
            if case .loading = model.phase { return false }
            return true
        }
        // The model is being inspected, not lived in: stop the poll so the flags
        // stay exactly where this test puts them.
        model.stopConnectivityWatch()
        model.isOffline = isOffline
        model.queuedWriteCount = queuedWrites
        return model
    }

    // MARK: - Tests

    @Test("a reader serving cached content offline mounts the DS-00 offline treatment")
    func offlineTreatmentIsMountedOverContent() async {
        let model = await reader(suite: "cf.test.mount.offline", isOffline: true, queuedWrites: 4)
        #expect(model.isOffline)

        let banner = firstView(OfflineBannerView.self, in: ReaderView(readerModel: model).body)

        let mounted = try? #require(
            banner,
            "the reader read from cache with no connection and said nothing: OfflineBannerView is not mounted in ReaderView"
        )
        #expect(mounted?.isOffline == true)
        #expect(
            mounted?.pendingCount == 4,
            "the queued-write count never reaches the pill — queued writes are still invisible"
        )
    }

    @Test("the queued-write count the pill carries is the reader's own count")
    func queuedWriteCountReachesThePill() async {
        let model = await reader(suite: "cf.test.mount.queued", isOffline: true, queuedWrites: 1)

        let banner = firstView(OfflineBannerView.self, in: ReaderView(readerModel: model).body)
        #expect(banner?.pendingCount == 1)

        // The count is read at render time, not captured once at mount.
        model.queuedWriteCount = 7
        let updated = firstView(OfflineBannerView.self, in: ReaderView(readerModel: model).body)
        #expect(updated?.pendingCount == 7)
    }

    @Test("a connected reader mounts no offline treatment")
    func connectedReaderMountsNothing() async {
        let model = await reader(suite: "cf.test.mount.online", isOffline: false)

        let banner = firstView(OfflineBannerView.self, in: ReaderView(readerModel: model).body)

        #expect(
            banner == nil,
            "the reader claimed to be offline while it was connected"
        )
    }

    @Test("a reader that could not load shows the failure treatment, not the pill")
    func failedReaderShowsTheFailureTreatment() async {
        // The two halves of the offline story are different treatments: the pill
        // is for content that is readable, `CFErrorState` for content that is not.
        // Showing both would say the chapter is here and not here at once.
        let model = await reader(
            suite: "cf.test.mount.failed",
            chapterResponse: .failure(URLError(.notConnectedToInternet)),
            isOffline: true
        )
        guard case .failed = model.phase else {
            Issue.record("the reader loaded a chapter it was supposed to fail on")
            return
        }

        let view = ReaderView(readerModel: model).body
        #expect(firstView(OfflineBannerView.self, in: view) == nil)
        #expect(
            firstView(CFErrorState.self, in: view) != nil,
            "a reader that could not load its chapter showed no failure treatment"
        )
    }

    /// The button label `CFErrorState` was given; it draws no button without one.
    private func failureAction(_ error: AppError, suite: String) async throws -> String? {
        let model = await reader(suite: suite, chapterResponse: .failure(error), isOffline: false)
        let state = try #require(firstView(CFErrorState.self, in: ReaderView(readerModel: model).body))
        let label = Mirror(reflecting: state).children.first { $0.label == "retryLabel" }
        return try #require(label).value as? String
    }

    // The chapter GET runs the free-book check too, and its copy names support.
    @Test("a free-book refusal offers support, not a retry")
    func freeBookRefusalOffersSupport() async throws {
        let refusals: [AppError] = [
            .rateLimited(retryAfter: nil, scope: .freeBookReview),
            .server(code: "email_verification_required", message: "m", requestId: nil, refusal: .forbidden),
        ]
        for refusal in refusals {
            #expect(try await failureAction(refusal, suite: "cf.test.mount.freebook") == "Contact Support")
        }
        #expect(try await failureAction(.offline, suite: "cf.test.mount.retry") == "Try Again")
        #expect(try await failureAction(
            .server(code: "chapter_locked", message: "m", requestId: nil, refusal: .forbidden),
            suite: "cf.test.mount.locked"
        ) == nil)
    }
}

// MARK: - Stage 4: loading, measure, chip targets, VoiceOver immersion

/// CL-129, CL-130, NL-codex-reconcile-14 and CL-058, read from the views the
/// reader really builds (the same Mirror walk as the suite above).
@MainActor
@Suite("Reader loading, measure, targets and VoiceOver actions")
struct ReaderLoopSurfaceMountingTests {

    private func firstView<T>(_ type: T.Type, in value: Any, depth: Int = 0) -> T? {
        if let match = value as? T { return match }
        guard depth < 32 else { return nil }
        for child in Mirror(reflecting: value).children {
            if let match = firstView(type, in: child.value, depth: depth + 1) { return match }
        }
        return nil
    }

    /// Whether any value in the reflected tree has a type whose name starts with `prefix`.
    private func containsType(prefixed prefix: String, in value: Any, depth: Int = 0) -> Bool {
        if String(describing: type(of: value)).hasPrefix(prefix) { return true }
        guard depth < 32 else { return false }
        return Mirror(reflecting: value).children.contains {
            containsType(prefixed: prefix, in: $0.value, depth: depth + 1)
        }
    }

    private func controlsModel(_ name: String) throws -> ReaderControlsModel {
        let key = "test.reader.stage4.\(name)"
        let defaults = try #require(UserDefaults(suiteName: key))
        defaults.removePersistentDomain(forName: key)
        return ReaderControlsModel(
            chapter: previewChapterRaw,
            bookId: "b-atomic-habits",
            variantFamily: .emh,
            preferences: AppPreferences(defaults: defaults),
            store: KeyValueStore(defaults: defaults)
        )
    }

    // MARK: N — the loading phase is a skeleton (CL-129)

    @Test("the loading phase mounts ReaderSkeletonView and no ProgressView")
    func loadingPhaseMountsTheSkeleton() throws {
        let model = ReaderModel(
            bookId: "b-atomic-habits",
            chapterNumber: 1,
            variantFamily: .emh,
            repository: FakeReaderRepository(),
            preferences: AppPreferences(defaults: UserDefaults(suiteName: "cf.test.mount.skeleton")),
            isConnected: { true }
        )
        guard case .loading = model.phase else {
            Issue.record("a reader that was never loaded is not in its loading phase")
            return
        }
        let body = ReaderView(readerModel: model).body
        #expect(firstView(ReaderSkeletonView.self, in: body) != nil, "the loading phase mounts no ReaderSkeletonView")
        #expect(!containsType(prefixed: "ProgressView<", in: body), "a bare ProgressView is still the loading treatment")

        let skeleton = ReaderSkeletonView().body
        #expect(firstView(CFSkeleton.self, in: skeleton) != nil, "the skeleton is not built from CFSkeleton")
        #expect(firstView(ReadableWidthModifier.self, in: skeleton) != nil, "the skeleton's bars are not at the column's measure")
        #expect(!containsType(prefixed: "ProgressView<", in: skeleton))
    }

    // MARK: O — the column's measure is the design system's (CL-130)

    @Test("the block column carries ReadableWidthModifier and no raw maxWidth number")
    func blockColumnCarriesTheReadableMeasure() throws {
        let list = ReaderBlockListView(
            blocks: Array(ReaderContentBuilder().build(from: previewChapterEMH).prefix(3)),
            appearance: .default
        )
        #expect(firstView(ReadableWidthModifier.self, in: list.body) != nil, "the block column has no readable measure")

        let source = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .appending(path: "../../Sources/ReaderFeature/Views/ReaderBlockListView.swift")
        let text = try String(contentsOf: source, encoding: .utf8)
        #expect(!text.contains("maxWidth: 680"), "ReaderBlockListView still caps the column with a raw 680")
        #expect(
            text.range(of: #"maxWidth: *[0-9]"#, options: .regularExpression) == nil,
            "ReaderBlockListView sets a raw numeric maxWidth instead of .readableWidth()"
        )
    }

    // MARK: P — the chips are a 44 pt target (NL-codex-reconcile-14)

    @Test("the depth and tone chips' minimum height is at least 44 pt")
    func chipMinimumHeightIsATouchTarget() {
        #expect(ReaderToolbar.chipMinHeight >= 44)
    }

    // MARK: Q — VoiceOver can do what the coordinate tap does (CL-058)

    /// The accessibility attachment on the reading column — the `ModifiedContent`
    /// whose content is the column (``ReaderScrollColumn``) and whose modifier is
    /// SwiftUI's accessibility attachment. Nil when the column carries none.
    private func readingColumnAttachment(in value: Any, depth: Int = 0) -> Any? {
        let mirror = Mirror(reflecting: value)
        if String(describing: type(of: value)).hasPrefix("ModifiedContent<"),
           let modifier = mirror.children.first(where: { $0.label == "modifier" })?.value,
           String(describing: type(of: modifier)) == "AccessibilityAttachmentModifier",
           let content = mirror.children.first(where: { $0.label == "content" })?.value,
           containsType(prefixed: "ReaderScrollColumn", in: content) {
            return modifier
        }
        guard depth < 32 else { return nil }
        for child in mirror.children {
            if let found = readingColumnAttachment(in: child.value, depth: depth + 1) { return found }
        }
        return nil
    }

    /// The text of the reflected attachment, for reading its action names and value.
    private func described(_ attachment: Any) -> String {
        var out = ""
        dump(attachment, to: &out, maxDepth: 40)
        return out
    }

    /// The attachment on the column a fresh surface over `model` builds.
    private func attachment(_ model: ReaderControlsModel) throws -> Any {
        try #require(
            readingColumnAttachment(in: ReaderControlSurface(model: model).body),
            "the reading column carries no accessibility actions: VoiceOver cannot do what the tap does"
        )
    }

    /// SwiftUI keeps an action's handler as a closure over a type it does not
    /// export, so the test cannot call it through the view. It reads the view for
    /// the two named actions and the state value instead, and calls the same
    /// ``ReaderColumnAccessibilityAction/perform(on:)`` both handlers call.
    @Test("the reading column offers named VoiceOver actions that flip immersion and the toolbar, and says the state")
    func readingColumnOffersImmersionAndToolbarActions() throws {
        let model = try controlsModel("Q")
        let shown = described(try attachment(model))
        #expect(shown.contains("key: \"Enter focus mode\""), "no 'Enter focus mode' action on the reading column")
        #expect(shown.contains("key: \"Hide reader controls\""), "no 'Hide reader controls' action on the reading column")
        #expect(shown.contains("\"Reader controls shown\""), "the column does not say the controls are showing")
        #expect(shown.components(separatedBy: "AnyAccessibilityAction\n").count - 1 == 2, "the column offers exactly the two actions")

        // Immersion: in, the toolbar goes with it, and the column offers the way out.
        ReaderColumnAccessibilityAction.focusMode.perform(on: model)
        #expect(model.isFocusModeActive)
        #expect(!model.isToolbarVisible)
        let immersed = described(try attachment(model))
        #expect(immersed.contains("key: \"Exit focus mode\""))
        #expect(immersed.contains("\"Focus mode on\""))
        ReaderColumnAccessibilityAction.focusMode.perform(on: model)
        #expect(!model.isFocusModeActive)
        #expect(model.isToolbarVisible)

        // The toolbar alone.
        ReaderColumnAccessibilityAction.toolbar.perform(on: model)
        #expect(!model.isToolbarVisible)
        #expect(!model.isFocusModeActive)
        let hidden = described(try attachment(model))
        #expect(hidden.contains("key: \"Show reader controls\""))
        #expect(hidden.contains("\"Reader controls hidden\""))
    }
}
