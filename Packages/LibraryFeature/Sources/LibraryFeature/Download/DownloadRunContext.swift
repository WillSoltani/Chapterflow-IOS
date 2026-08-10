import Foundation

/// The book whose transfer task the current execution context is running inside.
///
/// Deleting a download cancels that book's run and then waits for it to wind
/// down. When the caller IS that run — anything the transfer itself invokes,
/// however deep — the wait is a task awaiting its own completion, which never
/// returns: the run task is stranded forever and every screen watching it is
/// left on the fraction it last saw.
///
/// The value is task-local, so it travels with the run through every actor hop
/// and every helper it calls instead of relying on each call site to pass a
/// "do not wait on me" flag by hand. `DownloadManager` sets it around the run
/// body and reads it before any wait on a run task.
enum DownloadRunContext {

    /// The book id of the run executing in the current task, or `nil` when the
    /// caller is not inside a transfer.
    @TaskLocal static var executingRunBookId: String?
}
