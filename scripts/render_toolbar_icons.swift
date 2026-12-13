#!/usr/bin/env swift

import AppKit

// Run from the repository root: swift scripts/render_toolbar_icons.swift
// Draws Safari's toolbar icon for Nimb: the app icon's planet inside its tilted
// halo, as one opaque shape. Safari tints toolbar icons by their alpha mask, so
// a gap is cut out of the planet where the halo passes in front of it, and the
// disabled variant cuts a gap around a diagonal slash.
let directory = URL(fileURLWithPath: "Nimb Extension/Resources/assets/images", isDirectory: true)
let sizes = [16, 19, 32, 38, 48, 64, 96, 128, 256, 512]
let canvas: CGFloat = 1024

/// The halo: an ellipse tilted like the app icon's. `front` keeps only its
/// lower half (in front of the planet), `false` the upper half, nil all of it.
func halo(_ context: CGContext, width: CGFloat, front: Bool?) {
    context.saveGState()
    context.translateBy(x: 512, y: 512)
    context.rotate(by: 16 * .pi / 180) // y points up here: the same tilt as the app icon
    if let front {
        context.addRect(CGRect(x: -600, y: front ? -600 : 0, width: 1200, height: 600))
        context.clip()
    }
    context.addEllipse(in: CGRect(x: -440, y: -140, width: 880, height: 280))
    context.setLineWidth(width)
    context.setLineCap(.round)
    context.strokePath()
    context.restoreGState()
}

func draw(disabled: Bool) -> CGImage {
    let context = CGContext(data: nil, width: Int(canvas), height: Int(canvas), bitsPerComponent: 8, bytesPerRow: 0,
                            space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    context.setFillColor(.black)
    context.setStrokeColor(.black)
    context.fillEllipse(in: CGRect(x: 512 - 280, y: 512 - 280, width: 560, height: 560))
    context.setBlendMode(.clear)
    halo(context, width: 150, front: true)
    context.setBlendMode(.normal)
    halo(context, width: 64, front: nil)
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
    let inset: CGFloat = 40 // the halo reaches about 40...984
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
