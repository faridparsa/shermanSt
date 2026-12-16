import Foundation
import ShermanStCore

/// Immutable Terminal operation plan retained by CanonicalCommitEffect.
/// It binds the exact spawn plan and root descriptor object that the local
/// resolver validated. It is a data carrier only; it cannot start a process.
struct CanonicalTerminalEffectPlan: CanonicalEffectPlan, Sendable {
    let operationID: String
    let intentFingerprint: String
    let root: CommitRootToken
    let kind: CanonicalEffectKind = .terminalSpawn
    let requiredApprovalBinding: ApprovalBinding?
    let requiredApprovalRequirement: ApprovalRequirement?
    let requiredGrant: CanonicalGrantBinding?
    let planFingerprint: String
    let spawnPlan: TerminalSpawnPlan

    init?(
        operationID: String,
        intentFingerprint: String,
        root: CommitRootToken,
        spawnPlan: TerminalSpawnPlan,
        requiredApprovalBinding: ApprovalBinding? = nil,
        requiredApprovalRequirement: ApprovalRequirement? = nil,
        requiredGrant: CanonicalGrantBinding? = nil
    ) {
        guard !operationID.isEmpty,
              !intentFingerprint.isEmpty,
              root.descriptor === spawnPlan.canonicalRootDescriptor,
              !spawnPlan.canonicalFingerprint.isEmpty else {
            return nil
        }
        self.operationID = operationID
        self.intentFingerprint = intentFingerprint
        self.root = root
        self.requiredApprovalBinding = requiredApprovalBinding
        self.requiredApprovalRequirement = requiredApprovalRequirement
        self.requiredGrant = requiredGrant
        self.planFingerprint = spawnPlan.canonicalFingerprint
        self.spawnPlan = spawnPlan
    }
}
