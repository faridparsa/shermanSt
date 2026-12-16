import Foundation
import ShermanStCore

func runSensitiveGrantStoreChecks(now: Date) async -> Int {
    let authority = CanonicalCommitAuthority()
    let store = SensitiveGrantStore(authority: authority)
    let secondStoreFacade = SensitiveGrantStore(authority: authority)
    let folder = ScopedLocation(rootIdentifier: "home-root", pathComponents: ["Users", "tester", "vault"])
    let child = ScopedLocation(rootIdentifier: "home-root", pathComponents: ["Users", "tester", "vault", "record.json"])
    let purpose = "inspect requested credential metadata"
    let expiry = now.addingTimeInterval(24 * 60 * 60)
    var count = 0

    let created = await store.createLocally(category: .password, folder: folder, purpose: purpose, now: now, expiresAt: expiry)
    require(created != nil, "local grant store accepts a narrow valid grant")
    count += 1
    guard let record = created else { return count }
    require(record.grant.origin == .localControlPanel && !record.grant.revoked, "store assigns local origin and active state")
    count += 1
    require(await secondStoreFacade.localRecords().contains(where: { $0.id == record.id }), "separate store façades read the same canonical grant record")
    count += 1
    require(await store.evaluateRead(category: .password, target: child, purpose: purpose, now: now) == .allow, "store authorizes an in-scope read from its own record")
    count += 1
    require(await store.evaluateRead(category: .password, target: child, purpose: "other purpose", now: now) == .deny(.grantPurposeMismatch), "store enforces exact purpose")
    count += 1
    require(await store.evaluateRead(category: .privateKey, target: child, purpose: purpose, now: now) == .deny(.grantCategoryMismatch), "store does not broaden password grant to private keys")
    count += 1
    require(await store.evaluateRead(category: .password, target: ScopedLocation(rootIdentifier: "home-root", pathComponents: ["Users", "tester", "vault-old", "x"]), purpose: purpose, now: now) == .requireLocalGrant(category: .password), "store does not treat sibling path prefix as covered")
    count += 1
    require(await store.evaluateRead(category: .password, target: child, purpose: purpose, now: expiry) == .deny(.grantExpired), "store denies grant at exact expiry")
    count += 1
    require(await store.evaluateRead(category: .password, target: ScopedLocation(rootIdentifier: "home-root", pathComponents: ["Users", ".."]), purpose: purpose, now: now) == .deny(.missingSensitiveTarget), "store denies noncanonical target instead of requesting a new grant")
    count += 1
    require(await store.createLocally(category: .password, folder: folder, purpose: "  ", now: now, expiresAt: expiry) == nil, "store rejects blank purpose")
    count += 1
    require(await store.createLocally(category: .password, folder: ScopedLocation(rootIdentifier: "home-root", pathComponents: []), purpose: purpose, now: now, expiresAt: expiry) == nil, "store rejects broad root grant")
    count += 1
    require(await store.createLocally(category: .password, folder: ScopedLocation(rootIdentifier: "home-root", pathComponents: ["Users", ".."]), purpose: purpose, now: now, expiresAt: expiry) == nil, "store rejects noncanonical folder")
    count += 1
    require(await store.createLocally(category: .password, folder: ScopedLocation(rootIdentifier: "  ", pathComponents: ["Users", "tester"]), purpose: purpose, now: now, expiresAt: expiry) == nil, "store rejects blank root identity")
    count += 1
    require(await store.createLocally(category: .password, folder: folder, purpose: purpose, now: now, expiresAt: now.addingTimeInterval(OperationPolicy.maximumGrantLifetime + 1)) == nil, "store rejects lifetime beyond 30 days")
    count += 1
    require(await store.createLocally(category: .password, folder: folder, purpose: purpose, now: now, expiresAt: now) == nil, "store rejects zero-length grant")
    count += 1
    require(await store.revokeLocally(id: record.id), "local revocation updates stored grant")
    count += 1
    require(await store.evaluateRead(category: .password, target: child, purpose: purpose, now: now) == .deny(.grantRevoked), "revoked grant immediately denies subsequent authorization")
    count += 1
    require(await secondStoreFacade.evaluateRead(category: .password, target: child, purpose: purpose, now: now) == .deny(.grantRevoked), "revocation through one store façade is immediately visible through another")
    count += 1
    require(!(await store.revokeLocally(id: record.id)), "duplicate revocation is rejected")
    count += 1
    require(await store.localRecords().first(where: { $0.id == record.id })?.grant.revoked == true, "local listing exposes revoked status metadata")
    count += 1
    let empty = SensitiveGrantStore()
    require(await empty.evaluateRead(category: .password, target: child, purpose: purpose, now: now, localGrantFlowAvailable: false) == .deny(.approvalInterfaceUnavailable), "missing local grant flow fails closed")
    count += 1
    return count
}