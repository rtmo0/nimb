#!/usr/bin/env swift

import AppKit

// Run from the repository root: swift scripts/render_toolbar_icons.swift
// Draws Safari's toolbar icon for Safari+: the app icon's planet with its
// orbit, as one opaque shape (the needle is too fine at 19 points). Safari tints toolbar icons
// by their alpha mask, so the details are cut out of the planet, and the
// disabled variant cuts a gap around a diagonal slash.
let directory = URL(fileURLWithPath: "SafariPlus Extension/Resources/assets/images", isDirectory: true)
let sizes = [16, 19, 32, 38, 48, 64, 96, 128, 256, 512]
let canvas: CGFloat = 1024

func ring(_ context: CGContext, width: CGFloat, front: Bool?) {
    context.saveGState()
    context.translateBy(x: 512, y: 512)
    context.rotate(by: 22 * .pi / 180) // y points up here: the same tilt as the app icon
    let path = CGMutablePath()
    let rx: CGFloat = 470, ry: CGFloat = 140
    switch front {
    case .some(true): // the lower half, in front of the planet
        path.addEllipse(in: CGRect(x: -rx, y: -ry, width: 2 * rx, height: 2 * ry))
        context.addRect(CGRect(x: -600, y: -600, width: 1200, height: 600))
        context.clip()
    case .some(false):
        path.addEllipse(in: CGRect(x: -rx, y: -ry, width: 2 * rx, height: 2 * ry))
        context.addRect(CGRect(x: -600, y: 0, width: 1200, height: 600))
        context.clip()
    case .none:
        path.addEllipse(in: CGRect(x: -rx, y: -ry, width: 2 * rx, height: 2 * ry))
    }
    context.addPath(path)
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
    // Planet.
    context.fillEllipse(in: CGRect(x: 512 - 300, y: 512 - 300, width: 600, height: 600))
    // Cut a gap for the ring out of it.
    context.setBlendMode(.clear)
    ring(context, width: 120, front: true)
    context.setBlendMode(.normal)
    // The ring itself: the back half shows only outside the planet.
    ring(context, width: 54, front: nil)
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
    let inset: CGFloat = 40 // the ring reaches 82...942 at its widest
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
