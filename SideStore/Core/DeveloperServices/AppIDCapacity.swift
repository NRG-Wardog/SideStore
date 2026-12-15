//
//  AppIDCapacity.swift
//  SideStore
//
//  Copyright © 2026 SideStore. All rights reserved.
//

import Foundation

// App ID capacity is an Apple-side fact. This file never guesses one.
//
// Only two kinds of numbers may be presented:
//   * the count of App IDs Apple returned in the current inventory, and
//   * the documented free-account policy of 10 registered App IDs per
//     7-day window (`Team.maximumFreeAppIDs`, `OperationError`'s
//     "Cannot register more than 10 App IDs within a 7 day period", and
//     `DeveloperPortalResultCodes.maximumAppIDLimitReached`).
//
// Apple does not publish a paid-account App ID limit through the developer
// portal API, and it does not expose reserved identifiers left behind by a
// deletion. Both are therefore reported as unknown, never as a number.

enum AppIDCapacityLimitBasis: String, Equatable, Sendable {
    // 10 App IDs per 7-day window is the free-account policy this product
    // already encodes. It is a policy, not a live reading from Apple.
    case freeAccountPolicy
    // Paid or unknown account: Apple exposes no number through the API.
    case notPublishedByApple
}

enum AppIDCapacityAccountType: String, Equatable, Sendable {
    case free
    case individual
    case organization
    case unknown

    init(portalType: String) {
        switch portalType.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "free": self = .free
        case "individual": self = .individual
        case "organization": self = .organization
        default: self = .unknown
        }
    }

    var isFree: Bool { self == .free }
}

enum AppIDCapacityUnknownReason: String, Equatable, Sendable {
    // No usable App ID inventory was read from Apple.
    case inventoryUnavailable
    // Apple does not publish this account's App ID limit.
    case accountLimitNotPublished
    // SideStore has no configured active-app limit to compare against.
    case activeAppLimitNotReported
}

enum AppIDCapacityAvailability: Equatable, Sendable {
    // A source that actually knows the remaining count. No current source
    // provides this for App IDs; it exists so a future authoritative reading
    // cannot be confused with an upper bound.
    case exact(Int)
    // Derived only from the visible inventory: the real remaining count can
    // be lower because Apple keeps deleted identifiers reserved until expiry.
    case upperBound(Int)
    case unknown(AppIDCapacityUnknownReason)

    var number: Int? {
        switch self {
        case .exact(let value), .upperBound(let value): return max(0, value)
        case .unknown: return nil
        }
    }
}

enum AppIDCapacityDecision: Equatable, Sendable {
    // Proven by an exact availability reading.
    case sufficient
    // The requirement fits the upper bound, but reserved identifiers may
    // still reduce the real capacity. Never presented as guaranteed.
    case possiblySufficient
    case insufficient(required: Int, available: Int)
    case unknown(AppIDCapacityUnknownReason)

    static func evaluate(requiredNew: Int, availability: AppIDCapacityAvailability) -> AppIDCapacityDecision {
        let required = max(0, requiredNew)
        switch availability {
        case .exact(let available):
            let capacity = max(0, available)
            return required <= capacity ? .sufficient : .insufficient(required: required, available: capacity)
        case .upperBound(let available):
            let capacity = max(0, available)
            // Only a requirement above the upper bound is a definite stop.
            return required > capacity ? .insufficient(required: required, available: capacity)
                : .possiblySufficient
        case .unknown(let reason):
            return .unknown(reason)
        }
    }
}

enum AppIDCapacityAuthority: String, Equatable, Sendable {
    // Read successfully from Apple for this presentation.
    case authoritative
    // Last successful read, still inside the freshness window.
    case cached
    // Last successful read, older than the freshness window or followed by
    // a failed read.
    case stale
    // Nothing usable was ever read.
    case unavailable
}

enum AppIDCapacityPolicy {
    // Mirrors the existing free-account policy constant. A contract test
    // keeps this equal to Team.maximumFreeAppIDs.
    static let freeAccountAppIDLimit = 10
    // An inventory older than this cannot be presented as current.
    static let freshness: TimeInterval = 5 * 60

    static func applicableLimit(for accountType: AppIDCapacityAccountType) -> Int? {
        accountType.isFree ? freeAccountAppIDLimit : nil
    }

    static func limitBasis(for accountType: AppIDCapacityAccountType) -> AppIDCapacityLimitBasis {
        accountType.isFree ? .freeAccountPolicy : .notPublishedByApple
    }

    // Expired entries may or may not still occupy a slot, and hidden reserved
    // identifiers can only make the real count worse. Counting every
    // unexpired identifier therefore yields a true upper bound: occupied is at
    // least the unexpired visible set in either case.
    static func availability(registeredCount: Int?, expiredCount: Int = 0,
                             applicableLimit: Int?) -> AppIDCapacityAvailability {
        guard let registeredCount else { return .unknown(.inventoryUnavailable) }
        guard let applicableLimit else { return .unknown(.accountLimitNotPublished) }
        let unexpired = max(0, registeredCount - max(0, expiredCount))
        return .upperBound(max(0, applicableLimit - unexpired))
    }

    static func authority(observedAt: Date?, now: Date, latestReadSucceeded: Bool) -> AppIDCapacityAuthority {
        guard let observedAt, observedAt.timeIntervalSince1970.isFinite else { return .unavailable }
        let age = now.timeIntervalSince(observedAt)
        if latestReadSucceeded && age <= freshness { return .authoritative }
        if age <= freshness { return .cached }
        return .stale
    }
}

struct AppIDInventoryEntry: Equatable, Sendable {
    let identifier: String
    let bundleIdentifier: String
    let expirationDate: Date?

    func isExpired(at now: Date) -> Bool {
        guard let expirationDate, expirationDate.timeIntervalSince1970.isFinite else { return false }
        return expirationDate <= now
    }
}

struct AppIDInventory: Equatable, Sendable {
    let entries: [AppIDInventoryEntry]
    let observedAt: Date

    var bundleIdentifiers: [String] { entries.map(\.bundleIdentifier) }
}

struct AppIDCapacitySummary: Equatable, Sendable {
    let accountType: AppIDCapacityAccountType
    let limitBasis: AppIDCapacityLimitBasis
    let applicableLimit: Int?
    let registeredAppIDs: Int?
    let expiredAppIDs: Int?
    let availability: AppIDCapacityAvailability
    let activeAppLimit: Int?
    let activeAppUsage: Int?
    let observedAt: Date?
    let authority: AppIDCapacityAuthority

    static func make(accountType: AppIDCapacityAccountType,
                     inventory: AppIDInventory?,
                     authority: AppIDCapacityAuthority,
                     activeAppLimit: Int?,
                     activeAppUsage: Int?,
                     now: Date) -> AppIDCapacitySummary {
        let limit = AppIDCapacityPolicy.applicableLimit(for: accountType)
        let registered = inventory?.entries.count
        let expired = inventory.map { value in
            value.entries.filter { $0.isExpired(at: now) }.count
        }
        return AppIDCapacitySummary(
            accountType: accountType,
            limitBasis: AppIDCapacityPolicy.limitBasis(for: accountType),
            applicableLimit: limit,
            registeredAppIDs: registered,
            expiredAppIDs: expired,
            availability: AppIDCapacityPolicy.availability(registeredCount: registered,
                expiredCount: expired ?? 0, applicableLimit: limit),
            activeAppLimit: activeAppLimit,
            activeAppUsage: activeAppUsage,
            observedAt: inventory?.observedAt,
            authority: authority)
    }

    // The stored authority is a fact about the read. Age is evaluated at
    // presentation time so an old success can never keep saying "current".
    func authority(at now: Date) -> AppIDCapacityAuthority {
        guard let observedAt, observedAt.timeIntervalSince1970.isFinite else {
            return authority == .authoritative ? .unavailable : authority
        }
        return now.timeIntervalSince(observedAt) > AppIDCapacityPolicy.freshness ? .stale : authority
    }

    // Active apps are separate from registered App IDs: an installed app
    // consumes an active slot, while a registered identifier consumes an App
    // ID slot even when nothing is installed under it.
    var activeAppAvailability: AppIDCapacityAvailability {
        guard let activeAppUsage, let activeAppLimit else {
            // Paid accounts do not report the free-account active-app limit;
            // that is absence of a number, not an unlimited claim.
            return .unknown(.activeAppLimitNotReported)
        }
        return .upperBound(max(0, activeAppLimit - activeAppUsage))
    }
}

struct AppIDRequirement: Equatable, Sendable {
    let mainBundleIdentifier: String
    let extensionBundleIdentifiers: [String]

    init(mainBundleIdentifier: String, extensionBundleIdentifiers: [String] = []) {
        self.mainBundleIdentifier = mainBundleIdentifier
        self.extensionBundleIdentifiers = extensionBundleIdentifiers
    }

    // Case-insensitive unique identifiers, main bundle first. Apple treats
    // bundle identifiers as case-insensitive for uniqueness; the portal's
    // spelling is preserved by the inventory side.
    var identifiers: [String] {
        var seen = Set<String>()
        return ([mainBundleIdentifier] + extensionBundleIdentifiers).filter { identifier in
            !identifier.isEmpty && seen.insert(identifier.lowercased()).inserted
        }
    }
}

struct AppIDRequirementPlan: Equatable, Sendable {
    let required: [String]
    let reusable: [String]
    let missing: [String]
    let availability: AppIDCapacityAvailability
    let decision: AppIDCapacityDecision

    static func make(requirement: AppIDRequirement,
                     registeredBundleIdentifiers: [String]?,
                     expiredBundleIdentifiers: Set<String> = [],
                     availability: AppIDCapacityAvailability) -> AppIDRequirementPlan {
        let required = requirement.identifiers
        guard let registeredBundleIdentifiers else {
            return AppIDRequirementPlan(required: required, reusable: [], missing: required,
                                        availability: availability,
                                        decision: .unknown(.inventoryUnavailable))
        }
        let expired = Set(expiredBundleIdentifiers.map { $0.lowercased() })
        let registered = Dictionary(registeredBundleIdentifiers.filter { !$0.isEmpty }
            .map { ($0.lowercased(), $0) }, uniquingKeysWith: { first, _ in first })
        // An expired identifier is still registered, but it is not proof that
        // the profile can be issued again.
        let reusable = required.compactMap { identifier -> String? in
            guard !expired.contains(identifier.lowercased()) else { return nil }
            return registered[identifier.lowercased()]
        }
        let reusableKeys = Set(reusable.map { $0.lowercased() })
        let missing = required.filter { !reusableKeys.contains($0.lowercased()) }
        return AppIDRequirementPlan(required: required, reusable: reusable, missing: missing,
                                    availability: availability,
                                    decision: .evaluate(requiredNew: missing.count, availability: availability))
    }

    var requiredExtensions: Int {
        max(0, required.count - 1)
    }
}
