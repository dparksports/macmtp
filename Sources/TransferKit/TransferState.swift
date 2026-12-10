import Foundation

/// What to do when a file is already there under the same name.
public enum CollisionPolicy: String, Codable, Sendable, CaseIterable {
    /// Leave the file that's there and give the new one another name: "Photo 2.jpg".
    case keepBoth
    /// Replace the file that's there.
    case overwrite
    /// Leave the file that's there and don't copy the new one.
    case skip
    /// Leave the file that's there when it is the same file, judged by size and date, and
    /// otherwise keep both. Meant for importing, where the same photos come round again.
    case skipIfSame
}

/// Why a transfer is waiting rather than under way.
public enum PauseReason: String, Codable, Sendable, Equatable {
    /// The phone isn't connected at the moment. The transfer carries on when it is.
    case phoneDisconnected
    /// The phone ran out of space.
    case phoneFull
    /// The app quit, or the Mac went to sleep, with the transfer under way.
    case interrupted
    /// The person pressed pause.
    case user

    public var message: String {
        switch self {
        case .phoneDisconnected: return "Waiting for the phone to be connected."
        case .phoneFull: return "The phone is out of space."
        case .interrupted: return "Interrupted last time. Ready to start again."
        case .user: return "Paused."
        }
    }
}

/// Why a transfer didn't happen.
public enum TransferFailure: Error, Sendable, Equatable {
    /// The phone ran out of space.
    case phoneFull
    /// It was on the phone when the transfer was queued and isn't any more.
    case phoneFileMissing
    /// The file to upload isn't on the Mac any more.
    case localFileMissing
    /// The phone turned the transfer down.
    case rejected(String)
    case failed(String)

    public var message: String {
        switch self {
        case .phoneFull: return "The phone is out of storage space."
        case .phoneFileMissing: return "It isn't on the phone any more."
        case .localFileMissing: return "The file isn't on this Mac any more."
        case .rejected(let reason), .failed(let reason): return reason
        }
    }
}

/// Why a transfer had nothing to do.
public enum SkipReason: Sendable, Equatable {
    /// Something with that name is already on the Mac.
    case alreadyThere(URL)
    /// The same file, by size and date, is already on the Mac.
    case sameFile(URL)
    /// Something with that name is already on the phone.
    case alreadyOnPhone
}

/// How a transfer ended, when it went well.
public enum TransferOutcome: Sendable, Equatable {
    case copied(bytes: UInt64, to: URL)
    case replaced(bytes: UInt64, at: URL)
    case skipped(SkipReason)
}

public enum TransferState: Sendable, Equatable {
    case waiting
    case running(progress: Double, bytes: UInt64, total: UInt64?)
    case paused(PauseReason)
    case finished(TransferOutcome)
    case failed(TransferFailure)
    case cancelled

    public var isRunning: Bool {
        if case .running = self { return true }
        return false
    }

    /// Where a finished download landed, when it's finished that way.
    public var landedAt: URL? {
        switch self {
        case .finished(.copied(_, let url)), .finished(.replaced(_, let url)), .finished(.skipped(.alreadyThere(let url))), .finished(.skipped(.sameFile(let url))):
            return url
        default:
            return nil
        }
    }

    /// How far along, from 0 to 1. Nil unless running.
    public var progress: Double? {
        if case .running(let progress, _, _) = self { return progress }
        return nil
    }

    /// Nothing more will happen without someone asking.
    public var isSettled: Bool {
        switch self {
        case .finished, .failed, .cancelled: return true
        case .waiting, .running, .paused: return false
        }
    }

    /// Whether asking for it again would do anything.
    public var canBeRetried: Bool {
        switch self {
        case .failed, .cancelled, .paused: return true
        case .waiting, .running, .finished: return false
        }
    }
}
