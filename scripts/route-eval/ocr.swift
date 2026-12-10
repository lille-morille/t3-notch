// The text on each picture, by Vision on this Mac, for the eval's `ocr` field: what local text
// recognition of a selection would give routing. generate.py builds and runs it.
//
//     swiftc -O ocr.swift -o ocr && ./ocr picture.png...
//
// Prints one JSON line per picture: {"path": ..., "text": ...}, the recognized lines in reading
// order joined by spaces, at most 300 characters, as the phone's `screen_ocr_excerpt` (all of it
// with `--full`).
import Foundation
import Vision

let maxChars = 300
// `--full`: all the text, with no language correction, as the app reads a selection for content
// origin (`ScreenText.text`).
let full = CommandLine.arguments.dropFirst().first == "--full"

for path in CommandLine.arguments.dropFirst().filter({ $0 != "--full" }) {
    var text = ""
    let request = VNRecognizeTextRequest { request, _ in
        let lines = (request.results as? [VNRecognizedTextObservation] ?? [])
            .sorted { a, b in
                abs(a.boundingBox.midY - b.boundingBox.midY) > 0.01 ? a.boundingBox.midY > b.boundingBox.midY
                    : a.boundingBox.minX < b.boundingBox.minX
            }
            .compactMap { $0.topCandidates(1).first?.string }
        text = lines.joined(separator: " ").split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }
    request.recognitionLevel = .accurate
    request.usesLanguageCorrection = !full
    let handler = VNImageRequestHandler(url: URL(fileURLWithPath: path))
    try? handler.perform([request])
    let row: [String: String] = ["path": path, "text": full ? text : String(text.prefix(maxChars))]
    if let data = try? JSONSerialization.data(withJSONObject: row), let line = String(data: data, encoding: .utf8) {
        print(line)
    }
}
