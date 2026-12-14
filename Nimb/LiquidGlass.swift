//
//  LiquidGlass.swift
//  Nimb
//
//  Liquid Glass behind Nimb's own windows. NSGlassEffectView follows the
//  Liquid Glass look chosen in System Settings › Appearance (clear or tinted).
//

import AppKit
import SwiftUI

/// An AppKit panel's content on Liquid Glass.
final class LiquidGlassController: NSViewController {
    private let content: NSViewController

    init(content: NSViewController) {
        self.content = content
        super.init(nibName: nil, bundle: nil)
        addChild(content)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func loadView() {
        let glass = NSGlassEffectView()
        glass.cornerRadius = 16
        content.view.translatesAutoresizingMaskIntoConstraints = true
        content.view.autoresizingMask = [.width, .height]
        glass.contentView = content.view
        view = glass
    }

    override func viewWillAppear() {
        super.viewWillAppear()
        guard let window = view.window else { return }
        window.isOpaque = false
        window.backgroundColor = .clear
    }
}

/// Liquid Glass behind a SwiftUI window's content, title bar included.
struct GlassWindowBackground: NSViewRepresentable {
    func makeNSView(context: Context) -> GlassBackgroundView {
        GlassBackgroundView()
    }

    func updateNSView(_ view: GlassBackgroundView, context: Context) {}

    final class GlassBackgroundView: NSGlassEffectView {
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            guard let window else { return }
            window.isOpaque = false
            window.backgroundColor = .clear
            window.titlebarAppearsTransparent = true
            window.styleMask.insert(.fullSizeContentView)
            cornerRadius = 16
        }
    }
}

extension View {
    /// Puts the window on Liquid Glass.
    func liquidGlassWindow() -> some View {
        background(GlassWindowBackground().ignoresSafeArea())
    }
}
