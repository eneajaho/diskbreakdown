// Builds the README image from window captures made from sample data (no real folders are read):
//
//   bash scripts/readme-image.sh            # runs this script for you
//   swift scripts/make-readme-image.swift <captures folder> <DiskBreakdown.app> <output folder>
//
// Writes docs/readme-light.png and docs/readme-dark.png: the Overview, the confirmation sheet that
// lists every item before anything moves, and the app icon, on a soft background.
import AppKit

let args = CommandLine.arguments
guard args.count == 4 else {
    print("usage: swift make-readme-image.swift <captures folder> <DiskBreakdown.app> <output folder>")
    exit(2)
}
let captures = URL(filePath: args[1])
let appURL = URL(filePath: args[2])
let output = URL(filePath: args[3])
try? FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)

func load(_ name: String) -> NSBitmapImageRep {
    guard let data = try? Data(contentsOf: captures.appending(path: name)), let rep = NSBitmapImageRep(data: data) else {
        print("missing \(name) in \(captures.path)"); exit(1)
    }
    return rep
}

/// The disk card and the treemap from the window capture, without the sidebar and toolbar (they draw
/// blank when captured offscreen) and without the tiles below.
func content(_ rep: NSBitmapImageRep) -> CGImage {
    let full = rep.cgImage!
    let x = Int(Double(full.width) * 0.226)    // right of the sidebar
    let top = Int(Double(full.height) * 0.072) // below the toolbar
    let bottom = Int(Double(full.height) * 0.815)
    return full.cropping(to: CGRect(x: x, y: top, width: full.width - x, height: bottom - top))!
}

func roundedImage(_ image: CGImage, in rect: CGRect, radius: CGFloat, context: CGContext, shadow: CGFloat, border: NSColor) {
    context.saveGState()
    context.setShadow(offset: CGSize(width: 0, height: -shadow * 0.35), blur: shadow,
                      color: NSColor.black.withAlphaComponent(0.28).cgColor)
    let path = CGPath(roundedRect: rect, cornerWidth: radius, cornerHeight: radius, transform: nil)
    context.addPath(path)
    context.setFillColor(NSColor.white.cgColor)
    context.fillPath()
    context.restoreGState()

    context.saveGState()
    context.addPath(path)
    context.clip()
    context.draw(image, in: rect)
    context.restoreGState()

    context.saveGState()
    context.addPath(path)
    context.setStrokeColor(border.cgColor)
    context.setLineWidth(2)
    context.strokePath()
    context.restoreGState()
}

func make(_ scheme: String) {
    let width = 2400, height = 1500
    let space = CGColorSpace(name: CGColorSpace.sRGB)!
    let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0, space: space,
                            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    let dark = scheme == "dark"

    // Background: the app's green, soft in light mode and deep in dark mode.
    let colors = dark
        ? [NSColor(srgbRed: 0.03, green: 0.16, blue: 0.12, alpha: 1), NSColor(srgbRed: 0.05, green: 0.09, blue: 0.10, alpha: 1)]
        : [NSColor(srgbRed: 0.86, green: 0.95, blue: 0.90, alpha: 1), NSColor(srgbRed: 0.97, green: 0.98, blue: 0.97, alpha: 1)]
    let gradient = CGGradient(colorsSpace: space, colors: colors.map(\.cgColor) as CFArray, locations: [0, 1])!
    context.drawLinearGradient(gradient, start: CGPoint(x: 0, y: CGFloat(height)), end: CGPoint(x: CGFloat(width), y: 0), options: [])

    let border = dark ? NSColor.white.withAlphaComponent(0.10) : NSColor.black.withAlphaComponent(0.08)

    // The Overview, large, slightly to the left.
    let overview = content(load("window-\(scheme).png"))
    let overviewWidth: CGFloat = 1820
    let overviewHeight = overviewWidth * CGFloat(overview.height) / CGFloat(overview.width)
    let overviewRect = CGRect(x: 150, y: CGFloat(height) - 110 - overviewHeight, width: overviewWidth, height: overviewHeight)
    roundedImage(overview, in: overviewRect, radius: 28, context: context, shadow: 60, border: border)

    // The confirmation sheet, in front at the bottom right.
    let sheet = load("confirm-\(scheme).png").cgImage!
    let sheetWidth: CGFloat = 900
    let sheetHeight = sheetWidth * CGFloat(sheet.height) / CGFloat(sheet.width)
    let sheetRect = CGRect(x: CGFloat(width) - 110 - sheetWidth, y: 90, width: sheetWidth, height: sheetHeight)
    roundedImage(sheet, in: sheetRect, radius: 22, context: context, shadow: 70, border: border)

    // The app icon, bottom left.
    let icon = NSWorkspace.shared.icon(forFile: appURL.path)
    icon.size = NSSize(width: 1024, height: 1024)
    if let cgIcon = icon.cgImage(forProposedRect: nil, context: nil, hints: nil) {
        context.saveGState()
        context.setShadow(offset: CGSize(width: 0, height: -12), blur: 40, color: NSColor.black.withAlphaComponent(0.25).cgColor)
        context.draw(cgIcon, in: CGRect(x: 70, y: 40, width: 360, height: 360))
        context.restoreGState()
    }

    let rep = NSBitmapImageRep(cgImage: context.makeImage()!)
    let url = output.appending(path: "readme-\(scheme).png")
    try! rep.representation(using: .png, properties: [:])!.write(to: url)
    print("wrote \(url.path)")
}

make("light")
make("dark")
