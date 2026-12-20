// Draws the background of the installer disk image window.
//
//   swift scripts/dmg-background.swift packaging/dmg/layout.json "<App name>" <output.png> <1|2>
//
// scripts/dmg-layout.sh calls this at scale 1 and 2 and joins the two into one HiDPI TIFF.
// Icon centres come from layout.json, the same file the window layout is written from. The
// picture is larger than the window, in the same colour, so a taller title bar or a wider
// window on another macOS version never shows an edge.
//
// Finder draws icon labels in black in Light Mode and white in Dark Mode, on top of this
// picture. The flat background (#6f7683, relative luminance 0.18) keeps both at 4.5:1 or
// better, so the labels stay readable in either appearance.

import AppKit

let arguments = CommandLine.arguments
guard arguments.count == 5, let scale = Int(arguments[4]), scale == 1 || scale == 2 else {
    FileHandle.standardError.write(Data("usage: dmg-background.swift <layout.json> <app name> <output.png> <1|2>\n".utf8))
    exit(2)
}
let layoutData = try Data(contentsOf: URL(fileURLWithPath: arguments[1]))
let layout = try JSONSerialization.jsonObject(with: layoutData) as! [String: Any]
func point(_ key: String) -> CGPoint {
    let pair = layout[key] as! [Double]
    return CGPoint(x: pair[0], y: pair[1])
}
let appName = arguments[2]
let outputURL = URL(fileURLWithPath: arguments[3])

let content = point("content")
let width = content.x, height = content.y
let iconHalf = (layout["iconSize"] as! Double) / 2
let appCenter = point("app")
let applicationsCenter = point("applications")
let guideCenter = point("guide")
let canvasWidth = width + 160, canvasHeight = height + 140

guard let bitmap = NSBitmapImageRep(
    bitmapDataPlanes: nil, pixelsWide: Int(canvasWidth) * scale, pixelsHigh: Int(canvasHeight) * scale,
    bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
    colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)
else { fatalError("cannot allocate bitmap") }
bitmap.size = NSSize(width: canvasWidth, height: canvasHeight)

let context = NSGraphicsContext(bitmapImageRep: bitmap)!
NSGraphicsContext.saveGraphicsState()
NSGraphicsContext.current = context
// Top-left origin, like Finder's icon positions.
context.cgContext.translateBy(x: 0, y: canvasHeight)
context.cgContext.scaleBy(x: 1, y: -1)
let flipped = NSGraphicsContext(cgContext: context.cgContext, flipped: true)
NSGraphicsContext.current = flipped

let sRGB = NSColorSpace.sRGB
func color(_ hex: UInt32, _ alpha: CGFloat = 1) -> NSColor {
    NSColor(colorSpace: sRGB, components: [
        CGFloat((hex >> 16) & 0xff) / 255, CGFloat((hex >> 8) & 0xff) / 255, CGFloat(hex & 0xff) / 255, alpha,
    ], count: 4)
}

color(0x6f7683).setFill()
NSRect(x: 0, y: 0, width: canvasWidth, height: canvasHeight).fill()

func draw(_ text: String, size: CGFloat, weight: NSFont.Weight, in rect: NSRect, alignment: NSTextAlignment = .center) {
    let paragraph = NSMutableParagraphStyle()
    paragraph.alignment = alignment
    paragraph.lineBreakMode = .byWordWrapping
    paragraph.lineSpacing = 3
    let attributes: [NSAttributedString.Key: Any] = [
        .font: NSFont.systemFont(ofSize: size, weight: weight),
        .foregroundColor: NSColor.white,
        .paragraphStyle: paragraph,
    ]
    NSAttributedString(string: text, attributes: attributes).draw(with: rect, options: [.usesLineFragmentOrigin])
}

draw("把 \(appName) 拖到 Applications 文件夹", size: 20, weight: .semibold,
     in: NSRect(x: 24, y: 30, width: width - 48, height: 30))
draw("Drag \(appName) to Applications to install", size: 13, weight: .regular,
     in: NSRect(x: 24, y: 62, width: width - 48, height: 20))

// Arrow between the two icons.
let arrowStart = appCenter.x + iconHalf + 22, arrowEnd = applicationsCenter.x - iconHalf - 22
let shaft = NSBezierPath()
shaft.move(to: CGPoint(x: arrowStart, y: appCenter.y))
shaft.line(to: CGPoint(x: arrowEnd - 6, y: appCenter.y))
shaft.lineWidth = 5
shaft.lineCapStyle = .round
NSColor.white.setStroke()
shaft.stroke()
let head = NSBezierPath()
head.move(to: CGPoint(x: arrowEnd + 4, y: appCenter.y))
head.line(to: CGPoint(x: arrowEnd - 14, y: appCenter.y - 12))
head.line(to: CGPoint(x: arrowEnd - 14, y: appCenter.y + 12))
head.close()
NSColor.white.setFill()
head.fill()

// A hairline separating installation from the first-launch note.
color(0xffffff, 0.35).setFill()
NSRect(x: 40, y: (applicationsCenter.y + guideCenter.y) / 2 + 20, width: width - 80, height: 1).fill()

let noteX = guideCenter.x + iconHalf + 28
draw("第一次打开被系统拦下？", size: 15, weight: .semibold,
     in: NSRect(x: noteX, y: guideCenter.y - 36, width: width - noteX - 32, height: 22), alignment: .left)
draw("打开左边的「安装说明」，按步骤在「系统设置 → 隐私与安全性」里点「仍要打开」。",
     size: 13, weight: .regular,
     in: NSRect(x: noteX, y: guideCenter.y - 8, width: width - noteX - 32, height: 44), alignment: .left)

NSGraphicsContext.restoreGraphicsState()
guard let png = bitmap.representation(using: .png, properties: [:]) else { fatalError("cannot encode PNG") }
try png.write(to: outputURL)
