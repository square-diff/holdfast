// Usage: swift scripts/icon.swift <output.icns>
// A kelp holdfast: one stalk, root-like fingers gripping a rock.
import AppKit

guard CommandLine.arguments.count == 2 else {
    FileHandle.standardError.write(Data("usage: swift scripts/icon.swift <output.icns>\n".utf8))
    exit(2)
}
let output = URL(fileURLWithPath: CommandLine.arguments[1])

func color(_ hex: Int) -> CGColor {
    CGColor(srgbRed: CGFloat(hex >> 16 & 255) / 255, green: CGFloat(hex >> 8 & 255) / 255, blue: CGFloat(hex & 255) / 255, alpha: 1)
}
let offWhite = color(0xF3F1E6)

/// Draws on a 1024 canvas with the origin at the bottom left.
func draw(_ c: CGContext) {
    let body = CGPath(roundedRect: CGRect(x: 100, y: 100, width: 824, height: 824), cornerWidth: 186, cornerHeight: 186, transform: nil)

    c.saveGState()
    c.setShadow(offset: CGSize(width: 0, height: -10 * c.ctm.a), blur: 24 * c.ctm.a, color: CGColor(gray: 0, alpha: 0.28))
    c.addPath(body)
    c.setFillColor(color(0x0F5C55))
    c.fillPath()
    c.restoreGState()

    c.addPath(body)
    c.clip()
    let gradient = CGGradient(colorsSpace: CGColorSpace(name: CGColorSpace.sRGB)!,
                              colors: [color(0x17776C), color(0x0C4F4A)] as CFArray, locations: [0, 1])!
    c.drawLinearGradient(gradient, start: CGPoint(x: 512, y: 924), end: CGPoint(x: 512, y: 100), options: [])

    func at(_ x: CGFloat, _ y: CGFloat) -> CGPoint { CGPoint(x: x, y: y) }

    // The rock.
    c.move(to: at(150, 100))
    c.addCurve(to: at(470, 470), control1: at(170, 340), control2: at(290, 470))
    c.addCurve(to: at(874, 100), control1: at(700, 470), control2: at(850, 330))
    c.closePath()
    c.setFillColor(color(0x52A08F))
    c.fillPath()

    // Everything else is the plant.
    c.setFillColor(offWhite)

    /// A stroke that tapers from one width to another, made of overlapping dots along a curve.
    func limb(_ p: [CGPoint], _ from: CGFloat, _ to: CGFloat) {
        for step in 0...500 {
            let t = CGFloat(step) / 500, u = 1 - t
            let w = [u * u * u, 3 * u * u * t, 3 * u * t * t, t * t * t]
            let x = zip(w, p).reduce(0) { $0 + $1.0 * $1.1.x }, y = zip(w, p).reduce(0) { $0 + $1.0 * $1.1.y }
            let r = (from + (to - from) * t) / 2
            c.fillEllipse(in: CGRect(x: x - r, y: y - r, width: 2 * r, height: 2 * r))
        }
    }

    // Root-like fingers gripping the rock, each outer one forked.
    limb([at(512, 540), at(400, 470), at(250, 420), at(238, 206)], 90, 48)
    limb([at(362, 424), at(390, 360), at(384, 300), at(362, 220)], 56, 42)
    limb([at(512, 540), at(624, 470), at(774, 420), at(786, 206)], 90, 48)
    limb([at(662, 424), at(634, 360), at(640, 300), at(662, 220)], 56, 42)
    limb([at(512, 540), at(496, 420), at(530, 330), at(512, 212)], 78, 46)
    // Stalk and one long wavy blade.
    limb([at(512, 520), at(512, 580), at(506, 620), at(490, 660)], 98, 82)
    limb([at(490, 660), at(424, 744), at(474, 790), at(530, 800)], 82, 92)
    limb([at(530, 800), at(590, 810), at(636, 826), at(644, 874)], 92, 26)
}

func png(_ pixels: Int) throws -> Data {
    let c = CGContext(data: nil, width: pixels, height: pixels, bitsPerComponent: 8, bytesPerRow: 0,
                      space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    c.scaleBy(x: CGFloat(pixels) / 1024, y: CGFloat(pixels) / 1024)
    draw(c)
    guard let data = NSBitmapImageRep(cgImage: c.makeImage()!).representation(using: .png, properties: [:]) else {
        throw CocoaError(.fileWriteUnknown)
    }
    return data
}

let files = FileManager.default
let work = files.temporaryDirectory.appendingPathComponent("holdfast-icon-\(UUID().uuidString)")
let iconset = work.appendingPathComponent("Holdfast.iconset")
try files.createDirectory(at: iconset, withIntermediateDirectories: true)
for size in [16, 32, 128, 256, 512] {
    try png(size).write(to: iconset.appendingPathComponent("icon_\(size)x\(size).png"))
    try png(size * 2).write(to: iconset.appendingPathComponent("icon_\(size)x\(size)@2x.png"))
}
try files.createDirectory(at: output.deletingLastPathComponent(), withIntermediateDirectories: true)
let iconutil = Process()
iconutil.executableURL = URL(fileURLWithPath: "/usr/bin/iconutil")
iconutil.arguments = ["-c", "icns", "-o", output.path, iconset.path]
try iconutil.run()
iconutil.waitUntilExit()
try files.removeItem(at: work)
exit(iconutil.terminationStatus)
