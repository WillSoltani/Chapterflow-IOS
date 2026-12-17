import Foundation
import Testing

/// Package tests share one main actor. On a loaded CI runner a synchronous
/// sibling (a full-screen render) can hold it for several seconds, which is
/// longer than the timeout of a `waitUntil`. That time is not the awaited
/// work being slow: the work never got a turn.
@MainActor
@Suite("waitUntil under a main-actor stall")
struct WaitUntilStallTests {

    @MainActor
    private final class Flag {
        var isSet = false
    }

    @Test("a main-actor stall longer than the timeout does not use up the wait")
    func stallIsNotATimeout() async {
        let done = Flag()
        Task {
            // Hold the main actor past the whole timeout, as a render does.
            usleep(300_000)
            // Only now does the awaited work get its first turn.
            try? await Task.sleep(for: .milliseconds(10))
            done.isSet = true
        }
        await waitUntil(timeout: .milliseconds(100)) { done.isSet }
        #expect(done.isSet)
    }
}
