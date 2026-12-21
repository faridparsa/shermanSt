import CoreGraphics
import Foundation
import ShermanStCore
import Vision

struct VisionOCRTextBlock: Equatable, Sendable {
    let text: String
    let confidence: Double
    let bounds: CGRect

    func asJSONDictionary() -> [String: Any] {
        [
            "text": text,
            "confidence": (confidence * 1_000).rounded() / 1_000,
            "bounds": [
                "x": (Double(bounds.origin.x) * 10).rounded() / 10,
                "y": (Double(bounds.origin.y) * 10).rounded() / 10,
                "width": (Double(bounds.width) * 10).rounded() / 10,
                "height": (Double(bounds.height) * 10).rounded() / 10
            ]
        ]
    }
}

enum VisionOCRService {
    /// Recognizes text on an already-redacted `CGImage` and converts Vision's normalized bottom-left
    /// bounding boxes into top-left logical screen coordinates matching `gui.click` / `gui.move`.
    static func recognizeText(
        in cgImage: CGImage,
        logicalRect: CGRect,
        recognitionLevel: String = "accurate",
        languages: [String]? = nil
    ) async -> Result<[VisionOCRTextBlock], NSError> {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                let request = VNRecognizeTextRequest()
                request.recognitionLevel = (recognitionLevel == "fast") ? .fast : .accurate
                request.usesLanguageCorrection = true
                if let languages, !languages.isEmpty {
                    request.recognitionLanguages = languages
                }

                let handler = VNImageRequestHandler(cgImage: cgImage, options: [:])
                do {
                    try handler.perform([request])
                    let observations = request.results ?? []
                    let blocks: [VisionOCRTextBlock] = observations.compactMap { obs in
                        guard let top = obs.topCandidates(1).first else { return nil }
                        let bb = obs.boundingBox
                        let lx = logicalRect.origin.x + bb.minX * logicalRect.width
                        let ly = logicalRect.origin.y + (1.0 - bb.maxY) * logicalRect.height
                        let lw = bb.width * logicalRect.width
                        let lh = bb.height * logicalRect.height
                        return VisionOCRTextBlock(
                            text: top.string,
                            confidence: Double(top.confidence),
                            bounds: CGRect(x: lx, y: ly, width: lw, height: lh)
                        )
                    }
                    continuation.resume(returning: .success(blocks))
                } catch {
                    continuation.resume(returning: .failure(NSError(
                        domain: "ShermanSt.VisionOCR",
                        code: 1,
                        userInfo: [NSLocalizedDescriptionKey: "Vision OCR failed: \(error.localizedDescription)"]
                    )))
                }
            }
        }
    }

    static func firstMatchingBlock(in blocks: [VisionOCRTextBlock], query: String) -> VisionOCRTextBlock? {
        let needle = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !needle.isEmpty else { return nil }
        return blocks.first { $0.text.lowercased().contains(needle) }
    }
}
