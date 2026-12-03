import AppKit
import SwiftUI

// MARK: - Native Code/YAML Editor (Monospace, Smart Quotes/Dashes Disabled)

final class CodeEditorTextView: NSTextView {
    var onEscape: (() -> Void)?
    var onMarkedTextCommitted: (() -> Void)?
    private var editorUndoManager: UndoManager?

    override var undoManager: UndoManager? {
        guard allowsUndo else { return nil }
        if let existing = editorUndoManager { return existing }
        let created = UndoManager()
        editorUndoManager = created
        return created
    }

    func clearUndoHistory() {
        guard let um = editorUndoManager else { return }
        while um.groupingLevel > 0 { um.endUndoGrouping() }
        um.removeAllActions()
    }

    fileprivate func tearDownUndoManager() {
        clearUndoHistory()
        if let um = editorUndoManager {
            RunLoop.current.cancelPerformSelectors(withTarget: um)
        }
        editorUndoManager = nil
    }

    override func unmarkText() {
        let wasMarked = hasMarkedText()
        super.unmarkText()
        if wasMarked && !hasMarkedText() {
            onMarkedTextCommitted?()
        }
    }

    override func cancelOperation(_ sender: Any?) {
        guard !hasMarkedText() else { return }
        if let onEscape {
            onEscape()
        } else {
            window?.makeFirstResponder(nil)
        }
    }

    override func complete(_ sender: Any?) {
        // Suppress macOS English dictionary completion popup on Esc/F5 inside YAML/PAC code editors.
    }
}

@MainActor
struct NativeYAMLEditor: NSViewRepresentable {
    static let editorFont = NSFont.monospacedSystemFont(ofSize: 12, weight: .regular)
    private static let incrementalLineHighlightThreshold = 32_768

    @Binding var text: String
    @Environment(\.isEnabled) private var isEnabled
    var syntax: SyntaxLanguage = .yaml
    var readOnly: Bool = false
    var drawsBackground: Bool = true
    var onEscape: (() -> Void)? = nil
    private var isEditable: Bool { isEnabled && !readOnly }

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    @discardableResult
    static func applyProgrammaticText(
        _ newText: String,
        to textView: NSTextView,
        syntax: SyntaxLanguage = .yaml
    ) -> NSRange {
        let nsText = newText as NSString
        let maxLen = nsText.length
        let clamped = textView.selectedRanges.map { value -> NSValue in
            let r = value.rangeValue
            var loc = min(max(0, r.location), maxLen)
            if loc < maxLen {
                loc = nsText.rangeOfComposedCharacterSequence(at: loc).location
            }
            var end = min(max(loc, loc + max(0, r.length)), maxLen)
            if end < maxLen && end > loc {
                let seq = nsText.rangeOfComposedCharacterSequence(at: end)
                if seq.location < end { end = seq.location }
            }
            return NSValue(range: NSRange(location: loc, length: end - loc))
        }
        clearUndo(on: textView)
        let font = textView.font ?? Self.editorFont
        textView.font = font
        textView.textColor = SyntaxPalette.plain
        textView.typingAttributes = [.font: font, .foregroundColor: SyntaxPalette.plain]
        textView.string = newText
        let covered = SyntaxHighlighter.apply(to: textView, language: syntax)
        clearUndo(on: textView)
        if !textView.isEditable {
            textView.selectedRanges = [NSValue(range: NSRange(location: 0, length: 0))]
            if let clipView = textView.enclosingScrollView?.contentView, clipView.bounds.origin != .zero {
                clipView.scroll(to: .zero)
                textView.enclosingScrollView?.reflectScrolledClipView(clipView)
            }
        } else {
            textView.selectedRanges =
                clamped.isEmpty ? [NSValue(range: NSRange(location: 0, length: 0))] : clamped
        }
        return covered
    }

    private static func clearUndo(on textView: NSTextView) {
        if let editor = textView as? CodeEditorTextView {
            editor.clearUndoHistory()
        } else {
            textView.undoManager?.removeAllActions()
        }
    }

    func makeNSView(context: Context) -> NSScrollView {
        let scrollView = NSScrollView()
        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = false
        scrollView.autohidesScrollers = true
        scrollView.drawsBackground = false

        // Initialize directly with AppKit's native TextKit 1 network (`usingTextLayoutManager: false`)
        // with contiguous layout (`allowsNonContiguousLayout = false`) so word-wrapped YAML/rule lines
        // have exact, non-drifting vertical coordinates throughout scrolling.
        let textView = CodeEditorTextView(usingTextLayoutManager: false)
        textView.layoutManager?.allowsNonContiguousLayout = false
        textView.isEditable = isEditable
        textView.isSelectable = true
        textView.isRichText = false
        textView.allowsUndo = isEditable
        textView.isAutomaticQuoteSubstitutionEnabled = false
        textView.isAutomaticDashSubstitutionEnabled = false
        textView.isAutomaticTextReplacementEnabled = false
        textView.isAutomaticSpellingCorrectionEnabled = false
        textView.isContinuousSpellCheckingEnabled = false
        textView.isAutomaticTextCompletionEnabled = false
        textView.writingToolsBehavior = .none
        textView.contentType = .inertConfigurationInput
        textView.font = Self.editorFont
        textView.textColor = SyntaxPalette.plain
        textView.typingAttributes = [.font: Self.editorFont, .foregroundColor: SyntaxPalette.plain]
        textView.backgroundColor = drawsBackground ? .textBackgroundColor : .clear
        textView.drawsBackground = drawsBackground
        textView.textContainerInset = NSSize(width: drawsBackground ? 8 : 6, height: 8)
        textView.isHorizontallyResizable = false
        textView.isVerticallyResizable = true
        textView.autoresizingMask = [.width]
        textView.textContainer?.widthTracksTextView = true
        textView.onEscape = onEscape
        textView.onMarkedTextCommitted = { [weak coordinator = context.coordinator, weak textView] in
            guard let coordinator, let textView, textView.isEditable else { return }
            let committed = textView.string
            if coordinator.lastSyncedText != committed {
                coordinator.lastSyncedText = committed
                coordinator.parent.text = committed
            }
            coordinator.coveredHighlightRange = SyntaxHighlighter.apply(
                to: textView, language: coordinator.parent.syntax)
        }
        textView.delegate = context.coordinator
        scrollView.documentView = textView

        textView.string = text
        let initialCovered = SyntaxHighlighter.apply(to: textView, language: syntax)
        textView.clearUndoHistory()
        context.coordinator.lastSyncedText = text
        context.coordinator.lastSyntax = syntax
        context.coordinator.coveredHighlightRange = initialCovered

        scrollView.contentView.postsBoundsChangedNotifications = true
        context.coordinator.observeScrollBounds(of: scrollView.contentView, textView: textView)
        return scrollView
    }

    func updateNSView(_ scrollView: NSScrollView, context: Context) {
        context.coordinator.parent = self
        guard let textView = scrollView.documentView as? CodeEditorTextView else { return }
        textView.isEditable = isEditable
        textView.allowsUndo = isEditable
        textView.drawsBackground = drawsBackground
        textView.backgroundColor = drawsBackground ? .textBackgroundColor : .clear
        textView.onEscape = onEscape
        if text != context.coordinator.lastSyncedText {
            guard !textView.hasMarkedText() else { return }
            context.coordinator.coveredHighlightRange = Self.applyProgrammaticText(
                text, to: textView, syntax: syntax)
            context.coordinator.lastSyncedText = text
            context.coordinator.lastSyntax = syntax
        } else if syntax != context.coordinator.lastSyntax {
            if !textView.hasMarkedText() {
                context.coordinator.coveredHighlightRange = SyntaxHighlighter.apply(
                    to: textView, language: syntax)
            }
            context.coordinator.lastSyntax = syntax
        }
    }

    static func dismantleNSView(_ scrollView: NSScrollView, coordinator: Coordinator) {
        coordinator.cancelScheduledHighlight()
        coordinator.removeScrollObserver()
        if let textView = scrollView.documentView as? CodeEditorTextView {
            if textView.window?.firstResponder === textView {
                textView.window?.makeFirstResponder(nil)
            }
            textView.delegate = nil
            textView.onEscape = nil
            textView.onMarkedTextCommitted = nil
            textView.tearDownUndoManager()
            textView.string = ""
        }
        scrollView.documentView = nil
    }

    @MainActor
    final class Coordinator: NSObject, NSTextViewDelegate {
        var parent: NativeYAMLEditor
        var lastSyncedText: String
        var lastSyntax: SyntaxLanguage
        var coveredHighlightRange = NSRange(location: 0, length: 0)
        private var pendingEditedRange: NSRange?
        private var scheduledHighlight: DispatchWorkItem?
        private var lastViewportHighlightAt: ContinuousClock.Instant?
        private var scrollObserver: NSObjectProtocol?

        init(_ parent: NativeYAMLEditor) {
            self.parent = parent
            self.lastSyncedText = parent.text
            self.lastSyntax = parent.syntax
        }

        private func isCurrentViewportCovered(in tv: CodeEditorTextView, totalLength: Int) -> Bool {
            guard coveredHighlightRange.length > 0 else { return false }
            if coveredHighlightRange.location == 0 && coveredHighlightRange.length >= totalLength {
                return true
            }
            let needed = SyntaxHighlighter.visibleParagraphRange(
                for: tv,
                nsString: (tv.textStorage?.string ?? "") as NSString,
                totalLength: totalLength,
                verticalPad: 200)
            return NSLocationInRange(needed.location, coveredHighlightRange)
                && NSMaxRange(needed) <= NSMaxRange(coveredHighlightRange)
        }

        private func scheduleHighlight(on tv: NSTextView, delayMs: Int = 0) {
            scheduledHighlight?.cancel()
            let syntax = parent.syntax
            let work = DispatchWorkItem { [weak self, weak tv] in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.scheduledHighlight = nil
                    self.lastViewportHighlightAt = .now
                    guard let tv, !tv.hasMarkedText() else { return }
                    self.coveredHighlightRange = SyntaxHighlighter.apply(to: tv, language: syntax)
                }
            }
            scheduledHighlight = work
            if delayMs > 0 {
                DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(delayMs), execute: work)
            } else {
                DispatchQueue.main.async(execute: work)
            }
        }

        func observeScrollBounds(of clipView: NSClipView, textView: CodeEditorTextView) {
            removeScrollObserver()
            scrollObserver = NotificationCenter.default.addObserver(
                forName: NSView.boundsDidChangeNotification,
                object: clipView,
                queue: .main
            ) { [weak self, weak textView] _ in
                MainActor.assumeIsolated {
                    guard let self, let tv = textView,
                        let storage = tv.textStorage,
                        storage.length > SyntaxHighlighter.viewportHighlightThreshold,
                        !tv.hasMarkedText(),
                        !self.isCurrentViewportCovered(in: tv, totalLength: storage.length)
                    else { return }
                    let now = ContinuousClock.now
                    if self.lastViewportHighlightAt == nil
                        || self.lastViewportHighlightAt!.duration(to: now) >= .milliseconds(48)
                    {
                        self.scheduledHighlight?.cancel()
                        self.scheduledHighlight = nil
                        self.lastViewportHighlightAt = now
                        self.coveredHighlightRange = SyntaxHighlighter.apply(
                            to: tv, language: self.parent.syntax)
                    } else if self.scheduledHighlight == nil {
                        self.scheduleHighlight(on: tv, delayMs: 48)
                    }
                }
            }
        }

        func removeScrollObserver() {
            if let scrollObserver {
                NotificationCenter.default.removeObserver(scrollObserver)
                self.scrollObserver = nil
            }
        }

        func cancelScheduledHighlight() {
            scheduledHighlight?.cancel()
            scheduledHighlight = nil
        }

        func textView(
            _ textView: NSTextView,
            shouldChangeTextIn affectedCharRange: NSRange,
            replacementString: String?
        ) -> Bool {
            pendingEditedRange = replacementString.map {
                NSRange(location: affectedCharRange.location, length: ($0 as NSString).length)
            }
            return true
        }

        func textDidChange(_ notification: Notification) {
            guard let tv = notification.object as? NSTextView, tv.isEditable else { return }
            let editedRange = pendingEditedRange
            pendingEditedRange = nil
            guard !tv.hasMarkedText() else { return }
            let updated = tv.string
            lastSyncedText = updated
            parent.text = updated
            if (updated as NSString).length > NativeYAMLEditor.incrementalLineHighlightThreshold,
                parent.syntax == .yaml || parent.syntax == .ruleSet
            {
                cancelScheduledHighlight()
                SyntaxHighlighter.apply(
                    to: tv,
                    language: parent.syntax,
                    editedParagraphOnly: editedRange ?? tv.selectedRange())
            } else {
                scheduleHighlight(on: tv)
            }
        }
    }
}
