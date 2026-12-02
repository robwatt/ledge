#!/usr/bin/env swift
import AppKit
import CoreGraphics
import Foundation

// Renders a crisp HiDPI (@1x + @2x) Clean Light Frosted Glass DMG installer background
// for Ledge and writes a multi-representation TIFF suitable for Finder's DMG background.
//
// Usage:
//   swift scripts/render-dmg-background.swift <output.tiff> [version] [preview_2x.png]

let args = CommandLine.arguments
guard args.count >= 2 else {
    fputs("Usage: \(args[0]) <output.tiff> [version] [preview_2x.png]\n", stderr)
    exit(1)
}

let outputTiffPath = args[1]
let version = args.count >= 3 && !args[2].isEmpty ? args[2] : nil
let previewPngPath = args.count >= 4 && !args[3].isEmpty ? args[3] : nil

let logicalWidth: CGFloat = 640
let logicalHeight: CGFloat = 400

func renderImage(scale: CGFloat) -> Data {
    let pixelWidth = Int(logicalWidth * scale)
    let pixelHeight = Int(logicalHeight * scale)

    guard let rep = NSBitmapImageRep(
        bitmapDataPlanes: nil,
        pixelsWide: pixelWidth,
        pixelsHigh: pixelHeight,
        bitsPerSample: 8,
        samplesPerPixel: 4,
        hasAlpha: true,
        isPlanar: false,
        colorSpaceName: .deviceRGB,
        bytesPerRow: 0,
        bitsPerPixel: 0
    ) else {
        fatalError("Failed to allocate NSBitmapImageRep")
    }
    rep.size = NSSize(width: logicalWidth, height: logicalHeight)

    guard let baseContext = NSGraphicsContext(bitmapImageRep: rep) else {
        fatalError("Failed to create NSGraphicsContext")
    }

    let graphicsContext = NSGraphicsContext(cgContext: baseContext.cgContext, flipped: true)
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = graphicsContext
    let ctx = graphicsContext.cgContext

    // Flip coordinate system to top-left origin so layout matches Finder coordinates 1:1.
    ctx.translateBy(x: 0, y: logicalHeight)
    ctx.scaleBy(x: 1, y: -1)
    ctx.setAllowsAntialiasing(true)
    ctx.setShouldAntialias(true)
    ctx.setShouldSmoothFonts(true)

    let colorSpace = CGColorSpaceCreateDeviceRGB()

    // 1. Soft airy light-frosted gradient background
    let bgColors: [CGColor] = [
        NSColor(srgbRed: 0.965, green: 0.980, blue: 0.990, alpha: 1.0).cgColor,
        NSColor(srgbRed: 0.935, green: 0.958, blue: 0.976, alpha: 1.0).cgColor,
        NSColor(srgbRed: 0.902, green: 0.936, blue: 0.962, alpha: 1.0).cgColor,
    ]
    if let bgGradient = CGGradient(colorsSpace: colorSpace, colors: bgColors as CFArray, locations: [0.0, 0.52, 1.0]) {
        ctx.drawLinearGradient(
            bgGradient,
            start: CGPoint(x: 0, y: 0),
            end: CGPoint(x: logicalWidth, y: logicalHeight),
            options: []
        )
    }

    // 2. Subtle ambient Liquid Glass radial color washes echoing Ledge's slate-teal icon + macOS blue
    func drawRadialGlow(center: CGPoint, radius: CGFloat, color: NSColor) {
        let colors = [color.cgColor, color.withAlphaComponent(0).cgColor] as CFArray
        if let grad = CGGradient(colorsSpace: colorSpace, colors: colors, locations: [0.0, 1.0]) {
            ctx.drawRadialGradient(
                grad,
                startCenter: center,
                startRadius: 0,
                endCenter: center,
                endRadius: radius,
                options: []
            )
        }
    }

    drawRadialGlow(
        center: CGPoint(x: 150, y: 120),
        radius: 260,
        color: NSColor(srgbRed: 0.24, green: 0.58, blue: 0.69, alpha: 0.14)
    )
    drawRadialGlow(
        center: CGPoint(x: 500, y: 260),
        radius: 250,
        color: NSColor(srgbRed: 0.29, green: 0.54, blue: 0.85, alpha: 0.12)
    )

    // Subtle top specular hairline
    ctx.setFillColor(NSColor.white.withAlphaComponent(0.75).cgColor)
    ctx.fill(CGRect(x: 0, y: 0, width: logicalWidth, height: 1))

    // 3. Header: "Install Ledge" + optional version capsule + subtitle
    let titleFont = NSFont.systemFont(ofSize: 20, weight: .semibold)
    let titleColor = NSColor(srgbRed: 0.08, green: 0.14, blue: 0.20, alpha: 1.0)
    let titleAttr = NSAttributedString(
        string: "Install Ledge",
        attributes: [
            .font: titleFont,
            .foregroundColor: titleColor,
        ]
    )
    let titleSize = titleAttr.size()

    let versionAttr: NSAttributedString? = version.map { ver in
        NSAttributedString(
            string: "v\(ver)",
            attributes: [
                .font: NSFont.systemFont(ofSize: 11, weight: .semibold),
                .foregroundColor: NSColor(srgbRed: 0.20, green: 0.36, blue: 0.45, alpha: 1.0),
            ]
        )
    }

    let badgeGap: CGFloat = 8
    let badgePadX: CGFloat = 8
    let badgeHeight: CGFloat = 20
    let badgeWidth: CGFloat = versionAttr.map { ceil($0.size().width) + badgePadX * 2 } ?? 0
    let totalHeaderWidth = titleSize.width + (versionAttr != nil ? badgeGap + badgeWidth : 0)
    let headerStartX = round((logicalWidth - totalHeaderWidth) / 2)
    let titleY: CGFloat = 26

    titleAttr.draw(at: CGPoint(x: headerStartX, y: titleY))

    if let versionAttr {
        let badgeX = headerStartX + titleSize.width + badgeGap
        let badgeY = titleY + round((titleSize.height - badgeHeight) / 2) + 1
        let badgeRect = CGRect(x: badgeX, y: badgeY, width: badgeWidth, height: badgeHeight)
        let badgePath = CGPath(roundedRect: badgeRect, cornerWidth: badgeHeight / 2, cornerHeight: badgeHeight / 2, transform: nil)

        ctx.saveGState()
        ctx.addPath(badgePath)
        ctx.setFillColor(NSColor.white.withAlphaComponent(0.76).cgColor)
        ctx.fillPath()
        ctx.addPath(badgePath)
        ctx.setStrokeColor(NSColor(srgbRed: 0.20, green: 0.36, blue: 0.45, alpha: 0.20).cgColor)
        ctx.setLineWidth(1.0)
        ctx.strokePath()
        ctx.restoreGState()

        let vSize = versionAttr.size()
        versionAttr.draw(at: CGPoint(
            x: badgeRect.minX + (badgeRect.width - vSize.width) / 2,
            y: badgeRect.minY + (badgeRect.height - vSize.height) / 2 - 0.5
        ))
    }

    let subtitleAttr = NSAttributedString(
        string: "Drag Ledge into Applications to install",
        attributes: [
            .font: NSFont.systemFont(ofSize: 13, weight: .regular),
            .foregroundColor: NSColor(srgbRed: 0.30, green: 0.39, blue: 0.47, alpha: 1.0),
        ]
    )
    let subtitleSize = subtitleAttr.size()
    subtitleAttr.draw(at: CGPoint(x: round((logicalWidth - subtitleSize.width) / 2), y: 56))

    // 4. Frosted Glass Cards framing Ledge (left) and Applications (right)
    let cardY: CGFloat = 104
    let cardW: CGFloat = 186
    let cardH: CGFloat = 184
    let cardRadius: CGFloat = 24
    let leftCardRect = CGRect(x: 80, y: cardY, width: cardW, height: cardH)
    let rightCardRect = CGRect(x: 374, y: cardY, width: cardW, height: cardH)

    // Left card: soft elevated frosted glass surface
    let leftPath = CGPath(roundedRect: leftCardRect, cornerWidth: cardRadius, cornerHeight: cardRadius, transform: nil)
    ctx.saveGState()
    ctx.setShadow(
        offset: CGSize(width: 0, height: -5),
        blur: 18,
        color: NSColor(srgbRed: 0.09, green: 0.19, blue: 0.28, alpha: 0.09).cgColor
    )
    ctx.addPath(leftPath)
    ctx.setFillColor(NSColor.white.withAlphaComponent(0.76).cgColor)
    ctx.fillPath()
    ctx.restoreGState()

    // Subtle glass sheen inside left card
    ctx.saveGState()
    ctx.addPath(leftPath)
    ctx.clip()
    let leftSheenColors = [
        NSColor.white.withAlphaComponent(0.45).cgColor,
        NSColor.white.withAlphaComponent(0.0).cgColor,
    ] as CFArray
    if let sheenGrad = CGGradient(colorsSpace: colorSpace, colors: leftSheenColors, locations: [0.0, 0.55]) {
        ctx.drawLinearGradient(
            sheenGrad,
            start: CGPoint(x: leftCardRect.midX, y: leftCardRect.minY),
            end: CGPoint(x: leftCardRect.midX, y: leftCardRect.maxY),
            options: []
        )
    }
    ctx.restoreGState()

    ctx.saveGState()
    ctx.addPath(leftPath)
    ctx.setStrokeColor(NSColor.white.withAlphaComponent(0.92).cgColor)
    ctx.setLineWidth(1.25)
    ctx.strokePath()
    ctx.restoreGState()

    // Right card: inviting frosted glass drop zone with dashed border
    let rightPath = CGPath(roundedRect: rightCardRect, cornerWidth: cardRadius, cornerHeight: cardRadius, transform: nil)
    ctx.saveGState()
    ctx.addPath(rightPath)
    ctx.setFillColor(NSColor.white.withAlphaComponent(0.56).cgColor)
    ctx.fillPath()
    ctx.addPath(rightPath)
    ctx.setFillColor(NSColor(srgbRed: 0.25, green: 0.53, blue: 0.80, alpha: 0.045).cgColor)
    ctx.fillPath()
    ctx.restoreGState()

    ctx.saveGState()
    ctx.addPath(rightPath.copy(dashingWithPhase: 0, lengths: [6.5, 5.5]))
    ctx.setStrokeColor(NSColor(srgbRed: 0.22, green: 0.45, blue: 0.62, alpha: 0.36).cgColor)
    ctx.setLineWidth(1.5)
    ctx.strokePath()
    ctx.restoreGState()

    // 5. Center Frosted Arrow Badge between Ledge (x=173) and Applications (x=467)
    let arrowCenter = CGPoint(x: 320, y: 194)

    // Subtle guiding dots flanking the arrow badge
    for dx in [-36.0, 36.0] as [CGFloat] {
        let dotRect = CGRect(x: arrowCenter.x + dx - 2.2, y: arrowCenter.y - 2.2, width: 4.4, height: 4.4)
        ctx.setFillColor(NSColor(srgbRed: 0.22, green: 0.45, blue: 0.60, alpha: 0.24).cgColor)
        ctx.fillEllipse(in: dotRect)
    }

    let circleRadius: CGFloat = 22
    let circleRect = CGRect(
        x: arrowCenter.x - circleRadius,
        y: arrowCenter.y - circleRadius,
        width: circleRadius * 2,
        height: circleRadius * 2
    )
    ctx.saveGState()
    ctx.setShadow(
        offset: CGSize(width: 0, height: -3),
        blur: 12,
        color: NSColor(srgbRed: 0.09, green: 0.19, blue: 0.28, alpha: 0.12).cgColor
    )
    ctx.setFillColor(NSColor.white.withAlphaComponent(0.88).cgColor)
    ctx.fillEllipse(in: circleRect)
    ctx.restoreGState()

    ctx.saveGState()
    ctx.setStrokeColor(NSColor(srgbRed: 0.22, green: 0.45, blue: 0.60, alpha: 0.20).cgColor)
    ctx.setLineWidth(1.0)
    ctx.strokeEllipse(in: circleRect)
    ctx.restoreGState()

    // Crisp right-pointing arrow inside the badge
    ctx.saveGState()
    ctx.setStrokeColor(NSColor(srgbRed: 0.15, green: 0.40, blue: 0.54, alpha: 1.0).cgColor)
    ctx.setLineWidth(2.4)
    ctx.setLineCap(.round)
    ctx.setLineJoin(.round)
    ctx.beginPath()
    ctx.move(to: CGPoint(x: arrowCenter.x - 8, y: arrowCenter.y))
    ctx.addLine(to: CGPoint(x: arrowCenter.x + 8, y: arrowCenter.y))
    ctx.move(to: CGPoint(x: arrowCenter.x + 2, y: arrowCenter.y - 6))
    ctx.addLine(to: CGPoint(x: arrowCenter.x + 8, y: arrowCenter.y))
    ctx.addLine(to: CGPoint(x: arrowCenter.x + 2, y: arrowCenter.y + 6))
    ctx.strokePath()
    ctx.restoreGState()

    // 6. Subtle First-Launch Gatekeeper Note Banner at bottom
    let bannerRect = CGRect(x: 42, y: 316, width: logicalWidth - 84, height: 54)
    let bannerPath = CGPath(roundedRect: bannerRect, cornerWidth: 13, cornerHeight: 13, transform: nil)

    ctx.saveGState()
    ctx.addPath(bannerPath)
    ctx.setFillColor(NSColor.white.withAlphaComponent(0.68).cgColor)
    ctx.fillPath()
    ctx.addPath(bannerPath)
    ctx.setStrokeColor(NSColor(srgbRed: 0.18, green: 0.34, blue: 0.46, alpha: 0.12).cgColor)
    ctx.setLineWidth(1.0)
    ctx.strokePath()
    ctx.restoreGState()

    // Info icon circle on the left of the note banner
    let infoCenter = CGPoint(x: bannerRect.minX + 22, y: bannerRect.midY)
    let infoRadius: CGFloat = 8.5
    let infoRect = CGRect(
        x: infoCenter.x - infoRadius,
        y: infoCenter.y - infoRadius,
        width: infoRadius * 2,
        height: infoRadius * 2
    )
    ctx.setFillColor(NSColor(srgbRed: 0.18, green: 0.44, blue: 0.58, alpha: 0.14).cgColor)
    ctx.fillEllipse(in: infoRect)
    let infoGlyph = NSAttributedString(
        string: "i",
        attributes: [
            .font: NSFont.systemFont(ofSize: 11, weight: .bold),
            .foregroundColor: NSColor(srgbRed: 0.15, green: 0.39, blue: 0.53, alpha: 1.0),
        ]
    )
    let infoSize = infoGlyph.size()
    infoGlyph.draw(at: CGPoint(
        x: infoCenter.x - infoSize.width / 2,
        y: infoCenter.y - infoSize.height / 2 - 0.5
    ))

    // Two-line clear note matching README Gatekeeper instructions
    let noteTextX = bannerRect.minX + 39
    let notePrimaryColor = NSColor(srgbRed: 0.20, green: 0.28, blue: 0.36, alpha: 1.0)
    let noteSecondaryColor = NSColor(srgbRed: 0.35, green: 0.44, blue: 0.52, alpha: 1.0)

    let line1 = NSMutableAttributedString()
    line1.append(NSAttributedString(
        string: "First launch: ",
        attributes: [
            .font: NSFont.systemFont(ofSize: 11, weight: .semibold),
            .foregroundColor: notePrimaryColor,
        ]
    ))
    line1.append(NSAttributedString(
        string: "If macOS prompts, open ",
        attributes: [
            .font: NSFont.systemFont(ofSize: 11, weight: .regular),
            .foregroundColor: noteSecondaryColor,
        ]
    ))
    line1.append(NSAttributedString(
        string: "System Settings → Privacy & Security → Open Anyway",
        attributes: [
            .font: NSFont.systemFont(ofSize: 11, weight: .medium),
            .foregroundColor: notePrimaryColor,
        ]
    ))
    line1.append(NSAttributedString(
        string: ".",
        attributes: [
            .font: NSFont.systemFont(ofSize: 11, weight: .regular),
            .foregroundColor: noteSecondaryColor,
        ]
    ))
    line1.draw(at: CGPoint(x: noteTextX, y: bannerRect.minY + 11))

    let line2 = NSAttributedString(
        string: "Grant Accessibility access when prompted so Ledge can group windows.",
        attributes: [
            .font: NSFont.systemFont(ofSize: 10.5, weight: .regular),
            .foregroundColor: noteSecondaryColor,
        ]
    )
    line2.draw(at: CGPoint(x: noteTextX, y: bannerRect.minY + 29))

    NSGraphicsContext.restoreGraphicsState()

    guard let pngData = rep.representation(using: .png, properties: [:]) else {
        fatalError("Failed to encode PNG representation")
    }
    return pngData
}

let tempDir = FileManager.default.temporaryDirectory
    .appendingPathComponent("ledge-dmg-bg-\(UUID().uuidString)", isDirectory: true)
try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
defer { try? FileManager.default.removeItem(at: tempDir) }

let png1xURL = tempDir.appendingPathComponent("bg.png")
let png2xURL = tempDir.appendingPathComponent("bg@2x.png")

let data1x = renderImage(scale: 1.0)
let data2x = renderImage(scale: 2.0)

try data1x.write(to: png1xURL)
try data2x.write(to: png2xURL)

if let previewPngPath {
    try data2x.write(to: URL(fileURLWithPath: previewPngPath))
}

let outputDir = URL(fileURLWithPath: outputTiffPath).deletingLastPathComponent()
try FileManager.default.createDirectory(at: outputDir, withIntermediateDirectories: true)

let tiffProcess = Process()
tiffProcess.executableURL = URL(fileURLWithPath: "/usr/bin/tiffutil")
tiffProcess.arguments = ["-cathidpicheck", png1xURL.path, png2xURL.path, "-out", outputTiffPath]
try tiffProcess.run()
tiffProcess.waitUntilExit()

if tiffProcess.terminationStatus != 0 {
    fputs("Error: tiffutil failed with exit code \(tiffProcess.terminationStatus)\n", stderr)
    exit(tiffProcess.terminationStatus)
}
