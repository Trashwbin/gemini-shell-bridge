#!/usr/bin/env swift
import AppKit
import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

// Renders a Retina (1320x800 @ 144 DPI -> 660x400 pt) DMG installer background
// using native macOS AppKit/CoreGraphics so CJK & SF typography stays sharp with zero external deps.

let args = CommandLine.arguments
guard args.count >= 3 else {
  fputs("usage: render_dmg_bg.swift <output.png> <version>\n", stderr)
  exit(2)
}

let outputPath = args[1]
let version = args[2]

let widthPt: CGFloat = 660
let heightPt: CGFloat = 400
let scale: CGFloat = 2.0
let widthPx = Int(widthPt * scale)
let heightPx = Int(heightPt * scale)

guard let rep = NSBitmapImageRep(
  bitmapDataPlanes: nil,
  pixelsWide: widthPx,
  pixelsHigh: heightPx,
  bitsPerSample: 8,
  samplesPerPixel: 4,
  hasAlpha: true,
  isPlanar: false,
  colorSpaceName: .deviceRGB,
  bytesPerRow: 0,
  bitsPerPixel: 0
) else {
  fputs("error: failed to allocate bitmap\n", stderr)
  exit(1)
}
rep.size = NSSize(width: widthPt, height: heightPt)

guard let nsCtx = NSGraphicsContext(bitmapImageRep: rep) else {
  fputs("error: failed to create graphics context\n", stderr)
  exit(1)
}

NSGraphicsContext.saveGraphicsState()
NSGraphicsContext.current = nsCtx
let ctx = nsCtx.cgContext
ctx.setAllowsAntialiasing(true)
ctx.setShouldAntialias(true)
ctx.setAllowsFontSmoothing(true)
ctx.setShouldSmoothFonts(true)

// Helper: convert Finder top-down y to CoreGraphics bottom-up y
func cgY(_ topY: CGFloat) -> CGFloat { heightPt - topY }

// 1. Clean Apple-style light gradient background
let colorSpace = CGColorSpaceCreateDeviceRGB()
let bgColors = [
  NSColor(calibratedRed: 0.965, green: 0.972, blue: 0.985, alpha: 1.0).cgColor,
  NSColor(calibratedRed: 0.992, green: 0.994, blue: 0.998, alpha: 1.0).cgColor,
] as CFArray
if let grad = CGGradient(colorsSpace: colorSpace, colors: bgColors, locations: [0.0, 1.0]) {
  ctx.drawLinearGradient(
    grad,
    start: CGPoint(x: widthPt / 2, y: heightPt),
    end: CGPoint(x: widthPt / 2, y: 0),
    options: []
  )
}

// 2. Subtle top title + version badge
let titleParagraph = NSMutableParagraphStyle()
titleParagraph.alignment = .center

let titleStr = NSMutableAttributedString(
  string: "Gemini Shell Bridge  ",
  attributes: [
    .font: NSFont.systemFont(ofSize: 16, weight: .semibold),
    .foregroundColor: NSColor(calibratedWhite: 0.14, alpha: 1.0),
    .paragraphStyle: titleParagraph,
  ]
)
titleStr.append(
  NSAttributedString(
    string: "v\(version)",
    attributes: [
      .font: NSFont.monospacedDigitSystemFont(ofSize: 12.5, weight: .medium),
      .foregroundColor: NSColor(calibratedRed: 0.25, green: 0.45, blue: 0.85, alpha: 1.0),
      .paragraphStyle: titleParagraph,
    ]
  )
)
titleStr.draw(in: NSRect(x: 40, y: cgY(58), width: widthPt - 80, height: 26))

// 3. Subtle rounded drop-target cards behind left/right icons (Finder icon positions: {180, 175} & {480, 175})
let iconCenterY = cgY(175)
for cx in [CGFloat(180), CGFloat(480)] {
  let cardRect = NSRect(x: cx - 70, y: iconCenterY - 76, width: 140, height: 148)
  let path = NSBezierPath(roundedRect: cardRect, xRadius: 20, yRadius: 20)
  NSColor.white.withAlphaComponent(0.75).setFill()
  path.fill()
  NSColor(calibratedRed: 0.84, green: 0.87, blue: 0.92, alpha: 0.85).setStroke()
  path.lineWidth = 1.0
  path.stroke()
}

// 4. Clean directional arrow between the two icon slots
let arrowY = iconCenterY + 2
let arrowStartX: CGFloat = 278
let arrowEndX: CGFloat = 382

let shaft = NSBezierPath()
shaft.move(to: NSPoint(x: arrowStartX, y: arrowY))
shaft.line(to: NSPoint(x: arrowEndX - 10, y: arrowY))
shaft.lineWidth = 3.2
shaft.lineCapStyle = .round
NSColor(calibratedRed: 0.22, green: 0.47, blue: 0.92, alpha: 0.88).setStroke()
shaft.stroke()

let head = NSBezierPath()
head.move(to: NSPoint(x: arrowEndX - 19, y: arrowY + 11))
head.line(to: NSPoint(x: arrowEndX, y: arrowY))
head.line(to: NSPoint(x: arrowEndX - 19, y: arrowY - 11))
head.lineWidth = 3.2
head.lineCapStyle = .round
head.lineJoinStyle = .round
NSColor(calibratedRed: 0.22, green: 0.47, blue: 0.92, alpha: 0.88).setStroke()
head.stroke()

// 5. Primary two-step quit-then-replace instruction
let mainHint = NSAttributedString(
  string: "① 先退出旧版应用（状态栏 → 退出 Gemini Shell Bridge）   ② 拖入 Applications 并选择「替换」",
  attributes: [
    .font: NSFont.systemFont(ofSize: 13.0, weight: .semibold),
    .foregroundColor: NSColor(calibratedWhite: 0.16, alpha: 1.0),
    .paragraphStyle: titleParagraph,
  ]
)
mainHint.draw(in: NSRect(x: 24, y: cgY(298), width: widthPt - 48, height: 22))

let subHint = NSAttributedString(
  string: "1. Quit the old app first  ·  2. Drag into Applications and choose \"Replace\"",
  attributes: [
    .font: NSFont.systemFont(ofSize: 11, weight: .regular),
    .foregroundColor: NSColor(calibratedWhite: 0.45, alpha: 1.0),
    .paragraphStyle: titleParagraph,
  ]
)
subHint.draw(in: NSRect(x: 24, y: cgY(320), width: widthPt - 48, height: 18))

// 6. Footer TCC permission reminder pill
let pillRect = NSRect(x: 56, y: cgY(368), width: widthPt - 112, height: 32)
let pillPath = NSBezierPath(roundedRect: pillRect, xRadius: 9, yRadius: 9)
NSColor(calibratedRed: 0.98, green: 0.94, blue: 0.86, alpha: 0.92).setFill()
pillPath.fill()
NSColor(calibratedRed: 0.91, green: 0.72, blue: 0.36, alpha: 0.55).setStroke()
pillPath.lineWidth = 0.8
pillPath.stroke()

let footerHint = NSAttributedString(
  string: "升级后若权限未生效，请在系统设置中先点「-」移除旧条目再重加",
  attributes: [
    .font: NSFont.systemFont(ofSize: 11.5, weight: .medium),
    .foregroundColor: NSColor(calibratedRed: 0.52, green: 0.31, blue: 0.05, alpha: 1.0),
    .paragraphStyle: titleParagraph,
  ]
)
footerHint.draw(in: NSRect(x: pillRect.minX + 10, y: pillRect.minY + 6, width: pillRect.width - 20, height: 18))

NSGraphicsContext.restoreGraphicsState()

guard let cgImg = rep.cgImage else {
  fputs("error: failed to create CGImage\n", stderr)
  exit(1)
}

let outURL = URL(fileURLWithPath: outputPath)
try? FileManager.default.createDirectory(
  at: outURL.deletingLastPathComponent(),
  withIntermediateDirectories: true
)

guard let dest = CGImageDestinationCreateWithURL(
  outURL as CFURL,
  UTType.png.identifier as CFString,
  1,
  nil
) else {
  fputs("error: failed to create PNG destination at \(outputPath)\n", stderr)
  exit(1)
}

let props: [CFString: Any] = [
  kCGImagePropertyDPIWidth: 72.0 * scale,
  kCGImagePropertyDPIHeight: 72.0 * scale,
]
CGImageDestinationAddImage(dest, cgImg, props as CFDictionary)
guard CGImageDestinationFinalize(dest) else {
  fputs("error: failed to write PNG at \(outputPath)\n", stderr)
  exit(1)
}
