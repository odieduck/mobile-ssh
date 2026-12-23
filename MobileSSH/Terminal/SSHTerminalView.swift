import SwiftTerm
import UIKit

// MARK: - SSHTerminalView

/// TerminalView subclass with two targeted display fixes:
///
/// 1. **Buffer-switch overlay** (vim/tmux): SwiftTerm's default `bufferActivated()` updates
///    the UIScrollView geometry but never invalidates the display, so old pixels from the
///    previous buffer bleed through until an unrelated redraw. Overriding `bufferActivated`
///    and calling `setNeedsDisplay(bounds)` guarantees a clean repaint on every buffer switch.
///
/// 2. **Backspace/in-place edit display**: `draw()` and `feed()` are not `open` in SwiftTerm
///    and cannot be overridden from outside the module. Instead, callers use `feedBytes(_:)`
///    which feeds data and immediately marks the viewport dirty via `setNeedsDisplay(bounds)`.
///    `bounds.origin == contentOffset` on a UIScrollView, so the dirty rect carries the correct
///    scroll offset into SwiftTerm's `drawTerminalContents`, ensuring
///    `firstRow = Int(dirtyRect.minY / cellHeight)` indexes the actual visible rows.
final class SSHTerminalView: TerminalView {

    // MARK: - Prevent TerminalView from stealing first responder
    //
    // SwiftTerm's TerminalView becomes first responder on tap/long-press, which
    // shows its built-in TerminalAccessory keyboard alongside our custom
    // KeyboardToolbar. By blocking first-responder here, we keep focus on
    // TerminalKeyboardProxy so only our toolbar appears.

    override var canBecomeFirstResponder: Bool { false }

    // MARK: - Paste
    //
    // The long-press menu's Paste is the system paste command, which lands here.
    // Reading the pasteboard only inside this action (not when the menu opens) keeps
    // iOS from showing its "Allow Paste" prompt for text copied in another app.

    var onPaste: ((String) -> Void)?

    override func paste(_ sender: Any?) {
        guard let text = UIPasteboard.general.string, !text.isEmpty else { return }
        onPaste?(text)
    }

    // MARK: - Buffer switch fix

    override func bufferActivated(source: Terminal) {
        super.bufferActivated(source: source)
        setNeedsDisplay(bounds)
    }

    // MARK: - Feed

    /// Feed a coalesced batch of bytes to the terminal.
    ///
    /// Do NOT call setNeedsDisplay here. SwiftTerm's internal queuePendingDisplay()
    /// schedules the draw after all model state (contentSize, contentOffset, cell data)
    /// is fully updated. Calling setNeedsDisplay(bounds) prematurely — with a stale
    /// contentOffset captured mid-scroll — queues a draw at the wrong position and
    /// causes new output to visually overlap old output during long streaming writes.
    ///
    /// Callers are expected to coalesce multiple chunks into one feedBytes call per
    /// run-loop turn (see TerminalViewController.flushFeed) so SwiftTerm sees a single
    /// consistent state update rather than dozens of incremental ones.
    func feedBytes(_ bytes: ArraySlice<UInt8>) {
        feed(byteArray: bytes)
    }
}

// MARK: - TerminalKeyboardProxy

/// A tiny invisible view that becomes first responder instead of TerminalView.
///
/// SwiftTerm's UITextInput implementation accumulates typed characters in an internal
/// `textInputStorage` buffer. When that buffer empties, iOS's input system sees
/// `hasText == false` and may stop delivering `deleteBackward()` calls — making
/// repeated backspace presses silently fail.
///
/// By making this lightweight view the keyboard owner we bypass that machinery
/// entirely. Every keystroke (including backspace) is forwarded directly to the SSH
/// channel with no local buffering. The TerminalView is kept purely as a display
/// surface.
///
/// The proxy is a full UITextInput, not just a UIKeyInput, because input methods
/// that compose (Chinese Pinyin, Japanese, …) need somewhere to keep their marked
/// text. Given a bare UIKeyInput view, iOS 26 drops their letter keys silently:
/// nothing is inserted and no candidate bar appears. The only text the proxy ever
/// holds is that in-progress composition; it is sent once the IME commits it.
final class TerminalKeyboardProxy: UIView, UITextInput {

    // MARK: - Callbacks

    /// Called with the raw text for every printable key (Enter included).
    var onText: ((String) -> Void)?

    /// Called on every backspace press.
    var onBackspace: (() -> Void)?

    /// Called with a fully encoded sequence from a hardware-keyboard chord (Ctrl+C, …).
    /// Unlike `onText`, the receiver must send it as-is.
    var onRawInput: ((String) -> Void)?

    /// Called with the clipboard text for Cmd+V / the system Paste action.
    var onPaste: ((String) -> Void)?

    /// Returns true when the terminal is in Application Cursor Keys mode (DECCKM).
    /// Used by pressesBegan to send SS3 vs CSI arrow sequences.
    var applicationCursorKeys: (() -> Bool)?

    /// Called whenever the IME's in-progress composition changes ("" when it ends),
    /// so the owner can show it at the cursor.
    var onMarkedTextChange: ((String) -> Void)?

    /// Returns true while composing makes no sense (a sticky Ctrl/Alt is armed), so
    /// letters from an IME keyboard are sent as typed instead of being held.
    var sendsCompositionImmediately: (() -> Bool)?

    /// Where the composition is drawn, in this view's coordinates. Lets the system
    /// place IME UI that follows the insertion point.
    var compositionRect: (() -> CGRect)?

    // MARK: - UIKeyInput

    /// Always true — we never want iOS to disable the delete key.
    var hasText: Bool { true }

    func insertText(_ text: String) {
        // A committed candidate replaces whatever was being composed.
        setComposition("")
        if text == "\n" {
            // iOS sends "\n" for Return; SSH expects CR (0x0D).
            onText?("\r")
        } else {
            onText?(text)
        }
    }

    func deleteBackward() {
        if markedText.isEmpty {
            onBackspace?()
        } else {
            // Normally the IME shortens its own composition through setMarkedText.
            setComposition(String(markedText.dropLast()))
        }
    }

    // MARK: - Composition (IME marked text)

    /// What the input method is still composing, e.g. Pinyin letters before a
    /// candidate is picked. This is the proxy's whole "document".
    private(set) var markedText = ""
    private var selection = NSRange(location: 0, length: 0)

    private var documentLength: Int { (markedText as NSString).length }

    private func setComposition(_ text: String, selection newSelection: NSRange? = nil) {
        let changed = text != markedText
        markedText = text
        let length = documentLength
        if let newSelection, newSelection.location != NSNotFound {
            let start = min(max(newSelection.location, 0), length)
            selection = NSRange(location: start, length: min(max(newSelection.length, 0), length - start))
        } else {
            selection = NSRange(location: length, length: 0)
        }
        if changed { onMarkedTextChange?(text) }
    }

    /// Throws away an in-progress composition (the session ended, a control key was
    /// sent, …) and tells the input method so its candidate bar closes too.
    func discardComposition() {
        guard !markedText.isEmpty else { return }
        inputDelegate?.textWillChange(self)
        setComposition("")
        inputDelegate?.textDidChange(self)
    }

    /// Sends an in-progress composition as typed, e.g. the Pinyin letters "ls" when a
    /// toolbar key (Tab, Ctrl, …) is pressed before a candidate was picked.
    func commitComposition() {
        guard !markedText.isEmpty else { return }
        inputDelegate?.textWillChange(self)
        unmarkText()
        inputDelegate?.textDidChange(self)
    }

    func setMarkedText(_ markedText: String?, selectedRange: NSRange) {
        setComposition(markedText ?? "", selection: selectedRange)
        // Ctrl/Alt + letter is a chord, not the start of a word: send it right away
        // (once the IME has finished this call).
        if !self.markedText.isEmpty, sendsCompositionImmediately?() == true {
            DispatchQueue.main.async { [weak self] in self?.commitComposition() }
        }
    }

    func unmarkText() {
        // The composition was accepted as typed (keyboard switched or dismissed).
        // Pinyin shows syllable breaks as U+2006 ("ni hao"); those were never typed.
        guard !markedText.isEmpty else { return }
        let text = markedText.replacingOccurrences(of: "\u{2006}", with: "")
        setComposition("")
        if !text.isEmpty { onText?(text) }
    }

    var markedTextRange: UITextRange? {
        markedText.isEmpty ? nil : TextRange(NSRange(location: 0, length: documentLength))
    }

    var markedTextStyle: [NSAttributedString.Key: Any]?

    var selectedTextRange: UITextRange? {
        get { TextRange(selection) }
        set {
            guard let range = (newValue as? TextRange)?.range,
                  range.location + range.length <= documentLength else { return }
            selection = range
        }
    }

    // MARK: - UITextInput document
    //
    // The document is only ever the composition, so these stay trivial. Positions
    // are UTF-16 offsets into `markedText`.

    private final class TextPosition: UITextPosition {
        let offset: Int
        init(_ offset: Int) { self.offset = offset }
    }

    private final class TextRange: UITextRange {
        let range: NSRange
        init(_ range: NSRange) { self.range = range }
        override var start: UITextPosition { TextPosition(range.location) }
        override var end: UITextPosition { TextPosition(range.location + range.length) }
        override var isEmpty: Bool { range.length == 0 }
    }

    weak var inputDelegate: UITextInputDelegate?
    lazy var tokenizer: UITextInputTokenizer = UITextInputStringTokenizer(textInput: self)

    var beginningOfDocument: UITextPosition { TextPosition(0) }
    var endOfDocument: UITextPosition { TextPosition(documentLength) }

    func text(in range: UITextRange) -> String? {
        guard let range = (range as? TextRange)?.range else { return nil }
        let clamped = NSIntersectionRange(range, NSRange(location: 0, length: documentLength))
        return (markedText as NSString).substring(with: clamped)
    }

    func replace(_ range: UITextRange, withText text: String) {
        guard let range = (range as? TextRange)?.range, !markedText.isEmpty,
              range.location + range.length <= documentLength else {
            // Nothing local to replace: it is plain input.
            insertText(text)
            return
        }
        let replaced = (markedText as NSString).replacingCharacters(in: range, with: text)
        setComposition(replaced, selection: NSRange(location: range.location + (text as NSString).length, length: 0))
    }

    func textRange(from fromPosition: UITextPosition, to toPosition: UITextPosition) -> UITextRange? {
        guard let from = fromPosition as? TextPosition, let to = toPosition as? TextPosition else { return nil }
        let start = min(from.offset, to.offset)
        return TextRange(NSRange(location: start, length: max(from.offset, to.offset) - start))
    }

    func position(from position: UITextPosition, offset: Int) -> UITextPosition? {
        guard let position = position as? TextPosition else { return nil }
        let target = position.offset + offset
        guard target >= 0, target <= documentLength else { return nil }
        return TextPosition(target)
    }

    func position(from position: UITextPosition, in direction: UITextLayoutDirection, offset: Int) -> UITextPosition? {
        let backward = direction == .left || direction == .up
        return self.position(from: position, offset: backward ? -offset : offset)
    }

    func compare(_ position: UITextPosition, to other: UITextPosition) -> ComparisonResult {
        guard let a = position as? TextPosition, let b = other as? TextPosition else { return .orderedSame }
        return a.offset < b.offset ? .orderedAscending : (a.offset > b.offset ? .orderedDescending : .orderedSame)
    }

    func offset(from: UITextPosition, to toPosition: UITextPosition) -> Int {
        guard let from = from as? TextPosition, let to = toPosition as? TextPosition else { return 0 }
        return to.offset - from.offset
    }

    func position(within range: UITextRange, farthestIn direction: UITextLayoutDirection) -> UITextPosition? {
        direction == .left || direction == .up ? range.start : range.end
    }

    func characterRange(byExtending position: UITextPosition, in direction: UITextLayoutDirection) -> UITextRange? {
        direction == .left || direction == .up
            ? textRange(from: beginningOfDocument, to: position)
            : textRange(from: position, to: endOfDocument)
    }

    func baseWritingDirection(for position: UITextPosition, in direction: UITextStorageDirection) -> NSWritingDirection {
        .leftToRight
    }

    func setBaseWritingDirection(_ writingDirection: NSWritingDirection, for range: UITextRange) {}

    func firstRect(for range: UITextRange) -> CGRect { compositionRect?() ?? .zero }
    func caretRect(for position: UITextPosition) -> CGRect { compositionRect?() ?? .zero }
    func selectionRects(for range: UITextRange) -> [UITextSelectionRect] { [] }
    func closestPosition(to point: CGPoint) -> UITextPosition? { endOfDocument }
    func closestPosition(to point: CGPoint, within range: UITextRange) -> UITextPosition? { range.end }
    func characterRange(at point: CGPoint) -> UITextRange? { nil }

    // MARK: - Physical keyboard (pressesBegan)
    //
    // iOS does NOT deliver arrow keys, F-keys, Home, End, PgUp/Dn through insertText.
    // They arrive exclusively via UIResponder.pressesBegan. Without this override those
    // keys are silently dropped when using a Bluetooth/Smart Keyboard.

    override func pressesBegan(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        var unhandled = Set<UIPress>()
        for press in presses {
            if let key = press.key, let seq = escapeSequence(for: key) {
                onText?(seq)
            } else if let key = press.key, let seq = controlSequence(for: key) {
                onRawInput?(seq)
            } else {
                unhandled.insert(press)
            }
        }
        if !unhandled.isEmpty {
            super.pressesBegan(unhandled, with: event)
        }
    }

    override func pressesEnded(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        super.pressesEnded(presses, with: event)
    }

    override func pressesCancelled(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        super.pressesCancelled(presses, with: event)
    }

    // MARK: - Control chords

    /// Maps Ctrl+<key> on a hardware keyboard to its C0 control byte (Ctrl+C → 0x03).
    ///
    /// iOS never delivers these through insertText, so without this Ctrl+C, Ctrl+D,
    /// Ctrl+Z, Ctrl+R … do nothing on a Bluetooth/Smart Keyboard. Cmd chords are left
    /// alone so system shortcuts (Cmd+V paste) keep working.
    private func controlSequence(for key: UIKey) -> String? {
        let mods = key.modifierFlags
        guard mods.contains(.control), !mods.contains(.command) else { return nil }
        guard let scalar = key.charactersIgnoringModifiers.unicodeScalars.first,
              key.charactersIgnoringModifiers.unicodeScalars.count == 1 else { return nil }

        let byte: UInt8
        switch scalar.value {
        case 0x61...0x7A:            byte = UInt8(scalar.value - 0x60)   // a–z
        case 0x40...0x5F:            byte = UInt8(scalar.value - 0x40)   // @ A–Z [ \ ] ^ _
        case 0x20, 0x32:             byte = 0x00                          // Space, 2
        case 0x36:                   byte = 0x1E                          // 6 (Ctrl+^ unshifted)
        case 0x2D:                   byte = 0x1F                          // - (Ctrl+_ unshifted)
        case 0x2F:                   byte = 0x1F                          // /
        case 0x3F:                   byte = 0x7F                          // ?
        default:                     return nil
        }
        let sequence = String(UnicodeScalar(byte))
        // Ctrl+Alt+<key> is Meta + control byte.
        return mods.contains(.alternate) ? "\u{1B}" + sequence : sequence
    }

    // MARK: - Escape sequence table

    /// Maps a UIKey press to the correct xterm escape sequence.
    ///
    /// - Respects DECCKM (applicationCursorKeys) for arrow/home/end.
    /// - Encodes Shift/Alt/Ctrl using xterm modifier parameters (e.g. \x1b[1;5A for Ctrl+Up).
    /// - Returns nil for keys that arrive through insertText/deleteBackward so they
    ///   are not double-sent (regular letters, Return, Backspace, Tab, etc.).
    private func escapeSequence(for key: UIKey) -> String? {
        let appCursor = applicationCursorKeys?() ?? false
        let mods = key.modifierFlags
        let shift = mods.contains(.shift)
        let ctrl  = mods.contains(.control)
        let alt   = mods.contains(.alternate)

        // xterm modifier parameter: 1 = none, 2 = Shift, 3 = Alt, 4 = Alt+Shift,
        // 5 = Ctrl, 6 = Ctrl+Shift, 7 = Ctrl+Alt, 8 = Ctrl+Alt+Shift
        let modParam = 1 + (shift ? 1 : 0) + (alt ? 2 : 0) + (ctrl ? 4 : 0)
        let hasModifier = modParam > 1

        // Arrow keys: SS3 in application cursor mode (no modifier), CSI otherwise.
        func arrow(_ letter: String) -> String {
            if appCursor && !hasModifier { return "\u{1B}O\(letter)" }
            if hasModifier { return "\u{1B}[1;\(modParam)\(letter)" }
            return "\u{1B}[\(letter)"
        }

        switch key.keyCode {
        // Arrow keys
        case .keyboardUpArrow:       return arrow("A")
        case .keyboardDownArrow:     return arrow("B")
        case .keyboardRightArrow:    return arrow("C")
        case .keyboardLeftArrow:     return arrow("D")

        // Home / End
        case .keyboardHome:
            if hasModifier { return "\u{1B}[1;\(modParam)H" }
            return appCursor ? "\u{1B}OH" : "\u{1B}[H"
        case .keyboardEnd:
            if hasModifier { return "\u{1B}[1;\(modParam)F" }
            return appCursor ? "\u{1B}OF" : "\u{1B}[F"

        // Page keys
        case .keyboardPageUp:        return "\u{1B}[5~"
        case .keyboardPageDown:      return "\u{1B}[6~"

        // Forward delete
        case .keyboardDeleteForward: return "\u{1B}[3~"

        // Escape key (on an external keyboard, pressing Esc doesn't call insertText)
        case .keyboardEscape:        return "\u{1B}"

        // Shift+Tab = reverse tab (regular Tab arrives via insertText)
        case .keyboardTab:           return shift ? "\u{1B}[Z" : nil

        // Function keys (F1-F4 use SS3 without modifier, VT220 tilde form with modifier)
        case .keyboardF1:  return hasModifier ? "\u{1B}[11;\(modParam)~" : "\u{1B}OP"
        case .keyboardF2:  return hasModifier ? "\u{1B}[12;\(modParam)~" : "\u{1B}OQ"
        case .keyboardF3:  return hasModifier ? "\u{1B}[13;\(modParam)~" : "\u{1B}OR"
        case .keyboardF4:  return hasModifier ? "\u{1B}[14;\(modParam)~" : "\u{1B}OS"
        case .keyboardF5:  return "\u{1B}[15~"
        case .keyboardF6:  return "\u{1B}[17~"
        case .keyboardF7:  return "\u{1B}[18~"
        case .keyboardF8:  return "\u{1B}[19~"
        case .keyboardF9:  return "\u{1B}[20~"
        case .keyboardF10: return "\u{1B}[21~"
        case .keyboardF11: return "\u{1B}[23~"
        case .keyboardF12: return "\u{1B}[24~"

        default: return nil
        }
    }

    // MARK: - Paste action (Cmd+V on physical keyboard, or UIEditMenuInteraction)

    /// Called for Cmd+V on a hardware keyboard; also invoked programmatically by
    /// the long-press paste menu in TerminalViewController.
    override func paste(_ sender: Any?) {
        guard let text = UIPasteboard.general.string, !text.isEmpty else { return }
        // Not onText: a paste must not pick up the toolbar's sticky Ctrl/Alt, and
        // needs newline/bracketed-paste handling.
        if let onPaste {
            onPaste(text)
        } else {
            onText?(text)
        }
    }

    override func canPerformAction(_ action: Selector, withSender sender: Any?) -> Bool {
        if action == #selector(paste(_:)) {
            return UIPasteboard.general.hasStrings
        }
        return super.canPerformAction(action, withSender: sender)
    }

    // MARK: - UIResponder

    override var canBecomeFirstResponder: Bool { true }
    override var canResignFirstResponder: Bool { true }

    private var _inputAccessoryView: UIView?
    override var inputAccessoryView: UIView? { _inputAccessoryView }
    func setInputAccessoryView(_ view: UIView?) { _inputAccessoryView = view }

    private var _inputView: UIView?
    override var inputView: UIView? { _inputView }
    func setInputView(_ view: UIView?) { _inputView = view }

    // MARK: - UITextInputTraits (keeps keyboard settings consistent with TerminalView)
    //
    // Stored and settable on purpose: UIKit only honours these for a UITextInput when
    // they satisfy the protocol's get/set requirements. Read-only versions are ignored,
    // which brings back auto-capitalisation and the predictive bar.

    var keyboardType: UIKeyboardType = .default
    var autocorrectionType: UITextAutocorrectionType = .no
    var autocapitalizationType: UITextAutocapitalizationType = .none
    var spellCheckingType: UITextSpellCheckingType = .no
    var smartQuotesType: UITextSmartQuotesType = .no
    var smartDashesType: UITextSmartDashesType = .no
    var smartInsertDeleteType: UITextSmartInsertDeleteType = .no
    var inlinePredictionType: UITextInlinePredictionType = .no
}
