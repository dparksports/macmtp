import Foundation

/// Behaviour differences between phones that the engine has to know about.
///
/// The defaults describe a phone that follows the MTP specification. A table of per-model
/// overrides (see `QuirkCatalog`) patches these after the phone has been identified.
public struct DeviceQuirks: Sendable, Codable, Equatable {
    /// GetPartialObject is missing or broken, so thumbnails and previews need a workaround.
    public var noPartialObject = false
    /// Renaming through SetObjectPropValue is missing or broken.
    public var noRename = false
    /// MoveObject is missing or broken.
    public var noMove = false
    /// The phone writes timestamps as UTC without marking them, instead of local time.
    public var datesAreUTC = false
    /// The phone doesn't echo transaction IDs, so mismatched ones must be tolerated.
    public var ignoresTransactionIDs = false
    /// Overrides the wait for the first packet after a command, for slow phones.
    public var responseTimeout: TimeInterval?
    /// Overrides the wait for the next packet of a data phase in progress.
    public var dataTimeout: TimeInterval?
    /// How long a cancelled download keeps discarding data before the phone is re-enumerated.
    public var drainLimit: TimeInterval = 3

    public init() {}

    public static let standard = DeviceQuirks()

    /// `self` with every value that `other` sets explicitly.
    public func merging(_ other: DeviceQuirks) -> DeviceQuirks {
        var merged = self
        if other.noPartialObject { merged.noPartialObject = true }
        if other.noRename { merged.noRename = true }
        if other.noMove { merged.noMove = true }
        if other.datesAreUTC { merged.datesAreUTC = true }
        if other.ignoresTransactionIDs { merged.ignoresTransactionIDs = true }
        if let responseTimeout = other.responseTimeout { merged.responseTimeout = responseTimeout }
        if let dataTimeout = other.dataTimeout { merged.dataTimeout = dataTimeout }
        if other.drainLimit != DeviceQuirks().drainLimit { merged.drainLimit = other.drainLimit }
        return merged
    }
}
