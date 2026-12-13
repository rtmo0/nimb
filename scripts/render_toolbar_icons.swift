#!/usr/bin/env swift

import AppKit

// Run from the repository root: swift scripts/render_toolbar_icons.swift
// Draws Safari's toolbar icon for Safari+: the app icon's pulsing sun halo, a
// disc with two rings that fade outward. Safari tints toolbar icons by their
// alpha mask, so the fade is in the alpha, and the disabled variant cuts a gap
// around a diagonal slash.
let directory = URL(fileURLWithPath: "SafariPlus Extension/Resources/assets/images", isDirectory: true)
let sizes = [16, 19, 32, 38, 48, 64, 96, 128, 256, 512]
let canvas: CGFloat = 1024

func ring(_ context: CGContext, radius: CGFloat, width: CGFloat, alpha: CGFloat) {
    context.setStrokeColor(CGColor(gray: 0, alpha: alpha))
    context.setLineWidth(width)
    context.strokeEllipse(in: CGRect(x: 512 - radius, y: 512 - radius, width: 2 * radius, height: 2 * radius))
}

func draw(disabled: Bool) -> CGImage {
    let context = CGContext(data: nil, width: Int(canvas), height: Int(canvas), bitsPerComponent: 8, bytesPerRow: 0,
                            space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    context.setFillColor(.black)
    context.fillEllipse(in: CGRect(x: 512 - 200, y: 512 - 200, width: 400, height: 400))
    ring(context, radius: 316, width: 72, alpha: 0.85)
    ring(context, radius: 440, width: 56, alpha: 0.5)
    if disabled {
        context.setStrokeColor(.black)
        context.setBlendMode(.clear)
        context.setLineCap(.round)
        context.setLineWidth(170)
        context.move(to: CGPoint(x: 150, y: 874)); context.addLine(to: CGPoint(x: 874, y: 150)); context.strokePath()
        context.setBlendMode(.normal)
        context.setLineWidth(70)
        context.move(to: CGPoint(x: 150, y: 874)); context.addLine(to: CGPoint(x: 874, y: 150)); context.strokePath()
    }
    return context.makeImage()!
}

// Mac Safari crops a toolbar icon to its opaque bounds, so the shape fills the square.
func write(_ image: CGImage, size: Int, name: String) throws {
    let context = CGContext(data: nil, width: size, height: size, bitsPerComponent: 8, bytesPerRow: 0,
                            space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    context.interpolationQuality = .high
    let inset: CGFloat = 44 // the outer ring reaches 44...980
    context.draw(image, in: CGRect(x: -CGFloat(size) * inset / (canvas - 2 * inset),
                                   y: -CGFloat(size) * inset / (canvas - 2 * inset),
                                   width: CGFloat(size) * canvas / (canvas - 2 * inset),
                                   height: CGFloat(size) * canvas / (canvas - 2 * inset)))
    guard let output = context.makeImage(),
          let png = NSBitmapImageRep(cgImage: output).representation(using: .png, properties: [:]) else {
        fatalError("Cannot encode \(name)")
    }
    try png.write(to: directory.appendingPathComponent(name))
}

let enabled = draw(disabled: false)
let disabled = draw(disabled: true)
for size in sizes {
    try write(enabled, size: size, name: "icon-\(size).png")
    if size != 64 { try write(disabled, size: size, name: "icon-disabled-\(size).png") }
}
print("Wrote toolbar icons to \(directory.path)")
