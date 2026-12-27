import AppKit
import CoreGraphics
import Foundation

// Generates a standard multi-size PNG-backed Windows .ico matching the macOS AniSub "あ" icon!
let args = CommandLine.arguments
let outPath = args.count > 1 ? args[1] : "Resources/icon.ico"

func renderIconPNG(size: Int) -> Data {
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

    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    let ctx = NSGraphicsContext.current!.cgContext

    let rect = CGRect(x: 0, y: 0, width: s, height: s)
    let inset = s * 0.04
    let card = rect.insetBy(dx: inset, dy: inset)
    let radius = card.width * 0.22
    let path = CGPath(roundedRect: card, cornerWidth: radius, cornerHeight: radius, transform: nil)
    ctx.addPath(path)
    ctx.clip()

    let cs = CGColorSpaceCreateDeviceRGB()
    let grad = CGGradient(
        colorsSpace: cs,
        colors: [
            CGColor(colorSpace: cs, components: [0.06, 0.14, 0.28, 1.0])!,
            CGColor(colorSpace: cs, components: [0.06, 0.44, 0.56, 1.0])!
        ] as CFArray,
        locations: [0.0, 1.0]
    )!
    ctx.drawLinearGradient(grad, start: CGPoint(x: 0, y: s), end: CGPoint(x: s, y: 0), options: [])

    // Subtitle bars near bottom (matching macOS AniSub icon!)
    let bar1 = CGRect(x: s * 0.20, y: s * 0.22, width: s * 0.60, height: s * 0.065)
    let p1 = CGPath(roundedRect: bar1, cornerWidth: bar1.height / 2, cornerHeight: bar1.height / 2, transform: nil)
    ctx.setFillColor(CGColor(colorSpace: cs, components: [0.35, 0.92, 0.85, 0.95])!)
    ctx.addPath(p1)
    ctx.fillPath()

    let bar2 = CGRect(x: s * 0.28, y: s * 0.125, width: s * 0.44, height: s * 0.05)
    let p2 = CGPath(roundedRect: bar2, cornerWidth: bar2.height / 2, cornerHeight: bar2.height / 2, transform: nil)
    ctx.setFillColor(CGColor(colorSpace: cs, components: [1.0, 0.90, 0.48, 0.92])!)
    ctx.addPath(p2)
    ctx.fillPath()

    // Signature "あ" glyph
    let glyph = "あ" as NSString
    let font = NSFont.systemFont(ofSize: s * 0.48, weight: .bold)
    let attrs: [NSAttributedString.Key: Any] = [
        .font: font,
        .foregroundColor: NSColor.white
    ]
    let gSize = glyph.size(withAttributes: attrs)
    glyph.draw(
        at: NSPoint(x: (s - gSize.width) / 2.0, y: s * 0.34 + (s * 0.50 - gSize.height) / 2.0),
        withAttributes: attrs
    )

    NSGraphicsContext.restoreGraphicsState()
    return rep.representation(using: .png, properties: [:])!
}

let sizes = [256, 64, 48, 32, 16]
let pngs = sizes.map { (size: $0, data: renderIconPNG(size: $0)) }

// Build standard ICO binary header + directory + PNG payloads
var ico = Data()
func appendU16(_ v: UInt16) { var le = v.littleEndian; withUnsafeBytes(of: &le) { ico.append(contentsOf: $0) } }
func appendU32(_ v: UInt32) { var le = v.littleEndian; withUnsafeBytes(of: &le) { ico.append(contentsOf: $0) } }

appendU16(0) // reserved
appendU16(1) // type = ICO
appendU16(UInt16(pngs.count))

var offset = UInt32(6 + pngs.count * 16)
for item in pngs {
    ico.append(item.size >= 256 ? 0 : UInt8(item.size)) // width (0 = 256)
    ico.append(item.size >= 256 ? 0 : UInt8(item.size)) // height (0 = 256)
    ico.append(0) // palette
    ico.append(0) // reserved
    appendU16(1)  // planes
    appendU16(32) // bpp
    appendU32(UInt32(item.data.count))
    appendU32(offset)
    offset += UInt32(item.data.count)
}
for item in pngs {
    ico.append(item.data)
}

let outURL = URL(fileURLWithPath: outPath)
try FileManager.default.createDirectory(at: outURL.deletingLastPathComponent(), withIntermediateDirectories: true)
try ico.write(to: outURL)
print("Generated Windows ICO (\(ico.count) bytes) at \(outPath)")
