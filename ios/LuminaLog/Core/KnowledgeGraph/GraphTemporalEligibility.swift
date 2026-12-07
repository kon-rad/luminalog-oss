import Foundation

/// A missing date is not evidence that a fact was true at a specific time.
/// Callers may communicate uncertainty, but must not present it as a match.
enum GraphTemporalMatch: Equatable {
    case eligible
    case ineligible
    case uncertain
}

enum GraphTemporalEligibility {
    /// A nil `asOf` means the current moment. Validity is a half-open interval
    /// [validFrom, validTo), not a source's observed or creation timestamp.
    static func evaluate(_ fact: UserFact, asOf: Date?, now: Date) -> GraphTemporalMatch {
        guard fact.status != .rejected else { return .ineligible }
        if let from = fact.validFrom, let to = fact.validTo, to <= from { return .uncertain }
        if fact.status == .active, let from = fact.validFrom, from > now { return .uncertain }
        if fact.status == .active, let to = fact.validTo, to <= now { return .uncertain }
        if fact.status == .invalidated, let to = fact.validTo, to > now { return .uncertain }
        let at = asOf ?? now
        // A current record cannot establish a future truth.
        guard at <= now else { return .uncertain }
        if let from = fact.validFrom, at < from { return .ineligible }
        if let to = fact.validTo, at >= to { return .ineligible }
        if asOf == nil {
            return fact.status == .active ? .eligible : .ineligible
        }
        guard fact.validFrom != nil else { return .uncertain }
        if fact.status == .invalidated && fact.validTo == nil { return .uncertain }
        return .eligible
    }
}
