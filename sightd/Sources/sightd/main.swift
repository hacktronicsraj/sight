import AppKit
import Foundation

// Phase 0 probe CLI:
//   sightd ax            -> JSON of the frontmost window's accessibility tree
//   sightd ocr <image>   -> JSON of Vision OCR lines (pixel coords)
//   sightd scale         -> backing scale factor of the main display

let enc = JSONEncoder()
enc.outputFormatting = [.prettyPrinted, .sortedKeys]

func emit<T: Encodable>(_ v: T) {
    FileHandle.standardOutput.write(try! enc.encode(v))
    print()
}

let args = CommandLine.arguments.dropFirst()
switch args.first {
case "ax":
    guard AX.trusted else {
        AX.promptForTrust()
        FileHandle.standardError.write("Accessibility permission needed: grant it to your terminal app in System Settings > Privacy & Security > Accessibility, then rerun.\n".data(using: .utf8)!)
        exit(2)
    }
    let t0 = Date()
    let (app, nodes) = AX.frontmostWindow()
    struct Out: Encodable { let app: String; let ms: Int; let nodes: [AXNode] }
    emit(Out(app: app, ms: Int(Date().timeIntervalSince(t0) * 1000), nodes: nodes))
case "ocr":
    guard let path = args.dropFirst().first else { print("usage: sightd ocr <image>"); exit(1) }
    let img = try OCR.loadImage(path)
    let t0 = Date()
    let lines = try OCR.recognize(img)
    struct Out: Encodable { let width: Int; let height: Int; let ms: Int; let lines: [TextLine] }
    emit(Out(width: img.width, height: img.height, ms: Int(Date().timeIntervalSince(t0) * 1000), lines: lines))
case "scale":
    print(NSScreen.main?.backingScaleFactor ?? 1)
default:
    print("usage: sightd ax | ocr <image> | scale")
    exit(1)
}
