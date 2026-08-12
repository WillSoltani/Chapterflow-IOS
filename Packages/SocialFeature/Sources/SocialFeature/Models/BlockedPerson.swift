import Foundation

// MARK: - BlockedPerson

/// One person on the acting account's blocked list, as this device can honestly
/// describe them.
///
/// The row carries two different facts and never conflates them:
///
/// - ``isBlocked`` — whether the block is in force HERE. This is what every
///   other surface filters on, so it is what decides whether the person is
///   currently hidden from the user.
/// - ``delivery`` — what the SERVER has said about the most recent thing the
///   user asked for about this person. Recorded by the dispatcher, never
///   inferred from a row's absence.
///
/// A block the server refused is still a block the user asked for, so it is
/// listed, in force, and says plainly that the server has not taken it. An
/// unblock the server has not settled keeps the person listed too — otherwise
/// the only screen that could offer its retry would drop them the moment they
/// were un-hidden locally, and a refused unblock would be invisible forever.
public struct BlockedPerson: Sendable, Equatable, Identifiable {

    public var id: String { userId }

    public let userId: String
    /// How this device knows them, remembered when the user blocked them.
    /// `nil` when there is no local record — a block placed on another device.
    public let displayName: String?
    /// When the block was asked for on this device, if this device asked.
    public let blockedAt: Date?
    /// Whether the block is in force on this device right now.
    public let isBlocked: Bool
    /// What the server said about the latest ask about this person.
    public let delivery: SafetyDeliveryState

    public init(
        userId: String,
        displayName: String?,
        blockedAt: Date?,
        isBlocked: Bool,
        delivery: SafetyDeliveryState
    ) {
        self.userId = userId
        self.displayName = displayName
        self.blockedAt = blockedAt
        self.isBlocked = isBlocked
        self.delivery = delivery
    }

    // MARK: - Copy
    //
    // Computed here rather than in the view so the sentence a user reads about
    // their own safety can be asserted without rendering anything.

    /// A trimmed, non-empty name, or `nil` when this device never had one.
    public var name: String? {
        guard let trimmed = displayName?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty else { return nil }
        return trimmed
    }

    /// What to call them in a list. Never an empty row.
    public var title: String { name ?? "Someone you blocked" }

    /// The state line. Distinguishes "blocked, and the server has it" from
    /// "blocked here, and the server has not" — the difference between a block
    /// that holds everywhere and one that holds only on this device.
    public var statusTitle: String {
        if isBlocked {
            switch delivery {
            case .confirmed: return "Blocked"
            case .queued, .unknown: return "Blocked on this device"
            case .failed: return "Blocked here only"
            }
        }
        switch delivery {
        case .failed: return "Unblock not sent"
        default: return "Unblocking"
        }
    }

    /// The sentence under it. Says what is true, including when nothing has
    /// been heard back.
    public var statusDetail: String {
        if isBlocked {
            switch delivery {
            case .confirmed:
                return "They can't pair with you, nudge you, or see your progress."
            case .queued, .unknown:
                return "They're hidden here. We'll tell the server as soon as you're online."
            case .failed:
                return "They stay hidden here, but the server hasn't accepted this block yet."
            }
        }
        switch delivery {
        case .failed:
            return "They're visible again here, but the server still has your block."
        default:
            return "They're visible again here. We'll tell the server as soon as you're online."
        }
    }

    /// Only a block that is actually in force can be lifted.
    public var offersUnblock: Bool { isBlocked }

    /// A retry is offered exactly when work is held — never as decoration on a
    /// state where there is nothing held to re-arm.
    public var offersRetry: Bool { delivery == .failed }

    /// One sentence for VoiceOver, so status is never carried by layout alone.
    public var accessibilityDescription: String {
        "\(title). \(statusTitle). \(statusDetail)"
    }
}
