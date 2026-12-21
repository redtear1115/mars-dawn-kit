import CoreGraphics
import CoreText
import Foundation
import ImageIO

struct ImageError: LocalizedError {
    let errorDescription: String?

    init(_ message: String) {
        errorDescription = message
    }
}

enum Palette {
    static let space = CGColorSpace(name: CGColorSpace.sRGB)!
    static let page = color(0xFFFDFB)
    static let ink = color(0x26211F)
    static let muted = color(0x6F6660)
    static let accent = color(0xB03C0C)
    static let panel = color(0xF6F0EC)
    static let frame = color(0xD0C1B8)
    static let socialFrame = color(0xEADFD8)

    private static func color(_ hex: UInt32) -> CGColor {
        let rgb = [16, 8, 0].map { CGFloat((hex >> $0) & 0xFF) / 255 }
        return CGColor(colorSpace: space, components: rgb + [1])!
    }
}

func loadPNG(_ url: URL) throws -> CGImage {
    guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
          CGImageSourceGetType(source) as String? == "public.png",
          let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else {
        throw ImageError("Could not decode PNG at \(url.path)")
    }
    return image
}

func markdownLines(_ url: URL) throws -> [String] {
    let content = try String(contentsOf: url, encoding: .utf8)
        .replacingOccurrences(of: "\r\n", with: "\n")
    var lines = content.components(separatedBy: "\n")
    if content.hasSuffix("\n") { lines.removeLast() }
    return lines
}

func checkExport(markdown: URL, json: URL, png: URL) throws {
    let expectedLines = "1-\(try markdownLines(markdown).count)"
    guard let result = try JSONSerialization.jsonObject(with: Data(contentsOf: json)) as? [String: Any],
          let ok = result["ok"] as? NSNumber, CFGetTypeID(ok) == CFBooleanGetTypeID(), ok.boolValue,
          let images = result["images"] as? [[String: Any]], images.count == 1 else {
        throw ImageError("Expected a successful export with exactly one image")
    }
    guard let warnings = result["warnings"] as? [Any], warnings.isEmpty else {
        throw ImageError("Expected an empty export warnings array")
    }
    let metadata = images[0]
    guard metadata["lines"] as? String == expectedLines else {
        throw ImageError("Expected export to cover lines \(expectedLines)")
    }
    guard let width = metadata["width"] as? Int, width == 600,
          let height = metadata["height"] as? Int, height > 0 else {
        throw ImageError("Expected export JSON to report width 600 and a positive height")
    }
    let image = try loadPNG(png)
    guard image.width == width, image.height == height else {
        throw ImageError("Export PNG is \(image.width)x\(image.height), JSON reports \(width)x\(height)")
    }
}

struct DecodedPixels {
    let width: Int
    let height: Int
    let rgba: Data

    init(_ image: CGImage) throws {
        width = image.width
        height = image.height
        guard let context = CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8,
            bytesPerRow: width * 4, space: Palette.space,
            bitmapInfo: CGBitmapInfo.byteOrder32Big.rawValue | CGImageAlphaInfo.premultipliedLast.rawValue
        ), let bytes = context.data else {
            throw ImageError("Could not allocate \(width)x\(height) RGBA bitmap")
        }
        context.setBlendMode(.copy)
        context.interpolationQuality = .none
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        rgba = Data(bytes: bytes, count: width * height * 4)
    }

    func differences(from other: Self) -> Int {
        let sharedWidth = min(width, other.width)
        let sharedHeight = min(height, other.height)
        let missing = width * height + other.width * other.height - 2 * sharedWidth * sharedHeight
        return rgba.withUnsafeBytes { lhs in
            other.rgba.withUnsafeBytes { rhs in
                let lhs = lhs.bindMemory(to: UInt32.self)
                let rhs = rhs.bindMemory(to: UInt32.self)
                var different = missing
                for y in 0..<sharedHeight {
                    for x in 0..<sharedWidth where lhs[y * width + x] != rhs[y * other.width + x] {
                        different += 1
                    }
                }
                return different
            }
        }
    }

    func sha256() throws -> String {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/shasum")
        process.arguments = ["-a", "256"]
        let input = Pipe()
        let output = Pipe()
        process.standardInput = input
        process.standardOutput = output
        try process.run()
        try input.fileHandleForWriting.write(contentsOf: rgba)
        try input.fileHandleForWriting.close()
        let result = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0,
              let hash = String(decoding: result, as: UTF8.self).split(separator: " ").first,
              hash.count == 64 else {
            throw ImageError("shasum failed to hash the decoded pixels")
        }
        return String(hash)
    }
}

struct Canvas {
    let context: CGContext
    let bounds: CGRect

    init(width: Int, height: Int, scale: Int = 1) throws {
        guard let context = CGContext(
            data: nil, width: width * scale, height: height * scale, bitsPerComponent: 8,
            bytesPerRow: 0, space: Palette.space, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        ) else {
            throw ImageError("Could not allocate \(width * scale)x\(height * scale) opaque sRGB canvas")
        }
        self.context = context
        bounds = CGRect(x: 0, y: 0, width: width, height: height)
        context.translateBy(x: 0, y: CGFloat(height * scale))
        context.scaleBy(x: CGFloat(scale), y: -CGFloat(scale))
        context.setShouldSmoothFonts(false)
        context.setShouldAntialias(true)
        context.setShouldSubpixelPositionFonts(false)
        context.setShouldSubpixelQuantizeFonts(false)
        context.interpolationQuality = .high
        context.setFillColor(Palette.page)
        context.fill(bounds)
    }

    func box(_ rect: CGRect, radius: CGFloat, fill: CGColor? = nil, stroke: CGColor? = nil) {
        if let fill {
            context.setFillColor(fill)
            context.addPath(CGPath(roundedRect: rect, cornerWidth: radius, cornerHeight: radius, transform: nil))
            context.fillPath()
        }
        if let stroke {
            let border = rect.insetBy(dx: 0.5, dy: 0.5)
            let radius = max(0, radius - 0.5)
            context.setStrokeColor(stroke)
            context.setLineWidth(1)
            context.addPath(CGPath(roundedRect: border, cornerWidth: radius, cornerHeight: radius, transform: nil))
            context.strokePath()
        }
    }

    func draw(_ image: CGImage, in rect: CGRect, clip: CGRect, radius: CGFloat) {
        context.saveGState()
        context.addPath(CGPath(roundedRect: clip, cornerWidth: radius, cornerHeight: radius, transform: nil))
        context.clip()
        context.translateBy(x: rect.minX, y: rect.maxY)
        context.scaleBy(x: 1, y: -1)
        context.draw(image, in: CGRect(origin: .zero, size: rect.size))
        context.restoreGState()
    }

    func writePNG(to url: URL) throws {
        guard let image = context.makeImage(),
              let destination = CGImageDestinationCreateWithURL(url as CFURL, "public.png" as CFString, 1, nil) else {
            throw ImageError("Could not create \(url.path)")
        }
        CGImageDestinationAddImage(destination, image, nil)
        guard CGImageDestinationFinalize(destination) else {
            throw ImageError("Could not write \(url.path)")
        }
    }
}

enum Weight: Double {
    case regular = 0
    case semibold = 0.30
    case bold = 0.40
}

func systemFont(_ size: CGFloat, weight: Weight) throws -> CTFont {
    guard let regular = CTFontCreateUIFontForLanguage(.system, size, "en" as CFString) else {
        throw ImageError("Could not load the CoreText system UI font")
    }
    if weight == .regular { return regular }
    let attributes = [kCTFontTraitsAttribute: [kCTFontWeightTrait: weight.rawValue]]
    let descriptor = CTFontDescriptorCreateCopyWithAttributes(CTFontCopyFontDescriptor(regular), attributes as CFDictionary)
    return CTFontCreateWithFontDescriptor(descriptor, size, nil)
}

func menlo(_ size: CGFloat) throws -> CTFont {
    let font = CTFontCreateWithName("Menlo-Regular" as CFString, size, nil)
    guard CTFontCopyPostScriptName(font) as String == "Menlo-Regular" else {
        throw ImageError("Could not load Menlo Regular")
    }
    return font
}

func drawText(
    _ text: String, font: CTFont, color: CGColor = Palette.ink, accents: NSRegularExpression? = nil,
    in rect: CGRect, lineHeight: CGFloat, centered: Bool = false, on canvas: Canvas
) throws {
    let content = NSMutableAttributedString(string: text, attributes: [
        NSAttributedString.Key(kCTFontAttributeName as String): font,
        NSAttributedString.Key(kCTForegroundColorAttributeName as String): color,
        NSAttributedString.Key(kCTLigatureAttributeName as String): 0
    ])
    if let accents {
        for match in accents.matches(in: text, range: NSRange(location: 0, length: content.length)) {
            content.addAttribute(NSAttributedString.Key(kCTForegroundColorAttributeName as String),
                                 value: Palette.accent, range: match.range)
        }
    }

    let line = CTLineCreateWithAttributedString(content)
    let width = CTLineGetTypographicBounds(line, nil, nil, nil)
    guard width <= rect.width else {
        throw ImageError("\"\(text)\" measures \(String(format: "%.2f", width)) px and exceeds the \(Int(rect.width)) px available")
    }
    let ascent = CTFontGetAscent(font)
    let descent = CTFontGetDescent(font)
    let lineTop = rect.midY - lineHeight / 2
    let baseline = lineTop + (lineHeight - ascent - descent) / 2 + ascent
    canvas.context.textMatrix = CGAffineTransform(scaleX: 1, y: -1)
    canvas.context.textPosition = CGPoint(x: centered ? rect.midX - width / 2 : rect.minX, y: baseline)
    CTLineDraw(line, canvas.context)
}

func drawReadme(lines: [String], rendered: CGImage, to url: URL) throws {
    guard lines.count <= 15 else {
        throw ImageError("README source has \(lines.count) lines and exceeds the 15-line limit")
    }
    if let longLine = lines.firstIndex(where: { $0.count > 26 }) {
        throw ImageError("README source line \(longLine + 1) exceeds the 26-column limit")
    }
    let imageHeight = CGFloat(rendered.height) * 472 / CGFloat(rendered.width)
    guard imageHeight <= 450 else {
        throw ImageError("README render would be \(String(format: "%.2f", imageHeight)) px tall at 1x and exceeds the 450 px cap")
    }

    let canvas = try Canvas(width: 960, height: 560, scale: 2)
    let left = CGRect(x: 24, y: 68, width: 416, height: 468)
    let right = CGRect(x: 464, y: 68, width: 472, height: 468)
    let title = try systemFont(22, weight: .semibold)
    try drawText("examples/sample.md", font: title, in: CGRect(x: 24, y: 24, width: 416, height: 44),
                 lineHeight: 28, on: canvas)
    try drawText("marsdawn export", font: title, in: CGRect(x: 464, y: 24, width: 472, height: 44),
                 lineHeight: 28, on: canvas)

    canvas.box(left, radius: 10, fill: Palette.panel, stroke: Palette.frame)
    let font = try menlo(22)
    let syntax = try NSRegularExpression(pattern: #"^#{1,6}(?=\s)|^\s*\x60{3}(?:mermaid)?\s*$|^\|(?:[ :\-]+\|)+$|\||\$\$|^>|\[!NOTE\]"#)
    for (index, line) in lines.enumerated() {
        try drawText(line, font: font, accents: syntax,
                     in: CGRect(x: 48, y: 92 + index * 28, width: 368, height: 28),
                     lineHeight: 28, on: canvas)
    }

    let page = CGRect(x: right.minX, y: right.midY - imageHeight / 2, width: right.width, height: imageHeight)
    canvas.draw(rendered, in: page, clip: right, radius: 10)
    canvas.box(right, radius: 10, stroke: Palette.frame)
    canvas.box(canvas.bounds, radius: 0, stroke: Palette.frame)
    try canvas.writePNG(to: url)
}

func mermaidFence(in lines: [String]) throws -> ArraySlice<String> {
    let fences = lines.map { $0.trimmingCharacters(in: .whitespaces) }
    guard let start = fences.firstIndex(of: "\u{60}\u{60}\u{60}mermaid"),
          let end = fences.indices.dropFirst(start + 1).first(where: { fences[$0] == "\u{60}\u{60}\u{60}" }),
          end - start == 3 else {
        throw ImageError("Expected a four-line Mermaid fence in the sample")
    }
    return lines[start...end]
}

func nodePixels(in search: CGRect, pixels: DecodedPixels) -> CGRect {
    pixels.rgba.withUnsafeBytes { bytes in
        let rgba = bytes.bindMemory(to: UInt8.self)
        var bounds = CGRect.null
        for y in Int(search.minY)..<Int(search.maxY) {
            var row = CGRect.null
            var left = 0
            var right = 0
            for x in Int(search.minX)..<Int(search.maxX) {
                let offset = (y * pixels.width + x) * 4
                let r = Int(rgba[offset]), g = Int(rgba[offset + 1]), b = Int(rgba[offset + 2])
                // Dawn's orange node fill and border, excluding the nearly white page.
                guard r >= 210, r - g >= 12, g - b >= 5 else { continue }
                row = row.union(CGRect(x: x, y: y, width: 1, height: 1))
                if x < pixels.width / 2 { left += 1 } else { right += 1 }
            }
            // Both nodes occupy broad spans on opposite sides of this sample's page.
            if left >= 24, right >= 24 { bounds = bounds.union(row) }
        }
        return bounds
    }
}

func flowchartCrop(from image: CGImage) throws -> CGImage {
    let pixels = try DecodedPixels(image)
    let page = CGRect(x: 0, y: 0, width: image.width, height: image.height)
    let reference = CGRect(x: 112, y: 226, width: 376, height: 74).intersection(page)
    if !reference.isNull {
        let found = nodePixels(in: reference, pixels: pixels).insetBy(dx: -8, dy: -8)
        if !found.isNull, reference.contains(found), let crop = image.cropping(to: found) { return crop }
    }
    let found = nodePixels(in: page, pixels: pixels).insetBy(dx: -8, dy: -8)
    guard !found.isNull, page.contains(found), let crop = image.cropping(to: found) else {
        throw ImageError("Could not locate both Dawn flowchart nodes with an 8 px margin")
    }
    return crop
}

func drawArrow(on canvas: Canvas) {
    let context = canvas.context
    context.setStrokeColor(Palette.accent)
    context.setLineWidth(2)
    context.setLineCap(.round)
    context.setLineJoin(.round)
    context.move(to: CGPoint(x: 631, y: 440))
    context.addLine(to: CGPoint(x: 649, y: 440))
    context.move(to: CGPoint(x: 643, y: 434))
    context.addLine(to: CGPoint(x: 649, y: 440))
    context.addLine(to: CGPoint(x: 643, y: 446))
    context.strokePath()
}

func drawSocial(lines: [String], rendered: CGImage, to url: URL) throws {
    let canvas = try Canvas(width: 1280, height: 640)
    try drawText("MarsDawnKit", font: systemFont(72, weight: .bold),
                 in: CGRect(x: 352, y: 126, width: 576, height: 90), lineHeight: 84, centered: true, on: canvas)
    try drawText("Markdown to PDF or PNG", font: systemFont(44, weight: .semibold),
                 in: CGRect(x: 352, y: 226, width: 576, height: 64), lineHeight: 52, centered: true, on: canvas)
    try drawText("macOS command-line tool", font: systemFont(36, weight: .regular), color: Palette.muted,
                 in: CGRect(x: 352, y: 292, width: 576, height: 48), lineHeight: 44, centered: true, on: canvas)

    let left = CGRect(x: 412, y: 368, width: 212, height: 144)
    let right = CGRect(x: 656, y: 368, width: 212, height: 144)
    canvas.box(left, radius: 8, fill: Palette.panel, stroke: Palette.socialFrame)
    canvas.box(right, radius: 8, fill: Palette.page, stroke: Palette.socialFrame)
    drawArrow(on: canvas)

    let font = try menlo(18)
    let syntax = try NSRegularExpression(pattern: #"\x60{3}(?:mermaid)?"#)
    for (index, line) in try mermaidFence(in: lines).enumerated() {
        try drawText(line, font: font, accents: syntax,
                     in: CGRect(x: 420, y: 396 + index * 22, width: 196, height: 22),
                     lineHeight: 22, on: canvas)
    }

    let crop = try flowchartCrop(from: rendered)
    let inset = right.insetBy(dx: 8, dy: 8)
    let scale = min(inset.width / CGFloat(crop.width), inset.height / CGFloat(crop.height))
    let width = CGFloat(crop.width) * scale
    let height = CGFloat(crop.height) * scale
    let fitted = CGRect(x: right.midX - width / 2, y: right.midY - height / 2, width: width, height: height)
    canvas.draw(crop, in: fitted, clip: right, radius: 8)

    try canvas.writePNG(to: url)
    let size = try url.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
    guard size > 0, size < 1_000_000 else {
        throw ImageError("Social preview must be smaller than 1 MB, got \(size) bytes")
    }
}

enum LanguagePreferences {
    static let domain = "marsdawn" as CFString
    static let key = "AppleLanguages" as CFString

    static func save(to url: URL) throws {
        guard let value = CFPreferencesCopyValue(key, domain, kCFPreferencesCurrentUser, kCFPreferencesAnyHost) else {
            throw ImageError("Could not save marsdawn AppleLanguages")
        }
        // A binary plist preserves the old value's type, including unusual existing values.
        let data = try PropertyListSerialization.data(fromPropertyList: [value], format: .binary, options: 0)
        try data.write(to: url)
    }

    static func restore(from url: URL) throws {
        let data = try Data(contentsOf: url)
        guard let snapshot = try PropertyListSerialization.propertyList(from: data, format: nil) as? [Any],
              let value = snapshot.first else {
            throw ImageError("Could not read the saved marsdawn AppleLanguages")
        }
        CFPreferencesSetValue(key, value as CFPropertyList, domain, kCFPreferencesCurrentUser, kCFPreferencesAnyHost)
        guard CFPreferencesSynchronize(domain, kCFPreferencesCurrentUser, kCFPreferencesAnyHost) else {
            throw ImageError("Could not restore marsdawn AppleLanguages")
        }
    }

    static func removeEmptyDomain() throws {
        let url = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Preferences/marsdawn.plist")
        guard FileManager.default.fileExists(atPath: url.path) else { return }
        let data = try Data(contentsOf: url)
        if let domain = try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
           domain.isEmpty {
            try FileManager.default.removeItem(at: url)
        }
    }
}

func run(_ arguments: [String]) throws -> Int32 {
    let paths = arguments.dropFirst().map { URL(fileURLWithPath: $0) }
    switch (arguments.first, paths.count) {
    case ("language", 0):
        guard let preferred = Locale.preferredLanguages.first else {
            throw ImageError("Could not read the system's first preferred language")
        }
        print(preferred)
    case ("save-language", 1):
        try LanguagePreferences.save(to: paths[0])
    case ("restore-language", 1):
        try LanguagePreferences.restore(from: paths[0])
    case ("remove-empty-domain", 0):
        try LanguagePreferences.removeEmptyDomain()
    case ("check-export", 3):
        try checkExport(markdown: paths[0], json: paths[1], png: paths[2])
    case ("render", 2):
        let lines = try markdownLines(paths[0])
        let directory = paths[1]
        let rendered = try loadPNG(directory.appendingPathComponent("sample-rendered.png"))
        try drawReadme(lines: lines, rendered: rendered, to: directory.appendingPathComponent("readme-comparison.png"))
        try drawSocial(lines: lines, rendered: rendered, to: directory.appendingPathComponent("social-preview.png"))
    case ("compare", 2):
        let first = try DecodedPixels(loadPNG(paths[0]))
        let second = try DecodedPixels(loadPNG(paths[1]))
        let count = first.differences(from: second)
        print("\(paths[0].lastPathComponent): \(count == 0 ? "identical" : "differs (\(count) pixels)")")
        return count == 0 ? 0 : 1
    case ("report", 2):
        let image = try DecodedPixels(loadPNG(paths[0]))
        let bytes = try paths[0].resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
        print("\(paths[1].path)  \(image.width)x\(image.height)  \(bytes) bytes  sha256 \(try image.sha256())")
    default:
        throw ImageError("Usage: compose compare A B (or run make-images.sh to regenerate the images)")
    }
    return 0
}

do {
    exit(try run(Array(CommandLine.arguments.dropFirst())))
} catch {
    FileHandle.standardError.write(Data("compose: \(error.localizedDescription)\n".utf8))
    exit(1)
}
