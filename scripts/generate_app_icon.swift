#!/usr/bin/env swift

import AppKit
import CoreGraphics

let side = 1024
let colorSpace = CGColorSpaceCreateDeviceRGB()
guard let context = CGContext(
    data: nil,
    width: side,
    height: side,
    bitsPerComponent: 8,
    bytesPerRow: side * 4,
    space: colorSpace,
    bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
) else {
    fatalError("Unable to create drawing context")
}

let background = CGColor(red: 0.13, green: 0.13, blue: 0.12, alpha: 1)
let cream = CGColor(red: 0.95, green: 0.93, blue: 0.88, alpha: 1)
let clay = CGColor(red: 0.85, green: 0.42, blue: 0.29, alpha: 1)

context.setFillColor(background)
context.fill(CGRect(x: 0, y: 0, width: side, height: side))
context.setLineWidth(72)
context.setLineCap(.round)
context.setLineJoin(.round)

func drawConnection(from start: CGPoint, through control: CGPoint, to end: CGPoint, color: CGColor) {
    context.beginPath()
    context.move(to: start)
    context.addCurve(to: end, control1: control, control2: control)
    context.setStrokeColor(color)
    context.strokePath()
}

let junction = CGPoint(x: 535, y: 512)
drawConnection(
    from: CGPoint(x: 275, y: 700),
    through: CGPoint(x: 430, y: 512),
    to: junction,
    color: cream
)
drawConnection(
    from: CGPoint(x: 275, y: 324),
    through: CGPoint(x: 430, y: 512),
    to: junction,
    color: cream
)
drawConnection(
    from: junction,
    through: CGPoint(x: 650, y: 512),
    to: CGPoint(x: 765, y: 512),
    color: clay
)

func drawNode(center: CGPoint, radius: CGFloat, fill: CGColor) {
    context.setFillColor(fill)
    context.fillEllipse(in: CGRect(
        x: center.x - radius,
        y: center.y - radius,
        width: radius * 2,
        height: radius * 2
    ))
}

drawNode(center: CGPoint(x: 275, y: 700), radius: 70, fill: cream)
drawNode(center: CGPoint(x: 275, y: 324), radius: 70, fill: cream)
drawNode(center: CGPoint(x: 765, y: 512), radius: 88, fill: clay)
drawNode(center: CGPoint(x: 765, y: 512), radius: 32, fill: background)

guard let cgImage = context.makeImage() else {
    fatalError("Unable to render app icon")
}
let bitmap = NSBitmapImageRep(cgImage: cgImage)
bitmap.size = NSSize(width: side, height: side)
guard let png = bitmap.representation(using: .png, properties: [:]) else {
    fatalError("Unable to encode app icon")
}

let output = CommandLine.arguments.dropFirst().first ?? "AppIcon.png"
try png.write(to: URL(fileURLWithPath: output), options: .atomic)
