import Testing

/// Polls `condition` every 5 ms on the main actor until it returns `true`.
/// Records a test failure if the condition is still false after `timeout` of checks.
///
/// The budget is counted in checks, not read from a clock. Package tests share one
/// main actor, and a synchronous sibling can hold it for seconds on a loaded CI
/// runner. A clock would charge that stall to work that never got a turn.
@MainActor
func waitUntil(
    timeout: Duration = .seconds(2),
    _ condition: () async -> Bool
) async {
    let interval = Duration.milliseconds(5)
    for _ in 0..<Int(timeout / interval) {
        if await condition() { return }
        try? await Task.sleep(for: interval)
    }
    if await condition() { return }
    Issue.record("waitUntil timed out after \(timeout)")
}
