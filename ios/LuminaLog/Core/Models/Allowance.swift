import Foundation

/// Subscription tier. Raw values match the server (`GET /v1/credits`, the 402
/// bodies) and the RevenueCat entitlement ids.
enum SubscriptionTier: String, Codable, Equatable, Sendable {
    case free
    case pro
    case proPlus = "pro_plus"

    /// Name shown to the person.
    var displayName: String {
        switch self {
        case .free: return "Free"
        case .pro: return "Pro"
        case .proPlus: return "Max"
        }
    }
}

/// The monthly AI allowance of the signed-in account, from `GET /v1/credits`.
///
/// The server is the only authority: the app shows these numbers and never
/// computes a balance of its own. One credit is USD 0.01 of list value.
struct Allowance: Decodable, Equatable, Sendable {

    struct CatalogEntry: Decodable, Equatable, Sendable {
        var allowanceCredits: Double
    }

    var tier: SubscriptionTier
    var allowanceCredits: Double
    var purchasedCredits: Double = 0
    var purchasedUsedCredits: Double = 0
    var totalUsedCredits: Double { usedCredits + purchasedUsedCredits }
    var usedCredits: Double
    var remainingCredits: Double
    /// Credits used by things the person asked for.
    var userUsedCredits: Double
    /// Credits used by automatic processing.
    var backgroundUsedCredits: Double
    /// The part of the allowance automatic processing may not use.
    var backgroundReserveCredits: Double
    var periodStartMs: Int64?
    var resetsAtMs: Int64?
    /// Allowance per tier, keyed by the tier's raw value. Used for upgrade copy
    /// so the amounts are never compiled into the app.
    var catalog: [String: CatalogEntry]

    init(
        tier: SubscriptionTier = .free,
        allowanceCredits: Double = 0,
        usedCredits: Double = 0,
        remainingCredits: Double = 0,
        userUsedCredits: Double = 0,
        backgroundUsedCredits: Double = 0,
        backgroundReserveCredits: Double = 0,
        periodStartMs: Int64? = nil,
        resetsAtMs: Int64? = nil,
        catalog: [String: CatalogEntry] = [:]
    ) {
        self.tier = tier
        self.allowanceCredits = allowanceCredits
        self.usedCredits = usedCredits
        self.remainingCredits = remainingCredits
        self.userUsedCredits = userUsedCredits
        self.backgroundUsedCredits = backgroundUsedCredits
        self.backgroundReserveCredits = backgroundReserveCredits
        self.periodStartMs = periodStartMs
        self.resetsAtMs = resetsAtMs
        self.catalog = catalog
    }

    private enum CodingKeys: String, CodingKey {
        case tier, purchasedCredits, purchasedUsedCredits, allowanceCredits, usedCredits, remainingCredits, userUsedCredits
        case backgroundUsedCredits, backgroundReserveCredits, periodStartMs, resetsAtMs, catalog
    }

    /// Tolerant on purpose: a tier this build does not know reads as `free`
    /// (nothing is shown), and optional counters default to zero. A missing balance is unknown.
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let rawTier = try c.decode(String.self, forKey: .tier)
        tier = SubscriptionTier(rawValue: rawTier) ?? .free
        allowanceCredits = try c.decodeIfPresent(Double.self, forKey: .allowanceCredits) ?? 0
        purchasedCredits = try c.decodeIfPresent(Double.self, forKey: .purchasedCredits) ?? 0
        purchasedUsedCredits = try c.decodeIfPresent(Double.self, forKey: .purchasedUsedCredits) ?? 0
        usedCredits = try c.decodeIfPresent(Double.self, forKey: .usedCredits) ?? 0
        remainingCredits = try c.decode(Double.self, forKey: .remainingCredits)
        userUsedCredits = try c.decodeIfPresent(Double.self, forKey: .userUsedCredits) ?? 0
        backgroundUsedCredits = try c.decodeIfPresent(Double.self, forKey: .backgroundUsedCredits) ?? 0
        backgroundReserveCredits = try c.decodeIfPresent(Double.self, forKey: .backgroundReserveCredits) ?? 0
        periodStartMs = try c.decodeIfPresent(Int64.self, forKey: .periodStartMs)
        resetsAtMs = try c.decodeIfPresent(Int64.self, forKey: .resetsAtMs)
        catalog = (try? c.decodeIfPresent([String: CatalogEntry].self, forKey: .catalog)) ?? [:]
    }

    enum Level { case available, low, empty }

    // The API total already includes purchased credits and excludes active holds.
    var level: Level {
        if remainingCredits <= 0 { return .empty }
        return remainingCredits <= max(1, allowanceCredits * 0.1) ? .low : .available
    }

    var balanceTitle: String {
        switch level {
        case .available: return "AI credits"
        case .low: return "Low AI credits"
        case .empty: return "No AI credits available"
        }
    }

    var balanceText: String {
        let amount = AllowanceFormat.balance(remainingCredits)
        return remainingCredits == 1 ? "1 credit left" : "\(amount) credits left"
    }

    var planSummary: String {
        let count = AllowanceFormat.credits(allowanceCredits)
        if tier == .free {
            return allowanceCredits == 30 ? "Free · 30 welcome AI credits" : "Free · \(count) AI credits this period"
        }
        return "\(tier.displayName) · \(count) AI credits / month"
    }

    var guidance: String? {
        if remainingCredits > 0 && purchasedCredits > 0 && usedCredits >= allowanceCredits {
            return "Only requests you start can use purchased credits."
        }
        switch level {
        case .available: return nil
        case .low: return "You’re running low on AI credits. Add credits or wait for your next reset."
        case .empty: return "Keep writing in your journal for free. Add credits or wait for your next reset."
        }
    }

    var hasSubscription: Bool { tier == .pro || tier == .proPlus }

    var resetsAt: Date? { resetsAtMs.map(AllowanceFormat.date(fromMs:)) }

    /// Share of the allowance already used, clamped to 0...1.
    var usedFraction: Double {
        guard allowanceCredits > 0 else { return 0 }
        return min(1, max(0, usedCredits / allowanceCredits))
    }

    /// Monthly allowance of a tier from the server catalog, when it is known.
    func catalogAllowance(for tier: SubscriptionTier) -> Double? {
        catalog[tier.rawValue]?.allowanceCredits
    }
}

/// One metered call in the usage list (`GET /v1/credits/usage`). Never carries
/// prompt, reply or journal content.
struct AllowanceUsageItem: Decodable, Equatable, Identifiable, Sendable {
    var id: String
    var atMs: Int64
    var feature: String
    /// `user` or `background`.
    var origin: String
    var credits: Double
    var model: String?

    var at: Date { AllowanceFormat.date(fromMs: atMs) }
    var isAutomatic: Bool { origin == AIRequestOrigin.background.rawValue }
}

struct MeasuredCreditPeriod: Decodable, Equatable, Sendable {
    let startMs: Int64
    let endMs: Int64
    let manual: Double
    let automatic: Double
    var total: Double { manual + automatic }
}

struct AllowanceUsagePage: Decodable, Equatable, Sendable {
    var measuredPeriod: MeasuredCreditPeriod? = nil
    var items: [AllowanceUsageItem]
    /// Pass as `before` to load the next page; nil when there is no more.
    var nextBefore: Int64?
}

/// A hosted AI call the server refused with HTTP 402.
struct AllowanceRefusal: Decodable, Equatable, Sendable {

    enum Reason: String, Decodable, Equatable, Sendable {
        /// No subscription (and no personal provider key).
        case proRequired = "pro_required"
        /// The monthly allowance is used.
        case allowanceExhausted = "allowance_exhausted"
        /// An automatic call below the part reserved for the person's own requests.
        case allowanceReserved = "allowance_reserved"
    }

    var reason: Reason
    var tier: SubscriptionTier?
    var remainingCredits: Double?
    var resetsAtMs: Int64?
    var upgradeTier: SubscriptionTier?

    init(
        reason: Reason,
        tier: SubscriptionTier? = nil,
        remainingCredits: Double? = nil,
        resetsAtMs: Int64? = nil,
        upgradeTier: SubscriptionTier? = nil
    ) {
        self.reason = reason
        self.tier = tier
        self.remainingCredits = remainingCredits
        self.resetsAtMs = resetsAtMs
        self.upgradeTier = upgradeTier
    }

    private enum CodingKeys: String, CodingKey {
        case error, tier, remainingCredits, resetsAtMs, upgradeTier
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        reason = try c.decode(Reason.self, forKey: .error)
        tier = (try? c.decodeIfPresent(String.self, forKey: .tier)).flatMap { $0 }.flatMap(SubscriptionTier.init(rawValue:))
        remainingCredits = try? c.decodeIfPresent(Double.self, forKey: .remainingCredits)
        resetsAtMs = try? c.decodeIfPresent(Int64.self, forKey: .resetsAtMs)
        upgradeTier = (try? c.decodeIfPresent(String.self, forKey: .upgradeTier)).flatMap { $0 }.flatMap(SubscriptionTier.init(rawValue:))
    }

    var resetsAt: Date? { resetsAtMs.map(AllowanceFormat.date(fromMs:)) }

    /// Decodes a 402 body. Returns nil for any other status and for a body this
    /// build does not understand, so an unknown refusal stays a plain HTTP error.
    static func decode(statusCode: Int, body: String) -> AllowanceRefusal? {
        guard statusCode == 402, let data = body.data(using: .utf8) else { return nil }
        return try? JSONDecoder().decode(AllowanceRefusal.self, from: data)
    }

    /// Sentence shown where a screen prints the error text of a failed request.
    var message: String {
        switch reason {
        case .proRequired:
            return "This needs an Argo Pro subscription."
        case .allowanceExhausted:
            if let resetsAt {
                return "No AI credits are available. Your plan resets on \(AllowanceFormat.day(resetsAt))."
            }
            return "No AI credits are available. Check your balance before retrying."
        case .allowanceReserved:
            return "Automatic processing is paused until your AI credits reset."
        }
    }
}

/// Number and date formatting shared by the allowance screens.
enum AllowanceFormat {

    static func date(fromMs ms: Int64) -> Date {
        Date(timeIntervalSince1970: Double(ms) / 1_000)
    }

    static func balance(_ value: Double) -> String {
        if value > 0 && value < 0.01 { return "<\(preciseCredits(0.01))" }
        return preciseCredits(max(0, value))
    }

    /// Whole credits with a grouping separator, for example "1,587".
    static func credits(_ value: Double) -> String {
        value.formatted(.number.precision(.fractionLength(0)))
    }

    /// Up to two decimals, for one metered call, for example "1.22".
    static func preciseCredits(_ value: Double) -> String {
        value.formatted(.number.precision(.fractionLength(0...2)))
    }

    /// A calendar day, for example "January 15".
    static func day(_ date: Date) -> String {
        date.formatted(.dateTime.month(.wide).day())
    }

    static func dayAndTime(_ date: Date) -> String {
        date.formatted(.dateTime.month(.abbreviated).day().hour().minute())
    }
}
