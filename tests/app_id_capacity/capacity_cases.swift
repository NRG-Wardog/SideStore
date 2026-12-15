import Foundation

// Controlled facts only. No Apple session, network or database exists here;
// the production policy is compiled unchanged next to this fixture.
var checks = 0
func check(_ condition: Bool, _ name: String) {
    precondition(condition, name)
    checks += 1
}

let now = Date()

// Account type determines whether a limit applies at all.
check(AppIDCapacityAccountType(portalType: "free") == .free, "free-type")
check(AppIDCapacityAccountType(portalType: " Individual ") == .individual, "individual-type")
check(AppIDCapacityAccountType(portalType: "organization") == .organization, "organization-type")
check(AppIDCapacityAccountType(portalType: "something-new") == .unknown, "unknown-type")
check(AppIDCapacityPolicy.applicableLimit(for: .free) == 10, "free-limit")
check(AppIDCapacityPolicy.applicableLimit(for: .individual) == nil, "paid-limit-not-invented")
check(AppIDCapacityPolicy.applicableLimit(for: .organization) == nil, "org-limit-not-invented")
check(AppIDCapacityPolicy.applicableLimit(for: .unknown) == nil, "unknown-limit-not-invented")
check(AppIDCapacityPolicy.limitBasis(for: .free) == .freeAccountPolicy, "free-basis")
check(AppIDCapacityPolicy.limitBasis(for: .individual) == .notPublishedByApple, "paid-basis")

// Availability: only visible inventory plus the policy. Never exact.
check(AppIDCapacityPolicy.availability(registeredCount: 7, applicableLimit: 10) == .upperBound(3), "upper-bound")
check(AppIDCapacityPolicy.availability(registeredCount: 10, applicableLimit: 10) == .upperBound(0), "upper-bound-zero")
check(AppIDCapacityPolicy.availability(registeredCount: 12, applicableLimit: 10) == .upperBound(0), "upper-bound-clamped")
// Expired entries may no longer occupy a slot, so they cannot lower the bound.
check(AppIDCapacityPolicy.availability(registeredCount: 3, expiredCount: 1, applicableLimit: 10) == .upperBound(8), "upper-bound-expired")
check(AppIDCapacityPolicy.availability(registeredCount: 7, applicableLimit: nil) == .unknown(.accountLimitNotPublished), "unknown-paid")
check(AppIDCapacityPolicy.availability(registeredCount: nil, applicableLimit: 10) == .unknown(.inventoryUnavailable), "unknown-inventory")

// Decisions: exact proves; upper bound only rejects.
check(AppIDCapacityDecision.evaluate(requiredNew: 0, availability: .exact(0)) == .sufficient, "exact-zero")
check(AppIDCapacityDecision.evaluate(requiredNew: 1, availability: .exact(1)) == .sufficient, "exactly-sufficient")
check(AppIDCapacityDecision.evaluate(requiredNew: 1, availability: .exact(2)) == .sufficient, "exact-surplus")
check(AppIDCapacityDecision.evaluate(requiredNew: 2, availability: .exact(1)) == .insufficient(required: 2, available: 1), "exact-insufficient")
check(AppIDCapacityDecision.evaluate(requiredNew: 1, availability: .upperBound(1)) == .possiblySufficient, "boundary-is-not-proof")
check(AppIDCapacityDecision.evaluate(requiredNew: 2, availability: .upperBound(1)) == .insufficient(required: 2, available: 1), "bounded-insufficient")
check(AppIDCapacityDecision.evaluate(requiredNew: 1, availability: .unknown(.inventoryUnavailable)) == .unknown(.inventoryUnavailable), "unknown-decision")
check(AppIDCapacityDecision.evaluate(requiredNew: -3, availability: .exact(0)) == .sufficient, "negative-required-clamped")

// Freshness and authority.
check(AppIDCapacityPolicy.authority(observedAt: nil, now: now, latestReadSucceeded: true) == .unavailable, "authority-none")
check(AppIDCapacityPolicy.authority(observedAt: now.addingTimeInterval(-10), now: now, latestReadSucceeded: true) == .authoritative, "authority-fresh")
check(AppIDCapacityPolicy.authority(observedAt: now.addingTimeInterval(-10), now: now, latestReadSucceeded: false) == .cached, "authority-cached")
check(AppIDCapacityPolicy.authority(observedAt: now.addingTimeInterval(-3600), now: now, latestReadSucceeded: true) == .stale, "authority-stale")
check(AppIDCapacityPolicy.authority(observedAt: now.addingTimeInterval(-3600), now: now, latestReadSucceeded: false) == .stale, "authority-stale-failed")

// Expired identifiers are reported separately but still occupy the visible
// inventory; nothing silently subtracts them from the count.
let inventory = AppIDInventory(entries: [
    AppIDInventoryEntry(identifier: "A1", bundleIdentifier: "com.example.main", expirationDate: now.addingTimeInterval(-60)),
    AppIDInventoryEntry(identifier: "A2", bundleIdentifier: "com.example.ext", expirationDate: now.addingTimeInterval(600)),
    AppIDInventoryEntry(identifier: "A3", bundleIdentifier: "com.example.other", expirationDate: nil)
], observedAt: now)
let freeSummary = AppIDCapacitySummary.make(accountType: .free, inventory: inventory,
    authority: .authoritative, activeAppLimit: 3, activeAppUsage: 2, now: now)
check(freeSummary.applicableLimit == 10, "summary-limit")
check(freeSummary.registeredAppIDs == 3, "summary-registered")
check(freeSummary.expiredAppIDs == 1, "summary-expired")
check(freeSummary.availability == .upperBound(8), "summary-upper-bound")
check(freeSummary.activeAppAvailability == .upperBound(1), "summary-active-available")
check(freeSummary.authority == .authoritative, "summary-authority")
check(freeSummary.authority(at: now.addingTimeInterval(60)) == .authoritative, "summary-authority-fresh")
check(freeSummary.authority(at: now.addingTimeInterval(3600)) == .stale, "summary-authority-ages-to-stale")
let fullActive = AppIDCapacitySummary.make(accountType: .free, inventory: inventory,
    authority: .authoritative, activeAppLimit: 3, activeAppUsage: 3, now: now)
check(fullActive.activeAppAvailability == .upperBound(0), "summary-active-full")
check(AppIDCapacityDecision.evaluate(requiredNew: 1, availability: fullActive.activeAppAvailability) == .insufficient(required: 1, available: 0), "summary-active-insufficient")
let paidSummary = AppIDCapacitySummary.make(accountType: .individual, inventory: inventory,
    authority: .authoritative, activeAppLimit: nil, activeAppUsage: 0, now: now)
check(paidSummary.applicableLimit == nil, "summary-paid-limit")
check(paidSummary.availability == .unknown(.accountLimitNotPublished), "summary-paid-unknown")
let unavailable = AppIDCapacitySummary.make(accountType: .free, inventory: nil,
    authority: .unavailable, activeAppLimit: nil, activeAppUsage: nil, now: now)
check(unavailable.registeredAppIDs == nil, "summary-no-inventory-count")
check(unavailable.availability == .unknown(.inventoryUnavailable), "summary-no-inventory")
check(unavailable.observedAt == nil, "summary-no-date")

// Reuse is an exact, case-insensitive identity match. A registered App ID is
// not an installed app, and a different identifier is never "close enough".
let reuse = AppIDRequirementPlan.make(
    requirement: AppIDRequirement(mainBundleIdentifier: "com.example.main",
                                  extensionBundleIdentifiers: ["com.example.ext"]),
    registeredBundleIdentifiers: ["COM.EXAMPLE.MAIN"],
    availability: .upperBound(1))
check(reuse.required == ["com.example.main", "com.example.ext"], "requirement-order")
check(reuse.reusable == ["COM.EXAMPLE.MAIN"], "requirement-reuse-case-insensitive")
check(reuse.missing == ["com.example.ext"], "requirement-missing")
check(reuse.requiredExtensions == 1, "requirement-extension-count")
check(reuse.decision == .possiblySufficient, "requirement-possibly")

// Extension-dependent requirement: each embedded extension needs one App ID
// when separate profiles are used.
let extensions = AppIDRequirementPlan.make(
    requirement: AppIDRequirement(mainBundleIdentifier: "com.example.main",
        extensionBundleIdentifiers: ["com.example.main.share", "com.example.main.widget", "com.example.main.process"]),
    registeredBundleIdentifiers: ["com.example.main"],
    availability: .upperBound(2))
check(extensions.requiredExtensions == 3, "extensions-three")
check(extensions.missing.count == 3, "extensions-missing-three")
check(extensions.decision == .insufficient(required: 3, available: 2), "extensions-insufficient")

// Duplicate identifiers (including casing) count once.
let deduped = AppIDRequirement(mainBundleIdentifier: "com.example.main",
    extensionBundleIdentifiers: ["COM.EXAMPLE.MAIN", "com.example.main.share", "com.example.main.share"])
check(deduped.identifiers.count == 2, "requirement-dedupe")

// An expired identifier is still listed, but it is not proof of a usable
// reuse slot.
let expiredReuse = AppIDRequirementPlan.make(
    requirement: AppIDRequirement(mainBundleIdentifier: "com.example.expired"),
    registeredBundleIdentifiers: ["com.example.expired"],
    expiredBundleIdentifiers: ["com.example.expired"],
    availability: .upperBound(0))
check(expiredReuse.reusable.isEmpty, "expired-not-reusable")
check(expiredReuse.missing == ["com.example.expired"], "expired-counted-missing")
check(expiredReuse.decision == .insufficient(required: 1, available: 0), "expired-insufficient")

// A failed inventory read is not an empty inventory.
let unknownInventory = AppIDRequirementPlan.make(
    requirement: AppIDRequirement(mainBundleIdentifier: "com.example.main"),
    registeredBundleIdentifiers: nil,
    availability: .unknown(.inventoryUnavailable))
check(unknownInventory.missing == ["com.example.main"], "unknown-inventory-missing")
check(unknownInventory.decision == .unknown(.inventoryUnavailable), "unknown-inventory-decision")

print("APP_ID_CAPACITY_PASS cases=\(checks)")
