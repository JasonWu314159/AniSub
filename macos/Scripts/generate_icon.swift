#!/usr/bin/env swift
import AppKit
import Foundation

guard CommandLine.arguments.count >= 2 else {
    fputs("Usage: generate_icon.swift <output_icns_path>\n", stderr)
    exit(1)
}

let outputICNSPath = CommandLine.arguments[1]

func renderPNG(size: Int) -> Data? {
    let s = CGFloat(size)
    guard let rep = NSBitmapImageRep(
        bitmapDataPlanes: nil,
        pixelsWide: size,
        pixelsHigh: size,
        bitsPerSample: 8,
        samplesPerPixel: 4,
        hasAlpha: true,
        isPlanar: false,
        colorSpaceName: .calibratedRGB,
        bytesPerRow: 0,
        bitsPerPixel: 0
    ) else { return nil }

    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)

    let inset = s * 0.08
    let rect = NSRect(x: inset, y: inset, width: s - inset * 2, height: s - inset * 2)
    let corner = s * 0.22
    let bgPath = NSBezierPath(roundedRect: rect, xRadius: corner, yRadius: corner)

    // Distinct AniSub anime cyan-indigo-coral theme
    let gradient = NSGradient(colors: [
        NSColor(calibratedRed: 0.04, green: 0.24, blue: 0.34, alpha: 1.0),
        NSColor(calibratedRed: 0.07, green: 0.44, blue: 0.56, alpha: 1.0),
        NSColor(calibratedRed: 0.16, green: 0.18, blue: 0.38, alpha: 1.0)
    ])!
    gradient.draw(in: bgPath, angle: -40)

    NSColor.white.withAlphaComponent(0.26).setStroke()
    bgPath.lineWidth = max(1, s * 0.016)
    bgPath.stroke()

    // Draw anime play triangle glow + "あ"
    let charStr = "あ" as NSString
    let font = NSFont.systemFont(ofSize: s * 0.44, weight: .heavy)
    let attrs: [NSAttributedString.Key: Any] = [
        .font: font,
        .foregroundColor: NSColor.white
    ]
    let strSize = charStr.size(withAttributes: attrs)
    let strPoint = NSPoint(x: (s - strSize.width) / 2.0, y: s * 0.37)
    charStr.draw(at: strPoint, withAttributes: attrs)

    // Small sync ring badge
    let bar1 = NSRect(x: s * 0.20, y: s * 0.22, width: s * 0.60, height: s * 0.072)
    NSColor(calibratedRed: 0.38, green: 0.94, blue: 0.84, alpha: 1.0).setFill()
    NSBezierPath(roundedRect: bar1, xRadius: s * 0.036, yRadius: s * 0.036).fill()

    let bar2 = NSRect(x: s * 0.28, y: s * 0.13, width: s * 0.44, height: s * 0.048)
    NSColor(calibratedRed: 1.0, green: 0.88, blue: 0.48, alpha: 0.95).setFill()
    NSBezierPath(roundedRect: bar2, xRadius: s * 0.024, yRadius: s * 0.024).fill()

    NSGraphicsContext.restoreGraphicsState()
    return rep.representation(using: .png, properties: [:])
}

let chunks: [(fourCC: String, px: Int)] = [
    ("icp4", 16), ("icp5", 32), ("icp6", 64),
    ("ic07", 128), ("ic08", 256), ("ic09", 512), ("ic10", 1024),
    ("ic11", 32), ("ic12", 64), ("ic13", 256), ("ic14", 512)
]

var pngCache: [Int: Data] = [:]
var body = Data()

for entry in chunks {
    let pngData: Data
    if let cached = pngCache[entry.px] {
        pngData = cached
    } else if let rendered = renderPNG(size: entry.px) {
        pngCache[entry.px] = rendered
        pngData = rendered
    } else {
        continue
    }
    body.append(contentsOf: entry.fourCC.utf8)
    var chunkLen = UInt32(8 + pngData.count).bigEndian
    withUnsafeBytes(of: &chunkLen) { body.append(contentsOf: $0) }
    body.append(pngData)
}

var icns = Data()
icns.append(contentsOf: "icns".utf8)
var totalLen = UInt32(8 + body.count).bigEndian
withUnsafeBytes(of: &totalLen) { icns.append(contentsOf: $0) }
icns.append(body)

try icns.write(to: URL(fileURLWithPath: outputICNSPath))
