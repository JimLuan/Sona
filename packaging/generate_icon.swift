import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

let outputPath = CommandLine.arguments.count > 1
    ? CommandLine.arguments[1]
    : "dist/AppIcon_1024.png"

let size = 1024
let width = CGFloat(size)
let height = CGFloat(size)
let colorSpace = CGColorSpaceCreateDeviceRGB()

guard let ctx = CGContext(
    data: nil,
    width: size,
    height: size,
    bitsPerComponent: 8,
    bytesPerRow: size * 4,
    space: colorSpace,
    bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
) else {
    fputs("Failed to create CGContext\n", stderr)
    exit(1)
}

ctx.setAllowsAntialiasing(true)
ctx.setShouldAntialias(true)

// macOS squircle-like rounded background inset
let inset: CGFloat = 96
let cardRect = CGRect(x: inset, y: inset, width: width - inset * 2, height: height - inset * 2)
let radius: CGFloat = 190
let cardPath = CGPath(roundedRect: cardRect, cornerWidth: radius, cornerHeight: radius, transform: nil)

ctx.saveGState()
ctx.addPath(cardPath)
ctx.clip()

// Refined acoustic instrument slate gradient background
let bgColors = [
    CGColor(srgbRed: 0.12, green: 0.14, blue: 0.17, alpha: 1.0),
    CGColor(srgbRed: 0.08, green: 0.10, blue: 0.13, alpha: 1.0),
] as CFArray
if let bgGradient = CGGradient(colorsSpace: colorSpace, colors: bgColors, locations: [0.0, 1.0]) {
    ctx.drawLinearGradient(
        bgGradient,
        start: CGPoint(x: width * 0.5, y: height),
        end: CGPoint(x: width * 0.5, y: 0),
        options: []
    )
}

// Subtle acoustic grid arcs
ctx.setStrokeColor(CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.06))
ctx.setLineWidth(4)
for yFrac in [0.35, 0.50, 0.65] {
    let y = cardRect.minY + cardRect.height * yFrac
    ctx.move(to: CGPoint(x: cardRect.minX + 60, y: y))
    ctx.addLine(to: CGPoint(x: cardRect.maxX - 60, y: y))
    ctx.strokePath()
}

// Before-calibration boom peak curve (coral orange dashed)
let leftX = cardRect.minX + 90
let rightX = cardRect.maxX - 90
let baseY = cardRect.minY + cardRect.height * 0.44
let steps = 120

let beforePath = CGMutablePath()
let afterPath = CGMutablePath()

for i in 0...steps {
    let t = Double(i) / Double(steps)
    let x = leftX + CGFloat(t) * (rightX - leftX)
    let peak = 210.0 * exp(-pow((t - 0.34) / 0.13, 2)) + 135.0 * exp(-pow((t - 0.58) / 0.11, 2))
    let smooth = 38.0 * exp(-pow((t - 0.34) / 0.16, 2)) + 24.0 * exp(-pow((t - 0.58) / 0.14, 2))
    let yBefore = baseY + CGFloat(peak)
    let yAfter = baseY + CGFloat(smooth)
    if i == 0 {
        beforePath.move(to: CGPoint(x: x, y: yBefore))
        afterPath.move(to: CGPoint(x: x, y: yAfter))
    } else {
        beforePath.addLine(to: CGPoint(x: x, y: yBefore))
        afterPath.addLine(to: CGPoint(x: x, y: yAfter))
    }
}

ctx.saveGState()
ctx.setStrokeColor(CGColor(srgbRed: 0.93, green: 0.53, blue: 0.37, alpha: 0.85))
ctx.setLineWidth(20)
ctx.setLineCap(.round)
ctx.setLineDash(phase: 0, lengths: [28, 22])
ctx.addPath(beforePath)
ctx.strokePath()
ctx.restoreGState()

// After-calibration calm teal curve (solid)
ctx.saveGState()
ctx.setStrokeColor(CGColor(srgbRed: 0.18, green: 0.77, blue: 0.69, alpha: 1.0))
ctx.setLineWidth(30)
ctx.setLineCap(.round)
ctx.setLineJoin(.round)
ctx.addPath(afterPath)
ctx.strokePath()
ctx.restoreGState()

// Soundbar emblem bar near bottom
let barRect = CGRect(x: width * 0.28, y: cardRect.minY + 112, width: width * 0.44, height: 48)
let barPath = CGPath(roundedRect: barRect, cornerWidth: 24, cornerHeight: 24, transform: nil)
ctx.setFillColor(CGColor(srgbRed: 0.95, green: 0.96, blue: 0.98, alpha: 0.92))
ctx.addPath(barPath)
ctx.fillPath()

ctx.restoreGState()

// Subtle outer rim highlight
ctx.setStrokeColor(CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.14))
ctx.setLineWidth(6)
ctx.addPath(cardPath)
ctx.strokePath()

guard let cgImage = ctx.makeImage() else {
    fputs("Failed to create CGImage\n", stderr)
    exit(1)
}

let outURL = URL(fileURLWithPath: outputPath)
try? FileManager.default.createDirectory(at: outURL.deletingLastPathComponent(), withIntermediateDirectories: true)

guard let dest = CGImageDestinationCreateWithURL(outURL as CFURL, UTType.png.identifier as CFString, 1, nil) else {
    fputs("Failed to create image destination\n", stderr)
    exit(1)
}
CGImageDestinationAddImage(dest, cgImage, nil)
if !CGImageDestinationFinalize(dest) {
    fputs("Failed to write PNG\n", stderr)
    exit(1)
}
print("Generated icon PNG at \(outputPath)")
