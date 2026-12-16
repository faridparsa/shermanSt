#if DEBUG
import Foundation

func runRuntimeCredentialInputValidationChecks() -> String {
    var checks = 0
    func expect(_ condition: @autoclosure () -> Bool, _ label: String) -> String? {
        checks += 1
        return condition() ? nil : "FAIL: \(label)"
    }

    let cases: [(String, Bool, String)] = [
        ("", false, "empty input rejected"),
        ("   ", false, "spaces rejected"),
        ("\t\r\n", false, "whitespace-only input rejected"),
        ("  synthetic-value  ", true, "nonblank input with surrounding whitespace accepted"),
        (String(repeating: "A", count: RuntimeCredentialInputValidation.maximumUTF8Bytes), true, "exact 8 KiB ASCII boundary accepted"),
        (String(repeating: "A", count: RuntimeCredentialInputValidation.maximumUTF8Bytes + 1), false, "one byte over 8 KiB rejected"),
        (String(repeating: "é", count: RuntimeCredentialInputValidation.maximumUTF8Bytes / 2), true, "exact 8 KiB multibyte UTF-8 boundary accepted"),
        (String(repeating: "é", count: RuntimeCredentialInputValidation.maximumUTF8Bytes / 2 + 1), false, "multibyte UTF-8 over limit rejected")
    ]

    for (value, expected, label) in cases {
        if let failure = expect(RuntimeCredentialInputValidation.isValid(value) == expected, label) {
            return failure
        }
    }

    return "PASS: \(checks) Runtime Credential Input Validation checks"
}
#endif
