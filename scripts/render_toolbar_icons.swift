#!/usr/bin/env swift

import AppKit

// Run from the repository root: swift scripts/render_toolbar_icons.swift
// Draws Safari's toolbar icon for Safari+: the app icon's pulsar, a star with
// two beams, as one opaque shape (the field lines are too fine at 19 points).
// Safari tints toolbar icons by their alpha mask, so a gap cut around the star
// keeps it apart from the beams, and the disabled variant cuts a gap around a
// diagonal slash.
let directory = URL(fileURLWithPath: "SafariPlus Extension/Resources/assets/images", isDirectory: true)
let sizes = [16, 19, 32, 38, 48, 64, 96, 128, 256, 512]
let canvas: CGFloat = 1024

func beams(_ context: CGContext) {
    context.saveGState()
    context.translateBy(x: 512, y: 512)
    context.rotate(by: -28 * .pi / 180) // y points up here: the same tilt as the app icon
    for direction: CGFloat in [1, -1] {
        context.move(to: .zero)
        context.addLine(to: CGPoint(x: -80, y: direction * 500))
        context.addLine(to: CGPoint(x: 80, y: direction * 500))
        context.closePath()
    }
    context.fillPath()
    context.restoreGState()
}

func draw(disabled: Bool) -> CGImage {
    let context = CGContext(data: nil, width: Int(canvas), height: Int(canvas), bitsPerComponent: 8, bytesPerRow: 0,
                            space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    context.setFillColor(.black)
    context.setStrokeColor(.black)
    beams(context)
    // A gap around the star, then the star.
    context.setBlendMode(.clear)
    context.fillEllipse(in: CGRect(x: 512 - 225, y: 512 - 225, width: 450, height: 450))
    context.setBlendMode(.normal)
    context.fillEllipse(in: CGRect(x: 512 - 170, y: 512 - 170, width: 340, height: 340))
    if disabled {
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
    let inset: CGFloat = 40 // the beams reach about 40...984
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
