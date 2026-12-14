//
//  TranscriptTextView.swift
//  Nimb
//
//  The live transcript as one text: it grows as people speak, and words can
//  be selected across lines, as in any document, to ask the model about them.
//  New words are added at the end, so a selection above them stays put.
//

import AppKit
import SwiftUI

struct TranscriptTextView: NSViewRepresentable {
    let segments: [CallSegment]
    let volatile: [CallSpeaker: String]
    var volatileTranslation: [CallSpeaker: String] = [:]
    /// The selected words, empty when there are none.
    @Binding var selection: String
    /// Asks for a hint on the selection.
    var onHint: () -> Void

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSTextView.scrollableTextView()
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        let text = scroll.documentView as! NSTextView
        text.isEditable = false
        text.isSelectable = true
        text.isRichText = true
        text.drawsBackground = false
        text.textContainerInset = NSSize(width: 8, height: 10)
        text.delegate = context.coordinator
        context.coordinator.textView = text
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        context.coordinator.parent = self
        guard let text = scroll.documentView as? NSTextView, let storage = text.textStorage else { return }
        let new = Self.render(segments: segments, volatile: volatile, volatileTranslation: volatileTranslation)
        guard !storage.isEqual(to: new) else { return }

        // Only what changed is replaced, from the start of its line on: what
        // is above, and a selection in it, stays as it is.
        let old = storage.string as NSString
        let fresh = new.string as NSString
        var common = 0
        let shortest = min(old.length, fresh.length)
        while common < shortest, old.character(at: common) == fresh.character(at: common) { common += 1 }
        let lineStart = common == 0 ? 0 : fresh.lineRange(for: NSRange(location: min(common, fresh.length) - 1, length: 0)).location
        let start = min(lineStart, old.length)

        let visible = scroll.contentView.documentVisibleRect
        let atBottom = visible.maxY >= text.bounds.height - 40
        let selected = text.selectedRange()

        storage.beginEditing()
        storage.replaceCharacters(in: NSRange(location: start, length: old.length - start),
                                  with: new.attributedSubstring(from: NSRange(location: start, length: fresh.length - start)))
        storage.endEditing()

        if selected.length > 0, NSMaxRange(selected) <= start {
            text.setSelectedRange(selected)
        }
        if atBottom, text.selectedRange().length == 0 {
            text.scrollToEndOfDocument(nil)
        }
    }

    // MARK: The text

    private static let body = NSFont.systemFont(ofSize: 13)
    private static let label = NSFont.systemFont(ofSize: 11, weight: .semibold)
    private static let small = NSFont.systemFont(ofSize: 12)

    private static let paragraph: NSParagraphStyle = {
        let style = NSMutableParagraphStyle()
        style.paragraphSpacing = 7
        style.lineSpacing = 1
        return style
    }()

    private static let translationParagraph: NSParagraphStyle = {
        let style = NSMutableParagraphStyle()
        style.paragraphSpacing = 9
        style.paragraphSpacingBefore = -4
        return style
    }()

    static func render(segments: [CallSegment], volatile: [CallSpeaker: String],
                       volatileTranslation: [CallSpeaker: String] = [:]) -> NSAttributedString {
        let result = NSMutableAttributedString()
        for segment in segments {
            line(segment.speaker, segment.text, isVolatile: false, into: result)
            translation(segment.translation, isVolatile: false, into: result)
        }
        for speaker in [CallSpeaker.them, .me] {
            if let text = volatile[speaker], !text.isEmpty {
                line(speaker, text, isVolatile: true, into: result)
                translation(volatileTranslation[speaker], isVolatile: true, into: result)
            }
        }
        return result
    }

    private static func translation(_ text: String?, isVolatile: Bool, into result: NSMutableAttributedString) {
        guard let text, !text.isEmpty else { return }
        result.append(NSAttributedString(string: text + "\n", attributes: [
            .font: small,
            .foregroundColor: isVolatile ? NSColor.systemBlue.withAlphaComponent(0.6) : NSColor.systemBlue,
            .paragraphStyle: translationParagraph,
        ]))
    }

    private static func line(_ speaker: CallSpeaker, _ text: String, isVolatile: Bool, into result: NSMutableAttributedString) {
        let name = speaker == .me ? String(localized: "Me") : String(localized: "Them")
        result.append(NSAttributedString(string: name + ": ", attributes: [
            .font: label,
            .foregroundColor: speaker == .me ? NSColor.controlAccentColor : NSColor.systemOrange,
            .paragraphStyle: paragraph,
        ]))
        result.append(NSAttributedString(string: text + "\n", attributes: [
            .font: body,
            .foregroundColor: isVolatile ? NSColor.secondaryLabelColor : NSColor.labelColor,
            .paragraphStyle: paragraph,
        ]))
    }

    // MARK: Selection

    @MainActor
    final class Coordinator: NSObject, NSTextViewDelegate {
        var parent: TranscriptTextView?
        weak var textView: NSTextView?

        func textViewDidChangeSelection(_ notification: Notification) {
            guard let text = notification.object as? NSTextView else { return }
            let range = text.selectedRange()
            let selected = range.length > 0 ? (text.string as NSString).substring(with: range) : ""
            let trimmed = selected.trimmingCharacters(in: .whitespacesAndNewlines)
            // Not while SwiftUI is updating the view.
            DispatchQueue.main.async { [weak self] in
                if self?.parent?.selection != trimmed { self?.parent?.selection = trimmed }
            }
        }

        func textView(_ view: NSTextView, menu: NSMenu, for event: NSEvent, at charIndex: Int) -> NSMenu? {
            guard view.selectedRange().length > 0 else { return menu }
            let item = NSMenuItem(title: String(localized: "Hint for Selection"), action: #selector(hint), keyEquivalent: "")
            item.target = self
            item.image = NSImage(systemSymbolName: "sparkles", accessibilityDescription: nil)
            menu.insertItem(item, at: 0)
            menu.insertItem(.separator(), at: 1)
            return menu
        }

        @objc private func hint() { parent?.onHint() }
    }
}
