import Cocoa

let sizes: [(name: String, px: Int)] = [
    ("icon_16x16.png", 16),
    ("icon_16x16@2x.png", 32),
    ("icon_32x32.png", 32),
    ("icon_32x32@2x.png", 64),
    ("icon_128x128.png", 128),
    ("icon_128x128@2x.png", 256),
    ("icon_256x256.png", 256),
    ("icon_256x256@2x.png", 512),
    ("icon_512x512.png", 512),
    ("icon_512x512@2x.png", 1024),
]

let iconsetPath = CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : "AppIcon.iconset"
try FileManager.default.createDirectory(atPath: iconsetPath, withIntermediateDirectories: true)

func renderIcon(size: Int) -> Data {
    let s = CGFloat(size)
    let rep = NSBitmapImageRep(
        bitmapDataPlanes: nil,
        pixelsWide: size,
        pixelsHigh: size,
        bitsPerSample: 8,
        samplesPerPixel: 4,
        hasAlpha: true,
        isPlanar: false,
        colorSpaceName: .deviceRGB,
        bytesPerRow: 0,
        bitsPerPixel: 0
    )!
    rep.size = NSSize(width: s, height: s)

    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    let ctx = NSGraphicsContext.current!.cgContext

    // macOS icon inset & continuous squircle-like rounded rect
    let inset = s * 0.085
    let rect = CGRect(x: inset, y: inset, width: s - inset * 2, height: s - inset * 2)
    let radius = rect.width * 0.225
    let path = CGPath(roundedRect: rect, cornerWidth: radius, cornerHeight: radius, transform: nil)

    // Subtle drop shadow
    ctx.saveGState()
    ctx.setShadow(offset: CGSize(width: 0, height: -s * 0.015), blur: s * 0.035, color: NSColor(white: 0, alpha: 0.24).cgColor)
    ctx.addPath(path)
    ctx.setFillColor(NSColor(red: 0.985, green: 0.976, blue: 0.955, alpha: 1.0).cgColor)
    ctx.fillPath()
    ctx.restoreGState()

    // Background warm paper gradient clipped to squircle
    ctx.saveGState()
    ctx.addPath(path)
    ctx.clip()

    let colors = [
        NSColor(red: 0.996, green: 0.992, blue: 0.980, alpha: 1.0).cgColor,
        NSColor(red: 0.955, green: 0.940, blue: 0.910, alpha: 1.0).cgColor,
    ] as CFArray
    let grad = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(), colors: colors, locations: [0.0, 1.0])!
    ctx.drawLinearGradient(grad, start: CGPoint(x: 0, y: rect.maxY), end: CGPoint(x: 0, y: rect.minY), options: [])

    // Subtle editorial bookmark ribbon on top-right
    let ribbonW = rect.width * 0.14
    let ribbonH = rect.height * 0.30
    let ribbonX = rect.maxX - rect.width * 0.24
    let ribbonTop = rect.maxY
    let ribbonBottom = ribbonTop - ribbonH
    let ribbonPath = CGMutablePath()
    ribbonPath.move(to: CGPoint(x: ribbonX, y: ribbonTop))
    ribbonPath.addLine(to: CGPoint(x: ribbonX + ribbonW, y: ribbonTop))
    ribbonPath.addLine(to: CGPoint(x: ribbonX + ribbonW, y: ribbonBottom))
    ribbonPath.addLine(to: CGPoint(x: ribbonX + ribbonW * 0.5, y: ribbonBottom + ribbonW * 0.35))
    ribbonPath.addLine(to: CGPoint(x: ribbonX, y: ribbonBottom))
    ribbonPath.closeSubpath()
    ctx.addPath(ribbonPath)
    ctx.setFillColor(NSColor(red: 0.78, green: 0.34, blue: 0.22, alpha: 1.0).cgColor)
    ctx.fillPath()

    // Crisp editorial lines representing clean prose
    let leftMargin = rect.minX + rect.width * 0.17
    let contentWidth = rect.width * 0.66
    let inkDark = NSColor(red: 0.14, green: 0.14, blue: 0.16, alpha: 1.0)
    let inkMuted = NSColor(red: 0.14, green: 0.14, blue: 0.16, alpha: 0.24)

    // Large serif "M" emblem
    let fontSize = rect.width * 0.44
    let font = NSFont(name: "NewYork-Bold", size: fontSize)
        ?? NSFont(name: "Georgia-Bold", size: fontSize)
        ?? NSFont.systemFont(ofSize: fontSize, weight: .bold)
    let attrs: [NSAttributedString.Key: Any] = [
        .font: font,
        .foregroundColor: inkDark
    ]
    let str = NSAttributedString(string: "M", attributes: attrs)
    let strSize = str.size()
    str.draw(at: CGPoint(x: leftMargin - rect.width * 0.01, y: rect.minY + rect.height * 0.35 - strSize.height * 0.08))

    // Clean prose lines at bottom
    let lineH = max(1.0, rect.height * 0.036)
    let lineWidths: [CGFloat] = [contentWidth, contentWidth * 0.74]
    for (idx, w) in lineWidths.enumerated() {
        let y = rect.minY + rect.height * (0.24 - CGFloat(idx) * 0.085)
        let lr = CGRect(x: leftMargin, y: y, width: w, height: lineH)
        let lp = CGPath(roundedRect: lr, cornerWidth: lineH * 0.5, cornerHeight: lineH * 0.5, transform: nil)
        ctx.addPath(lp)
        ctx.setFillColor(inkMuted.cgColor)
        ctx.fillPath()
    }

    // Subtle inner border
    ctx.addPath(path)
    ctx.setStrokeColor(NSColor(white: 0, alpha: 0.08).cgColor)
    ctx.setLineWidth(max(1.0, s * 0.008))
    ctx.strokePath()

    ctx.restoreGState()
    NSGraphicsContext.restoreGraphicsState()

    return rep.representation(using: .png, properties: [:])!
}

for item in sizes {
    let data = renderIcon(size: item.px)
    let outURL = URL(fileURLWithPath: iconsetPath).appendingPathComponent(item.name)
    try data.write(to: outURL)
}
print("Generated iconset at \(iconsetPath)")
