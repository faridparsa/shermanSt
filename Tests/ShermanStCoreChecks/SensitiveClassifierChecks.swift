import Foundation
import ShermanStCore

func runSensitiveClassifierChecks() -> Int {
    var checks = 0
    func check(_ condition: Bool, _ message: String) {
        require(condition, message)
        checks += 1
    }

    // CLS-001: only an explicitly typed field in a supported, validated schema is sensitive.
    let passwordField = StructuredFieldEvidence(schemaIdentifier: "test.password-record",
        schemaVersion: "1", schemaIsSupportedAndValidated: true,
        fieldIdentifier: "credential", semanticType: "password")
    let classifiedPassword = SensitiveDataClassifier.classify(metadata:
        SensitiveItemMetadata(itemIdentifier: "item-password", structuredField: passwordField))
    check(classifiedPassword == .password(reason: .validatedPasswordFieldType),
          "CLS-001: validated password field alone is classified")
    check(classifiedPassword.reasonCode == .validatedPasswordFieldType,
          "CLS-001: evidence reason contains metadata reason only")

    // CLS-002: item-level authoritative private-key metadata is sufficient.
    check(SensitiveDataClassifier.classify(metadata:
        SensitiveItemMetadata(itemIdentifier: "key-item", itemIsAuthoritativelyMarkedPrivateKey: true))
        == .privateKey(reason: .authoritativePrivateKeyItemMetadata),
        "CLS-002: authoritative item-level private-key metadata is classified")

    // CLS-003: store/container presence never classifies every item in it.
    check(SensitiveDataClassifier.classify(metadata:
        SensitiveItemMetadata(itemIdentifier: "password-store", isContainerOnlyEvidence: true))
        == .notSensitive(reason: .containerHasNoItemLevelEvidence),
        "CLS-003: container-only evidence is not classified")

    // CLS-004: names, extensions, public-key and certificate labels are not private-key evidence.
    check(SensitiveDataClassifier.classify(metadata:
        SensitiveItemMetadata(itemIdentifier: "id_rsa.pub", filenameOrExtensionLooksKeyLike: true))
        == .notSensitive(reason: .nameOrExtensionOnly),
        "CLS-004: key-like filename alone is not classified")
    let publicKey = Data("ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAA-test".utf8)
    check(PrivateKeyFormatProbe.inspect(publicKey, inspectionAuthorized: true)
        == .notSensitive(reason: .malformedOrUnsupportedKeyFormat),
        "CLS-004: public-key text is not classified as private")

    // CLS-005: arbitrary high-entropy values are not inspected or heuristically classified.
    check(SensitiveDataClassifier.classify(metadata:
        SensitiveItemMetadata(itemIdentifier: "opaque-value"))
        == .notSensitive(reason: .noAuthoritativeSensitiveEvidence),
        "CLS-005: arbitrary values without schema evidence are not classified")

    // CLS-006: unsupported password-like field names remain ambiguous.
    let unsupportedField = StructuredFieldEvidence(schemaIdentifier: "unknown.schema",
        schemaVersion: "?", schemaIsSupportedAndValidated: false,
        fieldIdentifier: "password", semanticType: "string")
    check(SensitiveDataClassifier.classify(metadata:
        SensitiveItemMetadata(itemIdentifier: "unknown-password", structuredField: unsupportedField))
        == .ambiguous(reason: .unsupportedSchemaLabelOnly),
        "CLS-006: unsupported password label remains ambiguous")

    // CLS-007/008: the format parser cannot inspect without an explicit local authorization input.
    let pkcs8DER = Data([0x30, 0x0B, 0x02, 0x01, 0x00, 0x30, 0x03, 0x06, 0x01, 0x2A, 0x04, 0x01, 0xFF])
    let validPEM = Data("-----BEGIN PRIVATE KEY-----\n\(pkcs8DER.base64EncodedString())\n-----END PRIVATE KEY-----".utf8)
    check(PrivateKeyFormatProbe.inspect(validPEM, inspectionAuthorized: false)
        == .ambiguous(reason: .formatInspectionNotAuthorized),
        "CLS-007: format inspection without authorization is refused")
    check(SensitiveDataClassifier.classify(metadata:
        SensitiveItemMetadata(itemIdentifier: "ambiguous-password", hasPasswordLikeLabelOnly: true))
        == .ambiguous(reason: .unsupportedSchemaLabelOnly),
        "CLS-008: broad grants do not change uncertain metadata classification")

    // CLS-009: format-aware recognition accepts a structurally valid synthetic PEM envelope only.
    check(PrivateKeyFormatProbe.inspect(validPEM, inspectionAuthorized: true)
        == .privateKey(reason: .validatedPrivateKeyFormat),
        "CLS-009: valid private-key PEM structure is recognized")
    let malformedPEM = Data("-----BEGIN PRIVATE KEY-----\nnot-base64!!!\n-----END PRIVATE KEY-----".utf8)
    check(PrivateKeyFormatProbe.inspect(malformedPEM, inspectionAuthorized: true)
        == .notSensitive(reason: .malformedOrUnsupportedKeyFormat),
        "CLS-009: malformed private-key PEM is not classified")
    let lookalikeDER = Data([0x30, 0x03, 0x02, 0x01, 0x01])
    let lookalikePEM = Data("-----BEGIN PRIVATE KEY-----\n\(lookalikeDER.base64EncodedString())\n-----END PRIVATE KEY-----".utf8)
    check(PrivateKeyFormatProbe.inspect(lookalikePEM, inspectionAuthorized: true)
        == .notSensitive(reason: .malformedOrUnsupportedKeyFormat),
        "CLS-009: non-DER lookalike PEM is not classified")
    let encryptedDER = Data([0x30, 0x08, 0x30, 0x03, 0x06, 0x01, 0x2A, 0x04, 0x01, 0xFF])
    let encryptedPEM = Data("-----BEGIN ENCRYPTED PRIVATE KEY-----\n\(encryptedDER.base64EncodedString())\n-----END ENCRYPTED PRIVATE KEY-----".utf8)
    check(PrivateKeyFormatProbe.inspect(encryptedPEM, inspectionAuthorized: true)
        == .privateKey(reason: .validatedPrivateKeyFormat),
        "CLS-009: PKCS#8 encrypted private-key structure is recognized")
    let rsaParts = Array(repeating: [UInt8](arrayLiteral: 0x02, 0x01, 0x01), count: 9).flatMap { $0 }
    let rsaDER = Data([0x30, 0x1B] + rsaParts)
    let rsaPEM = Data("-----BEGIN RSA PRIVATE KEY-----\n\(rsaDER.base64EncodedString())\n-----END RSA PRIVATE KEY-----".utf8)
    check(PrivateKeyFormatProbe.inspect(rsaPEM, inspectionAuthorized: true)
        == .privateKey(reason: .validatedPrivateKeyFormat),
        "CLS-009: PKCS#1 RSA private-key structure is recognized")
    let ecDER = Data([0x30, 0x06, 0x02, 0x01, 0x01, 0x04, 0x01, 0xFF])
    let ecPEM = Data("-----BEGIN EC PRIVATE KEY-----\n\(ecDER.base64EncodedString())\n-----END EC PRIVATE KEY-----".utf8)
    check(PrivateKeyFormatProbe.inspect(ecPEM, inspectionAuthorized: true)
        == .privateKey(reason: .validatedPrivateKeyFormat),
        "CLS-009: SEC1 EC private-key structure is recognized")
    check(PrivateKeyFormatProbe.inspect(Data(), inspectionAuthorized: true)
        == .notSensitive(reason: .emptyCandidate),
        "CLS-009: empty candidate is not classified")
    check(PrivateKeyFormatProbe.inspect(Data(repeating: 0x41, count: PrivateKeyFormatProbe.maximumCandidateBytes + 1),
                                        inspectionAuthorized: true)
        == .ambiguous(reason: .candidateTooLarge),
        "CLS-009: oversized candidate fails closed")
    check(PrivateKeyFormatProbe.inspect(Data("-----BEGIN CERTIFICATE-----\nMAMCAQE=\n-----END CERTIFICATE-----".utf8),
                                        inspectionAuthorized: true)
        == .notSensitive(reason: .malformedOrUnsupportedKeyFormat),
        "CLS-009: certificate container is not classified as private key")
    let validOpenSSH = Data("-----BEGIN OPENSSH PRIVATE KEY-----\nb3BlbnNzaC1rZXktdjEAAAAA\n-----END OPENSSH PRIVATE KEY-----".utf8)
    check(PrivateKeyFormatProbe.inspect(validOpenSSH, inspectionAuthorized: true)
        == .privateKey(reason: .validatedPrivateKeyFormat),
        "CLS-010: OpenSSH private-key envelope with openssh-key-v1 magic is recognized")

    // CLS-011: Unified ProjectWorkspaceSecurity.isSensitiveCandidate checks (.ssh/, id_rsa, source exemption)
    check(ProjectWorkspaceSecurity.isSensitiveCandidate(components: [".ssh", "config"], data: Data("Host foo".utf8)),
          "CLS-011: .ssh/ path component is always sensitive")
    check(ProjectWorkspaceSecurity.isSensitiveCandidate(components: ["keys", "id_ed25519"], data: Data()),
          "CLS-011: id_ed25519 is always sensitive")
    check(!ProjectWorkspaceSecurity.isSensitiveCandidate(components: ["Sources", "PasswordValidator.swift"], data: Data("func validate() -> Bool { true }".utf8)),
          "CLS-011: clean source file matching substring only is exempted after full content scan")
    check(ProjectWorkspaceSecurity.isSensitiveCandidate(components: ["Sources", "PasswordValidator.swift"], data: validOpenSSH),
          "CLS-011: source file containing OpenSSH private key is flagged sensitive")

    return checks
}
