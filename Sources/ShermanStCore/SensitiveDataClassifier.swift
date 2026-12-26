import Foundation

/// Evidence supplied by a format-specific adapter after it has validated the source schema.
/// No field value or secret bytes are retained in this type.
public struct StructuredFieldEvidence: Equatable, Sendable {
    public let schemaIdentifier: String
    public let schemaVersion: String
    public let schemaIsSupportedAndValidated: Bool
    public let fieldIdentifier: String
    public let semanticType: String

    public init(schemaIdentifier: String, schemaVersion: String,
                schemaIsSupportedAndValidated: Bool, fieldIdentifier: String,
                semanticType: String) {
        self.schemaIdentifier = schemaIdentifier
        self.schemaVersion = schemaVersion
        self.schemaIsSupportedAndValidated = schemaIsSupportedAndValidated
        self.fieldIdentifier = fieldIdentifier
        self.semanticType = semanticType
    }
}

/// Item-level metadata only. A container-level indication is deliberately insufficient.
public struct SensitiveItemMetadata: Equatable, Sendable {
    public let itemIdentifier: String
    public let structuredField: StructuredFieldEvidence?
    public let itemIsAuthoritativelyMarkedPrivateKey: Bool
    public let isContainerOnlyEvidence: Bool
    public let filenameOrExtensionLooksKeyLike: Bool
    public let hasPasswordLikeLabelOnly: Bool

    public init(itemIdentifier: String, structuredField: StructuredFieldEvidence? = nil,
                itemIsAuthoritativelyMarkedPrivateKey: Bool = false,
                isContainerOnlyEvidence: Bool = false,
                filenameOrExtensionLooksKeyLike: Bool = false,
                hasPasswordLikeLabelOnly: Bool = false) {
        self.itemIdentifier = itemIdentifier
        self.structuredField = structuredField
        self.itemIsAuthoritativelyMarkedPrivateKey = itemIsAuthoritativelyMarkedPrivateKey
        self.isContainerOnlyEvidence = isContainerOnlyEvidence
        self.filenameOrExtensionLooksKeyLike = filenameOrExtensionLooksKeyLike
        self.hasPasswordLikeLabelOnly = hasPasswordLikeLabelOnly
    }
}

public enum SensitiveClassificationReason: String, Equatable, Sendable {
    case validatedPasswordFieldType
    case authoritativePrivateKeyItemMetadata
    case validatedPrivateKeyFormat
    case containerHasNoItemLevelEvidence
    case unsupportedSchemaLabelOnly
    case nameOrExtensionOnly
    case noAuthoritativeSensitiveEvidence
    case malformedOrUnsupportedKeyFormat
    case formatInspectionNotAuthorized
    case candidateTooLarge
    case emptyCandidate
}

public enum SensitiveClassification: Equatable, Sendable {
    case password(reason: SensitiveClassificationReason)
    case privateKey(reason: SensitiveClassificationReason)
    case ambiguous(reason: SensitiveClassificationReason)
    case notSensitive(reason: SensitiveClassificationReason)

    public var category: SensitiveDataCategory? {
        switch self {
        case .password: return .password
        case .privateKey: return .privateKey
        case .ambiguous, .notSensitive: return nil
        }
    }

    /// Safe audit representation. Never contains field values, candidate bytes, or secret text.
    public var reasonCode: SensitiveClassificationReason {
        switch self {
        case let .password(reason), let .privateKey(reason),
             let .ambiguous(reason), let .notSensitive(reason): return reason
        }
    }
}

/// Metadata-first classifier. It never opens a file, reads a container, or scans arbitrary strings.
public enum SensitiveDataClassifier {
    public static func classify(metadata: SensitiveItemMetadata) -> SensitiveClassification {
        guard !metadata.isContainerOnlyEvidence else {
            return .notSensitive(reason: .containerHasNoItemLevelEvidence)
        }
        if metadata.itemIsAuthoritativelyMarkedPrivateKey {
            return .privateKey(reason: .authoritativePrivateKeyItemMetadata)
        }
        if let field = metadata.structuredField {
            if field.schemaIsSupportedAndValidated &&
                field.semanticType.caseInsensitiveCompare("password") == .orderedSame {
                return .password(reason: .validatedPasswordFieldType)
            }
            let passwordLabelHint = metadata.hasPasswordLikeLabelOnly ||
                field.fieldIdentifier.caseInsensitiveCompare("password") == .orderedSame
            if passwordLabelHint && !field.schemaIsSupportedAndValidated {
                return .ambiguous(reason: .unsupportedSchemaLabelOnly)
            }
            if passwordLabelHint && field.schemaIsSupportedAndValidated {
                return .ambiguous(reason: .unsupportedSchemaLabelOnly)
            }
        }
        if metadata.hasPasswordLikeLabelOnly {
            return .ambiguous(reason: .unsupportedSchemaLabelOnly)
        }
        if metadata.filenameOrExtensionLooksKeyLike {
            return .notSensitive(reason: .nameOrExtensionOnly)
        }
        return .notSensitive(reason: .noAuthoritativeSensitiveEvidence)
    }
}

/// Format-only PEM/DER probe. The caller must first obtain the narrowly scoped local
/// authorization required to inspect this candidate. This pure parser performs no I/O,
/// does not retain the input, and returns reason codes only. It is not a cryptographic
/// key validator; it validates the private-key container structure and encoding.
public enum PrivateKeyFormatProbe {
    public static let maximumCandidateBytes = 1_048_576

    public static func inspect(_ candidate: Data, inspectionAuthorized: Bool) -> SensitiveClassification {
        guard inspectionAuthorized else {
            return .ambiguous(reason: .formatInspectionNotAuthorized)
        }
        guard !candidate.isEmpty else { return .notSensitive(reason: .emptyCandidate) }
        guard candidate.count <= maximumCandidateBytes else {
            return .ambiguous(reason: .candidateTooLarge)
        }
        guard let text = String(data: candidate, encoding: .utf8) else {
            return .notSensitive(reason: .malformedOrUnsupportedKeyFormat)
        }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let labels = [
            "OPENSSH PRIVATE KEY", "PRIVATE KEY", "ENCRYPTED PRIVATE KEY", "RSA PRIVATE KEY", "EC PRIVATE KEY"
        ]
        for label in labels {
            let begin = "-----BEGIN \(label)-----"
            let end = "-----END \(label)-----"
            guard trimmed.hasPrefix(begin), trimmed.hasSuffix(end) else { continue }
            if label == "OPENSSH PRIVATE KEY" {
                let body = String(trimmed.dropFirst(begin.count).dropLast(end.count))
                    .components(separatedBy: .whitespacesAndNewlines).joined()
                guard !body.isEmpty,
                      let raw = Data(base64Encoded: body),
                      raw.starts(with: Array("openssh-key-v1\0".utf8)) else {
                    return .notSensitive(reason: .malformedOrUnsupportedKeyFormat)
                }
                return .privateKey(reason: .validatedPrivateKeyFormat)
            }
            let body = String(trimmed.dropFirst(begin.count).dropLast(end.count))
                .components(separatedBy: .whitespacesAndNewlines).joined()
            guard !body.isEmpty, let der = Data(base64Encoded: body), isValidPrivateKeyDER(der, label: label) else {
                return .notSensitive(reason: .malformedOrUnsupportedKeyFormat)
            }
            return .privateKey(reason: .validatedPrivateKeyFormat)
        }
        // Public keys, certificates, ordinary text, and unknown encodings are not private keys.
        return .notSensitive(reason: .malformedOrUnsupportedKeyFormat)
    }

    private struct DERNode {
        let tag: UInt8
        let content: Range<Int>
        let end: Int
    }

    private static func readDERNode(_ data: Data, offset: Int) -> DERNode? {
        guard offset >= 0, offset + 2 <= data.count else { return nil }
        let tag = data[data.startIndex + offset]
        let firstLength = data[data.startIndex + offset + 1]
        let headerLength: Int
        let contentLength: Int
        if firstLength < 0x80 {
            headerLength = 2
            contentLength = Int(firstLength)
        } else {
            let lengthOctets = Int(firstLength & 0x7f)
            guard lengthOctets > 0, lengthOctets <= 4,
                  offset + 2 + lengthOctets <= data.count,
                  data[data.startIndex + offset + 2] != 0 else { return nil }
            var decodedLength = 0
            for index in 0..<lengthOctets {
                decodedLength = (decodedLength << 8) | Int(data[data.startIndex + offset + 2 + index])
            }
            guard decodedLength >= 0x80 else { return nil } // DER requires shortest length form.
            headerLength = 2 + lengthOctets
            contentLength = decodedLength
        }
        let contentStart = offset + headerLength
        let end = contentStart + contentLength
        guard end >= contentStart, end <= data.count else { return nil }
        return DERNode(tag: tag, content: contentStart..<end, end: end)
    }

    private static func children(of parent: DERNode, in data: Data) -> [DERNode]? {
        guard parent.tag == 0x30 else { return nil }
        var result: [DERNode] = []
        var offset = parent.content.lowerBound
        while offset < parent.content.upperBound {
            guard let child = readDERNode(data, offset: offset), child.end <= parent.content.upperBound else { return nil }
            result.append(child)
            offset = child.end
        }
        return offset == parent.content.upperBound ? result : nil
    }

    private static func isVersionInteger(_ node: DERNode, in data: Data, allowed: Set<UInt8>) -> Bool {
        guard node.tag == 0x02, node.content.count == 1 else { return false }
        return allowed.contains(data[data.startIndex + node.content.lowerBound])
    }

    private static func isAlgorithmIdentifier(_ node: DERNode, in data: Data) -> Bool {
        guard let components = children(of: node, in: data),
              let first = components.first, first.tag == 0x06 else { return false }
        return true
    }

    private static func isValidPrivateKeyDER(_ data: Data, label: String) -> Bool {
        guard let root = readDERNode(data, offset: 0), root.tag == 0x30,
              root.end == data.count,
              let parts = children(of: root, in: data), !parts.isEmpty else { return false }
        switch label {
        case "PRIVATE KEY": // PKCS#8 PrivateKeyInfo
            guard parts.count >= 3,
                  isVersionInteger(parts[0], in: data, allowed: [0, 1]),
                  isAlgorithmIdentifier(parts[1], in: data),
                  parts[2].tag == 0x04 else { return false }
            return parts.count == 3 || (parts.count == 4 && parts[3].tag == 0xA0)
        case "ENCRYPTED PRIVATE KEY": // PKCS#8 EncryptedPrivateKeyInfo
            return parts.count == 2 && isAlgorithmIdentifier(parts[0], in: data) && parts[1].tag == 0x04
        case "RSA PRIVATE KEY": // PKCS#1 RSAPrivateKey
            guard parts.count == 9 || parts.count == 10,
                  isVersionInteger(parts[0], in: data, allowed: [0, 1]),
                  parts.dropFirst(1).prefix(8).allSatisfy({ $0.tag == 0x02 }) else { return false }
            return parts.count == 9 || (parts[0].content.count == 1 && data[data.startIndex + parts[0].content.lowerBound] == 1 && parts[9].tag == 0x30)
        case "EC PRIVATE KEY": // SEC1 ECPrivateKey
            guard parts.count >= 2 && parts.count <= 4,
                  isVersionInteger(parts[0], in: data, allowed: [1]),
                  parts[1].tag == 0x04 else { return false }
            return parts.dropFirst(2).allSatisfy({ $0.tag == 0xA0 || $0.tag == 0xA1 })
        default:
            return false
        }
    }
}
