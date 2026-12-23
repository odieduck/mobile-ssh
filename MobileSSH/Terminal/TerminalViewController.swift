import UIKit
import SwiftTerm
import Combine
import PhotosUI
import UniformTypeIdentifiers

final class TerminalViewController: UIViewController {

    // MARK: - Properties

    var sshTerminalChannel: SSHTerminalChannel?
    var sshConnection: SSHConnection?
    var uploadPath: String = "uploads"
    var defaultDirectory: String?
    var loginCommands: String?
    var onConnectionClosed: (() -> Void)?
    /// Called immediately when the user taps Disconnect (before channel close completes).
    var onDisconnect: (() -> Void)?
    /// Called when the user taps Reconnect after an unexpected drop. Opens a fresh
    /// connection and a shell of the given size; the session then resumes in this same
    /// terminal, so the scrollback is kept.
    var onReconnect: ((_ cols: Int, _ rows: Int) async throws -> (SSHTerminalChannel, SSHConnection))?

    var hostTitle: String = "Terminal" {
        didSet { headerTitleLabel?.text = hostTitle }
    }

    private var terminalView: SSHTerminalView!
    private var keyboardProxy: TerminalKeyboardProxy!
    private var keyboardToolbar: KeyboardToolbar!
    private var tmuxPanel: TmuxPanelInputView?
    private var headerBar: UIView!
    private var headerTitleLabel: UILabel!
    private var uploadProgressView: UIProgressView?
    private var uploadStatusLabel: UILabel?
    private var statusLabel: UILabel!
    private var statusOverlay: UIView!
    private var reconnectButton: UIButton!
    private var closeSessionButton: UIButton!
    private var statusButtonStack: UIStackView!
    private var userInitiatedDisconnect = false
    /// True between startSession and the moment that session's channel closes.
    private var sessionActive = false
    private var isReconnecting = false
    /// Bumped whenever the status overlay changes, so a delayed auto-hide can't
    /// dismiss a newer message (e.g. hide "Connection lost" 1.5 s after "Connected").
    private var statusGeneration = 0
    private var keyboardToggleButton: UIButton!
    private var keyboardObservers = Set<AnyCancellable>()
    private var appliedFontSize: CGFloat = 0
    private var appliedTheme: String?
    private var pinchStartFontSize: CGFloat = 13
    private var snippetPanel: SnippetPanelInputView?
    private var scrollToBottomButton: UIButton!
    private let compositionLabel = UILabel()
    private var scrollObserver: AnyCancellable?
    private var editMenuInteraction: UIEditMenuInteraction?
    private var settingsObserver: AnyCancellable?
    private var unlockObserver: AnyCancellable?

    /// Last size successfully sent to the SSH server.  Used to suppress duplicate
    /// resize requests that fire from viewDidLayoutSubviews / sizeChanged / onReady.
    private var lastReportedSize: (cols: Int, rows: Int) = (0, 0)

    // MARK: - Write coalescing (Blink-style)
    //
    // SSH data arrives as many small packets dispatched individually to the main queue.
    // Feeding SwiftTerm once per packet causes dozens of intermediate draws with stale
    // scroll positions, making new output appear to overlap old output.
    //
    // Solution: accumulate incoming bytes in pendingFeed and schedule a single flush
    // per run-loop turn.  By the time flushFeed() runs, all packets that arrived in the
    // same NIO event-loop iteration are already in the buffer, so SwiftTerm receives one
    // large coherent update and draws once with a correct, final scroll position.
    private var pendingFeed = [UInt8]()
    private var feedPending = false

    // MARK: - Lifecycle

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = AppTheme.uiBg
        overrideUserInterfaceStyle = .dark
        setupHeaderBar()
        setupTerminalView()
        setupStatusOverlay()

        // The lock window took key status (and the keyboard) while locked; give
        // the keyboard back once the user unlocks, if the terminal is on screen.
        unlockObserver = NotificationCenter.default.publisher(for: .appLockDidUnlock)
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                guard let self, self.view.window != nil, self.presentedViewController == nil else { return }
                self.keyboardProxy.becomeFirstResponder()
            }
    }

    override var preferredStatusBarStyle: UIStatusBarStyle { .lightContent }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        keyboardProxy.becomeFirstResponder()
        updateIdleTimer()
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        keyboardProxy.resignFirstResponder()
        UIApplication.shared.isIdleTimerDisabled = false
    }

    /// Keeps the screen on while a live session is showing (auto-lock suspends the app,
    /// which drops the SSH connection). Controlled by Settings › Keep Screen Awake.
    private func updateIdleTimer() {
        let enabled = UserDefaults.standard.object(forKey: "keepScreenAwake") as? Bool ?? true
        UIApplication.shared.isIdleTimerDisabled = enabled && sessionActive && view.window != nil
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        // Dispatch to next runloop tick so SwiftTerm has already recalculated
        // cols/rows from the new bounds before we forward them to SSH.
        DispatchQueue.main.async { [weak self] in
            self?.notifyTerminalSize()
        }
    }

    override func viewWillTransition(to size: CGSize, with coordinator: UIViewControllerTransitionCoordinator) {
        super.viewWillTransition(to: size, with: coordinator)
        coordinator.animate(alongsideTransition: nil) { [weak self] _ in
            self?.notifyTerminalSize()
        }
    }

    // MARK: - Setup

    private func setupHeaderBar() {
        headerBar = UIView()
        // AppTheme dark surface — extends from screen top behind Dynamic Island / status bar
        headerBar.backgroundColor = AppTheme.uiBg
        headerBar.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(headerBar)

        let sep = UIView()
        sep.backgroundColor = AppTheme.uiBorder
        sep.translatesAutoresizingMaskIntoConstraints = false
        headerBar.addSubview(sep)

        headerTitleLabel = UILabel()
        headerTitleLabel.font = UIFont.systemFont(ofSize: 13, weight: .semibold)
        headerTitleLabel.textColor = AppTheme.uiWhite
        headerTitleLabel.text = hostTitle
        headerTitleLabel.lineBreakMode = .byTruncatingMiddle
        headerTitleLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        headerTitleLabel.translatesAutoresizingMaskIntoConstraints = false
        headerBar.addSubview(headerTitleLabel)

        let uploadButton = UIButton(type: .system)
        uploadButton.setImage(UIImage(systemName: "square.and.arrow.up"), for: .normal)
        uploadButton.tintColor = AppTheme.uiGreen
        uploadButton.accessibilityLabel = "Upload File"
        uploadButton.translatesAutoresizingMaskIntoConstraints = false
        uploadButton.addTarget(self, action: #selector(uploadTapped), for: .touchUpInside)
        headerBar.addSubview(uploadButton)

        let disconnectButton = UIButton(type: .system)
        disconnectButton.setTitle("Disconnect", for: .normal)
        disconnectButton.setTitleColor(AppTheme.uiRed, for: .normal)
        disconnectButton.accessibilityLabel = "Disconnect"
        disconnectButton.titleLabel?.font = UIFont.systemFont(ofSize: 13)
        disconnectButton.translatesAutoresizingMaskIntoConstraints = false
        disconnectButton.addTarget(self, action: #selector(disconnectTapped), for: .touchUpInside)
        headerBar.addSubview(disconnectButton)

        keyboardToggleButton = UIButton(type: .system)
        keyboardToggleButton.setImage(UIImage(systemName: "keyboard.chevron.compact.down"), for: .normal)
        keyboardToggleButton.tintColor = AppTheme.uiMuted
        keyboardToggleButton.accessibilityLabel = "Hide Keyboard"
        keyboardToggleButton.translatesAutoresizingMaskIntoConstraints = false
        keyboardToggleButton.addTarget(self, action: #selector(keyboardToggleTapped), for: .touchUpInside)
        headerBar.addSubview(keyboardToggleButton)

        // Upload progress bar (hidden by default)
        let progress = UIProgressView(progressViewStyle: .bar)
        progress.trackTintColor = AppTheme.uiBorder
        progress.progressTintColor = AppTheme.uiGreen
        progress.translatesAutoresizingMaskIntoConstraints = false
        progress.isHidden = true
        headerBar.addSubview(progress)
        uploadProgressView = progress

        let uploadLbl = UILabel()
        uploadLbl.font = UIFont.systemFont(ofSize: 10, weight: .medium)
        uploadLbl.textColor = .secondaryLabel
        uploadLbl.translatesAutoresizingMaskIntoConstraints = false
        uploadLbl.isHidden = true
        headerBar.addSubview(uploadLbl)
        uploadStatusLabel = uploadLbl

        NSLayoutConstraint.activate([
            // Extend to screen top so background fills behind Dynamic Island / status bar
            headerBar.topAnchor.constraint(equalTo: view.topAnchor),
            headerBar.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            headerBar.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            // 36pt content area starts below the safe area (Dynamic Island / status bar)
            headerBar.bottomAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor, constant: 36),

            // Pin content to the center of the 36pt content area below the safe area
            headerTitleLabel.centerYAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor, constant: 18),
            headerTitleLabel.centerXAnchor.constraint(equalTo: headerBar.centerXAnchor),
            headerTitleLabel.leadingAnchor.constraint(greaterThanOrEqualTo: uploadButton.trailingAnchor, constant: 8),
            headerTitleLabel.trailingAnchor.constraint(lessThanOrEqualTo: keyboardToggleButton.leadingAnchor, constant: -8),

            uploadButton.centerYAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor, constant: 18),
            uploadButton.leadingAnchor.constraint(equalTo: headerBar.leadingAnchor, constant: 12),

            disconnectButton.centerYAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor, constant: 18),
            disconnectButton.trailingAnchor.constraint(equalTo: headerBar.trailingAnchor, constant: -12),

            keyboardToggleButton.centerYAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor, constant: 18),
            keyboardToggleButton.trailingAnchor.constraint(equalTo: disconnectButton.leadingAnchor, constant: -14),
            keyboardToggleButton.widthAnchor.constraint(equalToConstant: 32),
            keyboardToggleButton.heightAnchor.constraint(equalToConstant: 32),

            progress.bottomAnchor.constraint(equalTo: headerBar.bottomAnchor),
            progress.leadingAnchor.constraint(equalTo: headerBar.leadingAnchor),
            progress.trailingAnchor.constraint(equalTo: headerBar.trailingAnchor),
            progress.heightAnchor.constraint(equalToConstant: 2),

            uploadLbl.centerYAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor, constant: 18),
            uploadLbl.leadingAnchor.constraint(equalTo: uploadButton.trailingAnchor, constant: 6),

            sep.bottomAnchor.constraint(equalTo: headerBar.bottomAnchor),
            sep.leadingAnchor.constraint(equalTo: headerBar.leadingAnchor),
            sep.trailingAnchor.constraint(equalTo: headerBar.trailingAnchor),
            sep.heightAnchor.constraint(equalToConstant: 0.5),
        ])
    }

    @objc private func disconnectTapped() {
        userInitiatedDisconnect = true
        Task { await sshTerminalChannel?.close() }
        onDisconnect?()
    }

    /// Hides the software keyboard to see more of the screen, or brings it back.
    @objc private func keyboardToggleTapped() {
        if keyboardProxy.isFirstResponder {
            hideCustomInputView()
            keyboardProxy.resignFirstResponder()
        } else {
            keyboardProxy.becomeFirstResponder()
        }
        updateKeyboardToggle()
    }

    private func observeKeyboardVisibility() {
        let center = NotificationCenter.default
        center.publisher(for: UIResponder.keyboardDidShowNotification)
            .merge(with: center.publisher(for: UIResponder.keyboardDidHideNotification))
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in self?.updateKeyboardToggle() }
            .store(in: &keyboardObservers)
    }

    private func updateKeyboardToggle() {
        let focused = keyboardProxy.isFirstResponder
        keyboardToggleButton.setImage(
            UIImage(systemName: focused ? "keyboard.chevron.compact.down" : "keyboard"), for: .normal)
        keyboardToggleButton.accessibilityLabel = focused ? "Hide Keyboard" : "Show Keyboard"
    }

    private func setupTerminalView() {

        keyboardToolbar = KeyboardToolbar()
        keyboardToolbar.onKeyPressed = { [weak self] sequence in
            // Letters still being composed by an IME were typed before this key.
            self?.keyboardProxy.commitComposition()
            self?.sendString(sequence)
        }
        keyboardToolbar.applicationCursorKeys = { [weak self] in
            self?.terminalView.getTerminal().applicationCursor ?? false
        }
        keyboardToolbar.onTmuxPanelToggle = { [weak self] _ in
            self?.showTmuxPanel()
        }
        keyboardToolbar.onSnippetPanelToggle = { [weak self] _ in
            self?.showSnippetPanel()
        }

        keyboardProxy = TerminalKeyboardProxy()
        keyboardProxy.frame = .zero
        keyboardProxy.isHidden = true
        keyboardProxy.onText = { [weak self] text in
            guard let self else { return }
            let modified = self.keyboardToolbar.applyModifier(to: text)
            self.sendString(modified)
        }
        keyboardProxy.onBackspace = { [weak self] in
            self?.sendString("\u{7f}")
        }
        // Hardware-keyboard chords (Ctrl+C, …) arrive fully encoded; the toolbar's
        // sticky Ctrl/Alt must not be applied on top.
        keyboardProxy.onRawInput = { [weak self] sequence in
            self?.sendString(sequence)
        }
        keyboardProxy.onPaste = { [weak self] text in
            self?.pasteText(text)
        }
        keyboardProxy.onMarkedTextChange = { [weak self] text in
            self?.showComposition(text)
        }
        keyboardProxy.sendsCompositionImmediately = { [weak self] in
            self?.keyboardToolbar.hasActiveModifier ?? false
        }
        keyboardProxy.compositionRect = { [weak self] in
            guard let self else { return .zero }
            return self.keyboardProxy.convert(self.compositionFrame(for: self.compositionLabel.bounds.size), from: self.view)
        }
        // Physical keyboard arrow keys and F-keys also need DECCKM awareness.
        keyboardProxy.applicationCursorKeys = { [weak self] in
            self?.terminalView.getTerminal().applicationCursor ?? false
        }
        // Do NOT set keyboardToolbar as inputAccessoryView.
        //
        // When inputAccessoryView is used with UIKeyInput + Chinese IME, the system IME
        // candidate bar and our toolbar compete for the same slot just above the keyboard,
        // causing one to cover the other. Instead we anchor the toolbar directly in the
        // view hierarchy above view.keyboardLayoutGuide so the keyboard + IME candidate
        // bar occupy their full native height below the toolbar with no overlap.

        terminalView = SSHTerminalView(frame: .zero)
        terminalView.translatesAutoresizingMaskIntoConstraints = false
        terminalView.terminalDelegate = self
        terminalView.onPaste = { [weak self] text in
            self?.keyboardProxy.becomeFirstResponder()
            self?.pasteText(text)
        }
        // Opaque + solid background: prevents UIKit from compositing the terminal
        // layer against whatever is behind it, which can bleed through when the
        // dirty rect doesn't cover the full viewport (proposal issue #4).
        terminalView.isOpaque = true
        terminalView.backgroundColor = AppTheme.uiBg
        // Disable text prediction on the terminal view — TerminalKeyboardProxy is the
        // first responder, so UIKit's text-prediction engine should never need to query
        // TerminalView for surrounding text.  Without this, the system logs repeated
        // "Result accumulator timeout: 0.250000, exceeded" warnings as the prediction
        // pipeline tries (and stalls) to build a context window from the terminal's
        // UITextInput implementation.
        terminalView.autocorrectionType = .no
        terminalView.spellCheckingType = .no

        // 5 000-line scrollback.  changeHistorySize operates on the live buffer
        // and survives normal resizes (Buffer.resize preserves buffer.scrollback).
        terminalView.getTerminal().changeHistorySize(5000)

        applySettings()

        // Re-apply settings whenever the user changes them from the Settings sheet.
        settingsObserver = NotificationCenter.default.publisher(for: UserDefaults.didChangeNotification)
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                self?.applySettings()
                self?.updateIdleTimer()
            }

        keyboardToolbar.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(terminalView)
        view.addSubview(keyboardToolbar)
        view.addSubview(keyboardProxy)

        compositionLabel.isHidden = true
        view.addSubview(compositionLabel)

        NSLayoutConstraint.activate([
            // Toolbar sits directly above the keyboard layout guide.
            // keyboardLayoutGuide.topAnchor tracks the keyboard frame (including the IME
            // candidate bar which is part of the keyboard) but does NOT include our toolbar
            // now that it's no longer an inputAccessoryView. This gives the IME its full
            // native space and puts our toolbar cleanly above it.
            keyboardToolbar.bottomAnchor.constraint(equalTo: view.keyboardLayoutGuide.topAnchor),
            keyboardToolbar.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            keyboardToolbar.trailingAnchor.constraint(equalTo: view.trailingAnchor),

            terminalView.topAnchor.constraint(equalTo: headerBar.bottomAnchor),
            // 10pt horizontal insets — keeps text clear of rounded corners
            terminalView.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 10),
            terminalView.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -10),
            terminalView.bottomAnchor.constraint(equalTo: keyboardToolbar.topAnchor),
        ])

        // Tap the terminal to (re)focus the keyboard proxy, since we block
        // TerminalView's own becomeFirstResponder to avoid its built-in accessory.
        let focusTap = UITapGestureRecognizer(target: self, action: #selector(terminalTapped))
        terminalView.addGestureRecognizer(focusTap)

        // Long-press shows a Paste (and Copy) context menu.
        let longPress = UILongPressGestureRecognizer(target: self, action: #selector(terminalLongPressed(_:)))
        longPress.minimumPressDuration = 0.5
        terminalView.addGestureRecognizer(longPress)

        // Pinch to change the font size (saved back to Settings when the pinch ends).
        let pinch = UIPinchGestureRecognizer(target: self, action: #selector(terminalPinched(_:)))
        terminalView.addGestureRecognizer(pinch)

        let editInteraction = UIEditMenuInteraction(delegate: self)
        terminalView.addInteraction(editInteraction)
        editMenuInteraction = editInteraction

        setupScrollToBottomButton()
        observeScrollPosition()
        observeKeyboardVisibility()

        #if DEBUG
        setupDebugGesture()
        #endif
    }

    // MARK: - IME composition

    /// Draws what an input method is composing (Pinyin letters before a candidate is
    /// picked) over the cursor, the way a text field shows marked text. The remote
    /// shell only receives it once the IME commits.
    private func showComposition(_ text: String) {
        guard !text.isEmpty else {
            compositionLabel.isHidden = true
            return
        }
        compositionLabel.backgroundColor = terminalView.nativeBackgroundColor
        compositionLabel.attributedText = NSAttributedString(string: text, attributes: [
            .font: terminalView.font,
            .foregroundColor: terminalView.nativeForegroundColor,
            .underlineStyle: NSUnderlineStyle.single.rawValue,
        ])
        compositionLabel.frame = compositionFrame(for: compositionLabel.intrinsicContentSize)
        compositionLabel.isHidden = false
        view.bringSubviewToFront(compositionLabel)
    }

    /// Where a composition of `size` goes: starting at the cursor, pulled left if it
    /// would run off the screen. Falls back to just above the toolbar when the cursor
    /// is scrolled out of view.
    private func compositionFrame(for size: CGSize) -> CGRect {
        let caret = terminalView.convert(terminalView.caretFrame, to: view)
        let visible = terminalView.frame
        guard caret.height > 0, visible.contains(CGPoint(x: caret.midX, y: caret.midY)) else {
            return CGRect(x: visible.minX, y: visible.maxY - size.height, width: size.width, height: size.height)
        }
        let x = max(visible.minX, min(caret.minX, visible.maxX - size.width))
        return CGRect(x: x, y: caret.minY, width: size.width, height: max(size.height, caret.height))
    }

    // MARK: - Settings Application

    /// UserDefaults.didChangeNotification fires for every key (snippets, host order, …),
    /// so only touch the terminal when the font or theme really changed — resetting the
    /// font re-lays out the grid and resizes the remote PTY.
    private func applySettings() {
        let rawSize = UserDefaults.standard.double(forKey: "terminalFontSize")
        let size = rawSize > 0 ? CGFloat(rawSize) : 13
        if size != appliedFontSize {
            appliedFontSize = size
            terminalView.font = terminalFont(ofSize: size)
        }

        let theme = UserDefaults.standard.string(forKey: "terminalTheme") ?? "dark"
        if theme != appliedTheme {
            appliedTheme = theme
            applyTheme(theme)
        }
    }

    @objc private func terminalPinched(_ gesture: UIPinchGestureRecognizer) {
        switch gesture.state {
        case .began:
            pinchStartFontSize = appliedFontSize
        case .changed:
            // Same 9–24 pt range as the Settings slider.
            let size = min(24, max(9, (pinchStartFontSize * gesture.scale).rounded()))
            guard size != appliedFontSize else { return }
            appliedFontSize = size
            terminalView.font = terminalFont(ofSize: size)
        case .ended:
            UserDefaults.standard.set(Double(appliedFontSize), forKey: "terminalFontSize")
        default:
            break
        }
    }

    /// Returns a monospace font with an explicit CJK cascade list.
    ///
    /// SwiftTerm draws glyphs via CTFontDrawGlyphs directly on a CGContext,
    /// bypassing UIKit's automatic font substitution.  SF Mono's cascade list
    /// in a CGContext does not include CJK fonts, so Chinese/Japanese/Korean
    /// characters fall back to .notdef (empty box) glyphs.  Explicitly appending
    /// PingFang SC and Hiragino to the cascade list ensures CoreText finds a real
    /// glyph for every CJK codepoint before giving up.
    private func terminalFont(ofSize size: CGFloat) -> UIFont {
        let base = UIFont.monospacedSystemFont(ofSize: size, weight: .regular)
        let cjkFallbacks: [UIFontDescriptor] = ["PingFangSC-Regular", "PingFangTC-Regular", "HiraginoSans-W3"]
            .compactMap { name in
                UIFont(name: name, size: size) != nil ? UIFontDescriptor(name: name, size: size) : nil
            }
        guard !cjkFallbacks.isEmpty else { return base }
        let cascaded = base.fontDescriptor.addingAttributes([.cascadeList: cjkFallbacks])
        return UIFont(descriptor: cascaded, size: size)
    }

    private func applyTheme(_ theme: String) {
        // Helper to create a SwiftTerm Color from 8-bit RGB components.
        func c(_ r: UInt8, _ g: UInt8, _ b: UInt8) -> Color {
            Color(red: UInt16(r) * 257, green: UInt16(g) * 257, blue: UInt16(b) * 257)
        }

        switch theme {
        case "solarized":
            terminalView.nativeBackgroundColor = UIColor(red: 0/255, green: 43/255, blue: 54/255, alpha: 1)
            terminalView.nativeForegroundColor = UIColor(red: 131/255, green: 148/255, blue: 150/255, alpha: 1)
            terminalView.installColors([
                c(0x07, 0x36, 0x42), c(0xDC, 0x32, 0x2F), c(0x85, 0x99, 0x00), c(0xB5, 0x89, 0x00),
                c(0x26, 0x8B, 0xD2), c(0xD3, 0x36, 0x82), c(0x2A, 0xA1, 0x98), c(0xEE, 0xE8, 0xD5),
                c(0x00, 0x2B, 0x36), c(0xCB, 0x4B, 0x16), c(0x58, 0x6E, 0x75), c(0x65, 0x7B, 0x83),
                c(0x83, 0x94, 0x96), c(0x6C, 0x71, 0xC4), c(0x93, 0xA1, 0xA1), c(0xFD, 0xF6, 0xE3),
            ])
        case "dracula":
            terminalView.nativeBackgroundColor = UIColor(red: 40/255, green: 42/255, blue: 54/255, alpha: 1)
            terminalView.nativeForegroundColor = UIColor(red: 248/255, green: 248/255, blue: 242/255, alpha: 1)
            terminalView.installColors([
                c(0x21, 0x22, 0x2C), c(0xFF, 0x55, 0x55), c(0x50, 0xFA, 0x7B), c(0xF1, 0xFA, 0x8C),
                c(0xBD, 0x93, 0xF9), c(0xFF, 0x79, 0xC6), c(0x8B, 0xE9, 0xFD), c(0xF8, 0xF8, 0xF2),
                c(0x62, 0x72, 0xA4), c(0xFF, 0x6E, 0x6E), c(0x69, 0xFF, 0x94), c(0xFF, 0xFF, 0xA5),
                c(0xD6, 0xAC, 0xFF), c(0xFF, 0x92, 0xDF), c(0xA4, 0xFF, 0xFF), c(0xFF, 0xFF, 0xFF),
            ])
        case "nord":
            terminalView.nativeBackgroundColor = UIColor(red: 46/255, green: 52/255, blue: 64/255, alpha: 1)
            terminalView.nativeForegroundColor = UIColor(red: 216/255, green: 222/255, blue: 233/255, alpha: 1)
            terminalView.installColors([
                c(0x3B, 0x42, 0x52), c(0xBF, 0x61, 0x6A), c(0xA3, 0xBE, 0x8C), c(0xEB, 0xCB, 0x8B),
                c(0x81, 0xA1, 0xC1), c(0xB4, 0x8E, 0xAD), c(0x88, 0xC0, 0xD0), c(0xE5, 0xE9, 0xF0),
                c(0x4C, 0x56, 0x6A), c(0xBF, 0x61, 0x6A), c(0xA3, 0xBE, 0x8C), c(0xEB, 0xCB, 0x8B),
                c(0x81, 0xA1, 0xC1), c(0xB4, 0x8E, 0xAD), c(0x8F, 0xBC, 0xBB), c(0xEC, 0xEF, 0xF4),
            ])
        case "monokai":
            terminalView.nativeBackgroundColor = UIColor(red: 39/255, green: 40/255, blue: 34/255, alpha: 1)
            terminalView.nativeForegroundColor = UIColor(red: 248/255, green: 248/255, blue: 242/255, alpha: 1)
            terminalView.installColors([
                c(0x27, 0x28, 0x22), c(0xF9, 0x26, 0x72), c(0xA6, 0xE2, 0x2E), c(0xF4, 0xBF, 0x75),
                c(0x66, 0xD9, 0xE8), c(0xAE, 0x81, 0xFF), c(0xA1, 0xEF, 0xE4), c(0xF8, 0xF8, 0xF2),
                c(0x75, 0x71, 0x5E), c(0xF9, 0x26, 0x72), c(0xA6, 0xE2, 0x2E), c(0xF4, 0xBF, 0x75),
                c(0x66, 0xD9, 0xE8), c(0xAE, 0x81, 0xFF), c(0xA1, 0xEF, 0xE4), c(0xF9, 0xF8, 0xF5),
            ])
        case "onedark":
            terminalView.nativeBackgroundColor = UIColor(red: 40/255, green: 44/255, blue: 52/255, alpha: 1)
            terminalView.nativeForegroundColor = UIColor(red: 171/255, green: 178/255, blue: 191/255, alpha: 1)
            terminalView.installColors([
                c(0x28, 0x2C, 0x34), c(0xE0, 0x6C, 0x75), c(0x98, 0xC3, 0x79), c(0xE5, 0xC0, 0x7B),
                c(0x61, 0xAF, 0xEF), c(0xC6, 0x78, 0xDD), c(0x56, 0xB6, 0xC2), c(0xAB, 0xB2, 0xBF),
                c(0x5C, 0x63, 0x70), c(0xE0, 0x6C, 0x75), c(0x98, 0xC3, 0x79), c(0xE5, 0xC0, 0x7B),
                c(0x61, 0xAF, 0xEF), c(0xC6, 0x78, 0xDD), c(0x56, 0xB6, 0xC2), c(0xFF, 0xFF, 0xFF),
            ])
        case "gruvbox":
            terminalView.nativeBackgroundColor = UIColor(red: 40/255, green: 40/255, blue: 40/255, alpha: 1)
            terminalView.nativeForegroundColor = UIColor(red: 235/255, green: 219/255, blue: 178/255, alpha: 1)
            terminalView.installColors([
                c(0x28, 0x28, 0x28), c(0xCC, 0x24, 0x1D), c(0x98, 0x97, 0x1A), c(0xD7, 0x99, 0x21),
                c(0x45, 0x85, 0x88), c(0xB1, 0x62, 0x86), c(0x68, 0x9D, 0x6A), c(0xA8, 0x99, 0x84),
                c(0x92, 0x83, 0x74), c(0xFB, 0x49, 0x34), c(0xB8, 0xBB, 0x26), c(0xFA, 0xBD, 0x2F),
                c(0x83, 0xA5, 0x98), c(0xD3, 0x86, 0x9B), c(0x8E, 0xC0, 0x7C), c(0xEB, 0xDB, 0xB2),
            ])
        default: // "dark" and any unknown theme
            terminalView.nativeBackgroundColor = AppTheme.uiBg
            terminalView.nativeForegroundColor = UIColor(red: 0.937, green: 0.937, blue: 0.937, alpha: 1)
            terminalView.installColors([
                c(0x00, 0x00, 0x00), c(0xCC, 0x00, 0x00), c(0x4E, 0x9A, 0x06), c(0xC4, 0xA0, 0x00),
                c(0x34, 0x65, 0xA4), c(0x75, 0x50, 0x7B), c(0x06, 0x98, 0x9A), c(0xD3, 0xD7, 0xCF),
                c(0x55, 0x57, 0x53), c(0xEF, 0x29, 0x29), c(0x8A, 0xE2, 0x34), c(0xFC, 0xE9, 0x4F),
                c(0x72, 0x9F, 0xCF), c(0xAD, 0x7F, 0xA8), c(0x34, 0xE2, 0xE2), c(0xEE, 0xEE, 0xEC),
            ])
        }

        // Keep backgroundColor in sync for areas not covered by terminal cells,
        // and keep the header chrome matching the terminal background so the
        // session reads as one continuous surface (no black band across themes).
        terminalView.backgroundColor = terminalView.nativeBackgroundColor
        view.backgroundColor = terminalView.nativeBackgroundColor
        headerBar.backgroundColor = terminalView.nativeBackgroundColor
    }

    @objc private func terminalTapped() {
        if !keyboardProxy.isFirstResponder {
            keyboardProxy.becomeFirstResponder()
            updateKeyboardToggle()
        }
    }

    @objc private func terminalLongPressed(_ gesture: UILongPressGestureRecognizer) {
        guard gesture.state == .began else { return }
        let location = gesture.location(in: terminalView)
        let config = UIEditMenuConfiguration(identifier: nil, sourcePoint: location)
        editMenuInteraction?.presentEditMenu(with: config)
    }

    // MARK: - Scroll-to-Bottom Button

    private func setupScrollToBottomButton() {
        var config = UIButton.Configuration.filled()
        config.image = UIImage(systemName: "chevron.down")
        config.baseBackgroundColor = UIColor.systemBackground.withAlphaComponent(0.85)
        config.baseForegroundColor = UIColor.secondaryLabel
        config.cornerStyle = .capsule
        config.contentInsets = NSDirectionalEdgeInsets(top: 8, leading: 10, bottom: 8, trailing: 10)

        scrollToBottomButton = UIButton(configuration: config)
        scrollToBottomButton.translatesAutoresizingMaskIntoConstraints = false
        scrollToBottomButton.alpha = 0
        scrollToBottomButton.layer.shadowColor = UIColor.black.cgColor
        scrollToBottomButton.layer.shadowOpacity = 0.25
        scrollToBottomButton.layer.shadowOffset = CGSize(width: 0, height: 2)
        scrollToBottomButton.layer.shadowRadius = 4
        scrollToBottomButton.addTarget(self, action: #selector(scrollToBottomTapped), for: .touchUpInside)
        view.addSubview(scrollToBottomButton)

        NSLayoutConstraint.activate([
            scrollToBottomButton.trailingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.trailingAnchor, constant: -14),
            scrollToBottomButton.bottomAnchor.constraint(equalTo: keyboardToolbar.topAnchor, constant: -10),
        ])
    }

    /// Watch contentOffset to show/hide the scroll-to-bottom button.
    /// Buffer-switch redraws are now handled natively by SSHTerminalView.bufferActivated.
    private func observeScrollPosition() {
        scrollObserver = terminalView.publisher(for: \.contentOffset)
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                self?.updateScrollButton()
            }
    }

    private func updateScrollButton() {
        guard let tv = terminalView, tv.bounds.height > 0 else { return }

        // Alternate screen (vim / tmux): contentSize == viewport (no scrollback).
        // Nothing to scroll to — hide the button.
        let inAlternateScreen = tv.contentSize.height <= tv.bounds.height + 2
        if inAlternateScreen {
            setScrollButtonVisible(false, animated: false)
            return
        }

        let bottomY = tv.contentSize.height - tv.bounds.height
        let atBottom = tv.contentOffset.y >= bottomY - 4
        setScrollButtonVisible(!atBottom, animated: true)
    }

    private func setScrollButtonVisible(_ visible: Bool, animated: Bool) {
        let targetAlpha: CGFloat = visible ? 1 : 0
        guard abs(scrollToBottomButton.alpha - targetAlpha) > 0.01 else { return }
        if animated {
            UIView.animate(withDuration: 0.18) { self.scrollToBottomButton.alpha = targetAlpha }
        } else {
            scrollToBottomButton.alpha = targetAlpha
        }
    }

    @objc private func scrollToBottomTapped() {
        let maxY = max(0, terminalView.contentSize.height - terminalView.bounds.height)
        terminalView.setContentOffset(CGPoint(x: 0, y: maxY), animated: true)
        keyboardProxy.becomeFirstResponder()
    }

    // MARK: - Status Overlay

    private func setupStatusOverlay() {
        statusOverlay = UIView()
        statusOverlay.backgroundColor = UIColor.black.withAlphaComponent(0.7)
        statusOverlay.layer.cornerRadius = 10
        statusOverlay.translatesAutoresizingMaskIntoConstraints = false
        statusOverlay.isHidden = true
        view.addSubview(statusOverlay)

        statusLabel = UILabel()
        statusLabel.textColor = AppTheme.uiWhite
        statusLabel.font = UIFont.systemFont(ofSize: 15, weight: .medium)
        statusLabel.textAlignment = .center
        statusLabel.numberOfLines = 0
        statusLabel.translatesAutoresizingMaskIntoConstraints = false
        statusOverlay.addSubview(statusLabel)

        reconnectButton = UIButton(type: .system)
        reconnectButton.setTitle("Reconnect", for: .normal)
        reconnectButton.setTitleColor(AppTheme.uiGreen, for: .normal)
        reconnectButton.titleLabel?.font = UIFont.monospacedSystemFont(ofSize: 14, weight: .semibold)
        reconnectButton.addTarget(self, action: #selector(reconnectTapped), for: .touchUpInside)

        closeSessionButton = UIButton(type: .system)
        closeSessionButton.setTitle("Close", for: .normal)
        closeSessionButton.setTitleColor(AppTheme.uiRed, for: .normal)
        closeSessionButton.titleLabel?.font = UIFont.systemFont(ofSize: 14, weight: .medium)
        closeSessionButton.addTarget(self, action: #selector(closeSessionTapped), for: .touchUpInside)

        statusButtonStack = UIStackView(arrangedSubviews: [reconnectButton, closeSessionButton])
        statusButtonStack.axis = .horizontal
        statusButtonStack.spacing = 24
        statusButtonStack.alignment = .center
        statusButtonStack.translatesAutoresizingMaskIntoConstraints = false
        statusButtonStack.isHidden = true
        statusOverlay.addSubview(statusButtonStack)

        NSLayoutConstraint.activate([
            statusOverlay.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            statusOverlay.centerYAnchor.constraint(equalTo: view.centerYAnchor),
            statusOverlay.leadingAnchor.constraint(greaterThanOrEqualTo: view.leadingAnchor, constant: 40),
            statusOverlay.trailingAnchor.constraint(lessThanOrEqualTo: view.trailingAnchor, constant: -40),

            statusLabel.topAnchor.constraint(equalTo: statusOverlay.topAnchor, constant: 16),
            statusLabel.leadingAnchor.constraint(equalTo: statusOverlay.leadingAnchor, constant: 20),
            statusLabel.trailingAnchor.constraint(equalTo: statusOverlay.trailingAnchor, constant: -20),

            statusButtonStack.topAnchor.constraint(equalTo: statusLabel.bottomAnchor, constant: 12),
            statusButtonStack.centerXAnchor.constraint(equalTo: statusOverlay.centerXAnchor),
            statusButtonStack.bottomAnchor.constraint(equalTo: statusOverlay.bottomAnchor, constant: -14),
        ])
    }

    @objc private func reconnectTapped() {
        guard !isReconnecting, let onReconnect else { return }
        isReconnecting = true
        showConnectionStatus("Reconnecting…")
        let terminal = terminalView.getTerminal()
        let cols = terminal.cols, rows = terminal.rows
        Task { @MainActor [weak self] in
            do {
                let (channel, connection) = try await onReconnect(cols, rows)
                guard let self else { return }
                self.isReconnecting = false
                self.sshConnection = connection
                self.resumeSession(channel)
            } catch {
                guard let self else { return }
                self.isReconnecting = false
                self.showDisconnectedPrompt("Reconnect failed\n\(error.localizedDescription)")
            }
        }
    }

    /// Attaches a freshly opened shell to the existing terminal after a reconnect.
    private func resumeSession(_ channel: SSHTerminalChannel) {
        // The old session may have died inside vim/tmux/less: leave the alternate screen
        // and switch off mouse reporting, bracketed paste and application cursor/keypad
        // modes so the new shell starts from a sane terminal state.
        flushFeed()
        // Leaving the alternate screen also restores the saved cursor, which would jump
        // to the top of the screen and overwrite the scrollback — only do it when needed.
        let leaveAlternate = terminalView.getTerminal().isCurrentBufferAlternate ? "\u{1B}[?1049l" : ""
        // The scroll region is reset too (ESC[r homes the cursor, hence the save/restore).
        let reset = leaveAlternate + "\u{1B}7\u{1B}[r\u{1B}8"
            + "\u{1B}[?1000l\u{1B}[?1002l\u{1B}[?1003l\u{1B}[?1006l"
            + "\u{1B}[?2004l\u{1B}[?1l\u{1B}>\u{1B}[?25h\u{1B}[0m"
            + "\r\n\u{1B}[2m— reconnected —\u{1B}[0m\r\n"
        terminalView.feedBytes(Array(reset.utf8)[...])
        startSession(channel)
        keyboardProxy.becomeFirstResponder()
    }

    @objc private func closeSessionTapped() {
        userInitiatedDisconnect = true
        onConnectionClosed?()
    }

    // MARK: - Session Management

    func startSession(_ channel: SSHTerminalChannel) {
        userInitiatedDisconnect = false
        statusButtonStack?.isHidden = true
        self.sshTerminalChannel = channel
        sessionActive = true
        // A new channel knows nothing about the size we told the previous one.
        lastReportedSize = (0, 0)

        // Callbacks check they still belong to the current channel, so a late event
        // from a session that was replaced by a reconnect is ignored.
        channel.onData = { [weak self, weak channel] data in
            // SSHTerminalChannelHandler already dispatches to main.
            // Accumulate bytes and schedule a single flush rather than feeding
            // SwiftTerm once per packet (see flushFeed for rationale).
            guard let self, let channel, self.sshTerminalChannel === channel else { return }
            self.pendingFeed.append(contentsOf: data)
            if !self.feedPending {
                self.feedPending = true
                DispatchQueue.main.async { [weak self] in self?.flushFeed() }
            }
        }

        channel.onClose = { [weak self, weak channel] exitStatus in
            guard let self, let channel, self.sshTerminalChannel === channel else { return }
            self.handleConnectionClosed(exitStatus: exitStatus)
        }

        // Once the shell is fully ready, send the exact SwiftTerm-computed dimensions.
        // This corrects any mismatch between the estimated size used for the PTY open
        // and the actual view layout, which would otherwise cause readline's cursor
        // arithmetic to land on the wrong rows (garbled backspace/redraw).
        channel.onReady = { [weak self, weak channel] in
            guard let self, let channel, self.sshTerminalChannel === channel else { return }
            self.notifyTerminalSize()
            self.sendInitialDirectory()
            self.sendLoginCommands()
        }

        // Force layout so terminalView.bounds is accurate before forwarding size to SSH.
        view.layoutIfNeeded()
        notifyTerminalSize()

        UINotificationFeedbackGenerator().notificationOccurred(.success)
        showConnectionStatus("Connected")
        let generation = statusGeneration
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
            guard let self, self.statusGeneration == generation else { return }
            self.hideStatusOverlay()
        }
        updateIdleTimer()

        // The channel can die between openShell returning and the callbacks above being
        // installed, in which case its close notification went nowhere.
        if !channel.isActive {
            handleConnectionClosed(exitStatus: nil)
        }
    }

    private func flushFeed() {
        feedPending = false
        guard !pendingFeed.isEmpty else { return }
        // Swap out the buffer before feeding so any data that arrives during the
        // (synchronous) feed call starts a fresh accumulation cycle.
        let bytes = pendingFeed
        pendingFeed.removeAll(keepingCapacity: true)
        terminalView.feedBytes(bytes[...])
    }

    /// `exitStatus` is the remote shell's exit code, or nil when the link dropped
    /// without the server reporting one.
    private func handleConnectionClosed(exitStatus: Int?) {
        guard sessionActive else { return }
        sessionActive = false
        updateIdleTimer()
        flushFeed()
        if userInitiatedDisconnect || exitStatus == 0 {
            // Tapped Disconnect, or the shell ended normally (`exit`, Ctrl-D).
            onConnectionClosed?()
            return
        }
        if let exitStatus {
            showDisconnectedPrompt("Session ended (exit code \(exitStatus))")
        } else {
            showDisconnectedPrompt("Connection lost")
        }
    }

    private func showDisconnectedPrompt(_ message: String) {
        statusGeneration += 1
        statusLabel.text = message
        statusButtonStack.isHidden = false
        statusOverlay.alpha = 1
        statusOverlay.isHidden = false
        view.bringSubviewToFront(statusOverlay)
        UINotificationFeedbackGenerator().notificationOccurred(.warning)
    }

    private func sendInitialDirectory() {
        guard let dir = defaultDirectory, !dir.isEmpty else { return }
        sendString("cd \(shellQuote(dir))\r")
    }

    private func sendLoginCommands() {
        guard let commands = loginCommands, !commands.isEmpty else { return }
        // Small delay so the shell prompt is ready after cd
        let delay: TimeInterval = (defaultDirectory ?? "").isEmpty ? 0.3 : 0.8
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
            for line in commands.components(separatedBy: .newlines) {
                let trimmed = line.trimmingCharacters(in: .whitespaces)
                guard !trimmed.isEmpty else { continue }
                self?.sendString(trimmed + "\r")
            }
        }
    }

    private func shellQuote(_ path: String) -> String {
        "'" + path.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    // MARK: - Status Overlay Helpers

    func showConnectionStatus(_ message: String) {
        statusGeneration += 1
        statusLabel.text = message
        statusButtonStack?.isHidden = true
        statusOverlay.isHidden = false
        statusOverlay.alpha = 1
        view.bringSubviewToFront(statusOverlay)
    }

    func hideStatusOverlay() {
        UIView.animate(withDuration: 0.3) {
            self.statusOverlay.alpha = 0
        } completion: { _ in
            self.statusOverlay.isHidden = true
            self.statusOverlay.alpha = 1
        }
    }

    // MARK: - Terminal Sizing

    /// Sends a resize to the SSH server only when the dimensions have actually changed.
    /// Multiple callers (viewDidLayoutSubviews, onReady, sizeChanged delegate) all funnel
    /// through here; the guard prevents spamming the server with duplicate SIGWINCH signals
    /// that can cause garbled vim/tmux redraws.
    private func notifyTerminalSize() {
        guard let t = terminalView,
              t.bounds.width > 0, t.bounds.height > 0 else { return }
        let cols = t.getTerminal().cols
        let rows = t.getTerminal().rows
        guard cols > 0, rows > 0 else { return }
        guard cols != lastReportedSize.cols || rows != lastReportedSize.rows else { return }
        lastReportedSize = (cols, rows)
        sshTerminalChannel?.resize(cols: cols, rows: rows)
    }

    // MARK: - File Upload

    @objc private func uploadTapped() {
        let directory = SFTPClient.normalizedRemoteDirectory(uploadPath)
        let destination = directory.isEmpty ? "the home folder" : directory + "/"
        let sheet = UIAlertController(title: "Upload File", message: "Choose a file to upload to \(destination)", preferredStyle: .actionSheet)

        sheet.addAction(UIAlertAction(title: "Photos & Videos", style: .default) { [weak self] _ in
            self?.showPhotoPicker()
        })
        sheet.addAction(UIAlertAction(title: "Files", style: .default) { [weak self] _ in
            self?.showDocumentPicker()
        })
        sheet.addAction(UIAlertAction(title: "Cancel", style: .cancel))

        if let popover = sheet.popoverPresentationController {
            popover.sourceView = headerBar
            popover.sourceRect = CGRect(x: 30, y: headerBar.bounds.maxY, width: 0, height: 0)
            popover.permittedArrowDirections = .up
        }
        present(sheet, animated: true)
    }

    private func showPhotoPicker() {
        var config = PHPickerConfiguration()
        config.selectionLimit = 0
        config.filter = .any(of: [.images, .videos])
        let picker = PHPickerViewController(configuration: config)
        picker.delegate = self
        present(picker, animated: true)
    }

    private func showDocumentPicker() {
        let types: [UTType] = [.item]
        let picker = UIDocumentPickerViewController(forOpeningContentTypes: types, asCopy: true)
        picker.delegate = self
        picker.allowsMultipleSelection = true
        present(picker, animated: true)
    }

    private func uploadFiles(_ urls: [URL]) {
        guard let conn = sshConnection, !urls.isEmpty else { return }

        uploadProgressView?.isHidden = false
        uploadProgressView?.setProgress(0, animated: false)
        uploadStatusLabel?.isHidden = false

        Task {
            do {
                let sftp = try await conn.openSFTP()

                // Ensure upload directory exists (SFTP paths are relative to the home
                // folder and "~" isn't expanded, hence the normalization).
                let directory = SFTPClient.normalizedRemoteDirectory(uploadPath)
                try await sftp.makeDirectories(directory)

                for (i, url) in urls.enumerated() {
                    let fileName = url.lastPathComponent
                    let remotePath = SFTPClient.remotePath(directory: directory, filename: fileName)

                    await MainActor.run {
                        uploadStatusLabel?.text = "\(i + 1)/\(urls.count): \(fileName)"
                    }

                    try await sftp.upload(localURL: url, remotePath: remotePath) { [weak self] fraction in
                        let overall = (Double(i) + fraction) / Double(urls.count)
                        self?.uploadProgressView?.setProgress(Float(overall), animated: true)
                    }
                }

                await sftp.close()

                await MainActor.run {
                    uploadProgressView?.setProgress(1.0, animated: true)
                    uploadStatusLabel?.text = "\(urls.count) file\(urls.count == 1 ? "" : "s") uploaded"
                    UINotificationFeedbackGenerator().notificationOccurred(.success)
                }

                // Auto-hide after delay
                try? await Task.sleep(nanoseconds: 2_500_000_000)
                await MainActor.run {
                    UIView.animate(withDuration: 0.3) {
                        self.uploadProgressView?.alpha = 0
                        self.uploadStatusLabel?.alpha = 0
                    } completion: { _ in
                        self.uploadProgressView?.isHidden = true
                        self.uploadProgressView?.alpha = 1
                        self.uploadProgressView?.setProgress(0, animated: false)
                        self.uploadStatusLabel?.isHidden = true
                        self.uploadStatusLabel?.alpha = 1
                        self.uploadStatusLabel?.text = nil
                    }
                }
            } catch {
                await MainActor.run {
                    uploadProgressView?.isHidden = true
                    uploadStatusLabel?.isHidden = true
                    showUploadError(error)
                }
            }

            // Clean up temporary files from document picker (asCopy: true) and the
            // per-item folders created for photo picker copies.
            for url in urls {
                try? FileManager.default.removeItem(at: url)
                let folder = url.deletingLastPathComponent()
                if folder.lastPathComponent.hasPrefix(Self.photoTempPrefix) {
                    try? FileManager.default.removeItem(at: folder)
                }
            }
        }
    }

    private func showUploadError(_ error: Error) {
        let alert = UIAlertController(
            title: "Upload Failed",
            message: error.localizedDescription,
            preferredStyle: .alert
        )
        alert.addAction(UIAlertAction(title: "OK", style: .default))
        present(alert, animated: true)
        UINotificationFeedbackGenerator().notificationOccurred(.error)
    }

    // MARK: - Custom Input Panels (tmux / snippets)

    private func showTmuxPanel() {
        if tmuxPanel == nil {
            let panel = TmuxPanelInputView()
            panel.onKeyPressed = { [weak self] sequence in
                self?.sendString(sequence)
            }
            panel.applicationCursorKeys = { [weak self] in
                self?.terminalView.getTerminal().applicationCursor ?? false
            }
            panel.onClose = { [weak self] in
                self?.hideCustomInputView()
            }
            tmuxPanel = panel
        }
        showCustomInputView(tmuxPanel)
    }

    private func showSnippetPanel() {
        let panel = SnippetPanelInputView()
        panel.snippets = SnippetStore.load()
        panel.onSnippet = { [weak self] command in
            var payload = command
            if !payload.hasSuffix("\r") && !payload.hasSuffix("\n") {
                payload += "\r"
            } else {
                payload = payload.replacingOccurrences(of: "\n", with: "\r")
            }
            self?.sendString(payload)
        }
        panel.onClose = { [weak self] in
            self?.hideCustomInputView()
        }
        snippetPanel = panel
        showCustomInputView(panel)
    }

    /// Swaps the keyboard proxy's inputView to a custom panel (or back to the
    /// system keyboard when `view` is nil).
    private func showCustomInputView(_ view: UIView?) {
        keyboardProxy.setInputView(view)
        keyboardProxy.reloadInputViews()
    }

    /// Dismisses any custom input panel and returns to the system keyboard.
    /// Clears the cached panel references so stale state can't leak across sessions.
    private func hideCustomInputView() {
        tmuxPanel = nil
        snippetPanel = nil
        keyboardProxy.setInputView(nil)
        keyboardProxy.reloadInputViews()
    }

    // MARK: - Input Helpers

    private func sendString(_ string: String) {
        sshTerminalChannel?.send(Data(string.utf8))
    }

    // MARK: - Paste / Copy

    /// Sends pasted text the way a terminal emulator should. Line breaks become CR, and
    /// when the remote program enabled bracketed paste (bash/zsh/fish prompts, vim) the
    /// text is wrapped in the paste markers so nothing runs until the user presses Return.
    /// Without bracketed paste every line break would execute immediately, so a
    /// multi-line paste asks first.
    private func pasteText(_ raw: String) {
        let text = raw
            .replacingOccurrences(of: "\r\n", with: "\r")
            .replacingOccurrences(of: "\n", with: "\r")
        guard !text.isEmpty else { return }

        if terminalView.getTerminal().bracketedPasteMode {
            // Drop any embedded end marker so pasted text can't break out of the bracket.
            let body = text.replacingOccurrences(of: "\u{1B}[201~", with: "")
            sendString("\u{1B}[200~" + body + "\u{1B}[201~")
            return
        }

        // A single line: paste it without the trailing line break, leaving Return to the user.
        let line = text.hasSuffix("\r") ? String(text.dropLast()) : text
        guard line.contains("\r") else {
            sendString(line)
            return
        }

        let count = line.components(separatedBy: "\r").count
        let alert = UIAlertController(
            title: "Paste \(count) lines?",
            message: "Each line will run as soon as it is pasted.",
            preferredStyle: .alert
        )
        alert.addAction(UIAlertAction(title: "Cancel", style: .cancel) { [weak self] _ in
            self?.keyboardProxy.becomeFirstResponder()
        })
        alert.addAction(UIAlertAction(title: "Paste", style: .default) { [weak self] _ in
            self?.sendString(text)
            self?.keyboardProxy.becomeFirstResponder()
        })
        present(alert, animated: true)
    }

    /// Everything in the current buffer, scrollback included, without the blank
    /// lines below the last line of output.
    private func bufferText() -> String {
        let data = terminalView.getTerminal().getBufferAsData()
        var lines = String(decoding: data, as: UTF8.self).components(separatedBy: "\n")
        while let last = lines.last, last.trimmingCharacters(in: .whitespaces).isEmpty {
            lines.removeLast()
        }
        return lines.joined(separator: "\n")
    }
}

// MARK: - TerminalViewDelegate

extension TerminalViewController: TerminalViewDelegate {

    func send(source: TerminalView, data: ArraySlice<UInt8>) {
        sshTerminalChannel?.send(Data(data))
    }

    func sizeChanged(source: TerminalView, newCols: Int, newRows: Int) {
        // Route through the deduplicating helper — SwiftTerm fires sizeChanged even
        // when the new dimensions are identical to the previous ones (e.g. on every
        // redraw in some builds), so guard against redundant SIGWINCH signals.
        guard newCols != lastReportedSize.cols || newRows != lastReportedSize.rows else { return }
        lastReportedSize = (newCols, newRows)
        sshTerminalChannel?.resize(cols: newCols, rows: newRows)
        // Note: do NOT call changeHistorySize here — it triggers terminal.refresh()
        // re-entrantly while SwiftTerm is mid-setup, corrupting the display buffer.
        // The 5000-line capacity set at init survives all normal resizes because
        // Buffer.resize() preserves buffer.scrollback.
    }

    func setTerminalTitle(source: TerminalView, title: String) {
        DispatchQueue.main.async {
            self.headerTitleLabel?.text = title.isEmpty ? self.hostTitle : title
        }
    }

    func hostCurrentDirectoryUpdate(source: TerminalView, directory: String?) {}

    func requestOpenLink(source: TerminalView, link: String, params: [String: String]) {
        guard let url = URL(string: link) else { return }
        UIApplication.shared.open(url)
    }

    func scrolled(source: TerminalView, position: Double) {
        updateScrollButton()
    }

    func bell(source: TerminalView) {
        // A light tap: shells ring the bell on every failed tab-completion.
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
    }

    func clipboardCopy(source: TerminalView, content: Data) {
        if let string = String(data: content, encoding: .utf8) {
            UIPasteboard.general.string = string
        }
    }

    func iTermContent(source: TerminalView, content: ArraySlice<UInt8>) {}

    func rangeChanged(source: TerminalView, startY: Int, endY: Int) {}
}

// MARK: - UIEditMenuInteractionDelegate

extension TerminalViewController: UIEditMenuInteractionDelegate {

    func editMenuInteraction(
        _ interaction: UIEditMenuInteraction,
        menuFor configuration: UIEditMenuConfiguration,
        suggestedActions: [UIMenuElement]
    ) -> UIMenu? {
        var actions: [UIMenuElement] = []

        // Paste: the system paste command, handled by SSHTerminalView.paste(_:). The
        // clipboard itself isn't read here — that would trigger the "Allow Paste" prompt
        // every time the menu opens.
        if UIPasteboard.general.hasStrings {
            actions.append(UICommand(
                title: "Paste",
                image: UIImage(systemName: "doc.on.clipboard"),
                action: #selector(UIResponderStandardEditActions.paste(_:))
            ))
        }

        // Copy: copy whatever SwiftTerm has selected (e.g. from a prior drag-select)
        if let selected = terminalView.getSelection(), !selected.isEmpty {
            actions.append(UIAction(title: "Copy", image: UIImage(systemName: "doc.on.doc")) { _ in
                UIPasteboard.general.string = selected
            })
        }

        // Copy All: the whole session output including scrollback
        actions.append(UIAction(title: "Copy All", image: UIImage(systemName: "doc.on.doc.fill")) { [weak self] _ in
            guard let text = self?.bufferText(), !text.isEmpty else { return }
            UIPasteboard.general.string = text
            UINotificationFeedbackGenerator().notificationOccurred(.success)
        })

        return UIMenu(children: actions)
    }
}

// MARK: - Debug Testing (DEBUG builds only)

#if DEBUG
extension TerminalViewController {

    func setupDebugGesture() {
        let tap = UITapGestureRecognizer(target: self, action: #selector(showDebugMenu))
        tap.numberOfTapsRequired = 3
        terminalView.addGestureRecognizer(tap)
    }

    @objc private func showDebugMenu() {
        let alert = UIAlertController(title: "Debug Terminal", message: "Feed test sequences directly to the terminal view (no SSH needed)", preferredStyle: .actionSheet)

        alert.addAction(UIAlertAction(title: "Test: Backspace Display", style: .default) { [weak self] _ in
            self?.debugTestBackspace()
        })
        alert.addAction(UIAlertAction(title: "Test: Alternate Screen (vim/tmux)", style: .default) { [weak self] _ in
            self?.debugTestAlternateScreen()
        })
        alert.addAction(UIAlertAction(title: "Test: In-Place Cursor Edit", style: .default) { [weak self] _ in
            self?.debugTestCursorEdit()
        })
        alert.addAction(UIAlertAction(title: "Test: Rapid Feed", style: .default) { [weak self] _ in
            self?.debugTestRapidFeed()
        })
        alert.addAction(UIAlertAction(title: "Clear Screen", style: .destructive) { [weak self] _ in
            self?.debugFeed("\u{1b}[2J\u{1b}[H")
        })
        alert.addAction(UIAlertAction(title: "Cancel", style: .cancel))

        if let popover = alert.popoverPresentationController {
            popover.sourceView = terminalView
            popover.sourceRect = CGRect(x: terminalView.bounds.midX, y: terminalView.bounds.midY, width: 0, height: 0)
            popover.permittedArrowDirections = []
        }
        present(alert, animated: true)
    }

    private func debugFeed(_ string: String) {
        let bytes = Array(string.utf8)
        terminalView.feedBytes(bytes[...])
    }

    /// Simulates: type "hello", server echoes "hello", user backspaces twice,
    /// server responds with BS-SP-BS twice. Display must show "hel" with no ghost chars.
    private func debugTestBackspace() {
        debugFeed("\u{1b}[2J\u{1b}[H")   // clear screen, home
        debugFeed("=== Backspace Display Test ===\r\n")
        debugFeed("Feeding: hello + 2x (BS SP BS)\r\n")
        debugFeed("Expected: cursor at 'o', display shows 'hel__'\r\n\r\n")
        debugFeed("$ hello")
        // Simulate server backspace echo: ESC[K would erase to EOL,
        // but most shells send the classic BS-SPACE-BS sequence per character
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { [weak self] in
            self?.debugFeed("\u{08} \u{08}")   // erase 'o'
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { [weak self] in
            self?.debugFeed("\u{08} \u{08}")   // erase second 'l'
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { [weak self] in
            self?.debugFeed("\r\n\r\nPASS if 'hel' is visible and 'lo' is erased.\r\n")
        }
    }

    /// Simulates entering/exiting the alternate screen buffer (like vim/tmux).
    /// The normal screen content must reappear cleanly after exit.
    private func debugTestAlternateScreen() {
        debugFeed("\u{1b}[2J\u{1b}[H")
        debugFeed("=== Alternate Screen Test ===\r\n")
        debugFeed("Normal screen line 1\r\nNormal screen line 2\r\n")
        debugFeed("Switching to alternate buffer in 1s...\r\n")

        DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak self] in
            // smcup: switch to alternate screen
            self?.debugFeed("\u{1b}[?1049h\u{1b}[2J\u{1b}[H")
            self?.debugFeed("*** ALTERNATE SCREEN ***\r\n")
            self?.debugFeed("Previous output should NOT be visible here.\r\n")
            self?.debugFeed("Restoring normal screen in 2s...\r\n")
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 3.0) { [weak self] in
            // rmcup: restore normal screen
            self?.debugFeed("\u{1b}[?1049l")
            self?.debugFeed("\r\nPASS if normal screen text is visible again.\r\n")
        }
    }

    /// Types "AAAAA", moves cursor 3 left, overwrites with "BBB".
    /// Display must show "AABBB" with no leftover 'A' characters.
    private func debugTestCursorEdit() {
        debugFeed("\u{1b}[2J\u{1b}[H")
        debugFeed("=== Cursor Edit Test ===\r\n")
        debugFeed("Feed 'AAAAA', cursor left 3, feed 'BBB'\r\n")
        debugFeed("Expected: AABBB\r\n\r\n")
        debugFeed("$ AAAAA")
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
            self?.debugFeed("\u{1b}[3D")   // cursor left 3
            self?.debugFeed("BBB")          // overwrite positions 3,4,5
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak self] in
            self?.debugFeed("\r\n\r\nPASS if line shows '$ AABBB' (no stray A's).\r\n")
        }
    }

    /// Fires 50 rapid feed calls to stress-test the display update pipeline.
    private func debugTestRapidFeed() {
        debugFeed("\u{1b}[2J\u{1b}[H")
        debugFeed("=== Rapid Feed Test ===\r\n")
        for i in 1...50 {
            let delay = Double(i) * 0.02
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
                self?.debugFeed("Line \(i): " + String(repeating: "x", count: 40) + "\r\n")
            }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
            self?.debugFeed("\r\nPASS if all 50 lines are visible without gaps.\r\n")
        }
    }
}
#endif

// MARK: - PHPickerViewControllerDelegate

extension TerminalViewController: PHPickerViewControllerDelegate {

    /// Name prefix of the per-item temp folders holding photo picker copies.
    fileprivate static let photoTempPrefix = "mobilessh-upload-"

    func picker(_ picker: PHPickerViewController, didFinishPicking results: [PHPickerResult]) {
        dismiss(animated: true)
        guard !results.isEmpty else { return }

        Task {
            var urls: [URL] = []
            for result in results {
                let provider = result.itemProvider

                // Try loading as a file representation (works for photos and videos)
                if let url = await loadFileRepresentation(from: provider) {
                    urls.append(url)
                }
            }
            if !urls.isEmpty {
                uploadFiles(urls)
            }
        }
    }

    /// Load a PHPickerResult's item as a temporary file URL.
    private func loadFileRepresentation(from provider: NSItemProvider) async -> URL? {
        // Prefer movie, then image
        let types: [UTType] = [.movie, .image]
        for type in types {
            if provider.hasItemConformingToTypeIdentifier(type.identifier) {
                return await withCheckedContinuation { cont in
                    provider.loadFileRepresentation(forTypeIdentifier: type.identifier) { url, _ in
                        guard let url else {
                            cont.resume(returning: nil)
                            return
                        }
                        // Copy to a temporary location (the provided URL is deleted after this
                        // callback). Each copy gets its own folder so it can keep the photo's
                        // real name (IMG_1234.HEIC) — that name is what lands on the server.
                        let folder = FileManager.default.temporaryDirectory
                            .appendingPathComponent(Self.photoTempPrefix + UUID().uuidString)
                        let base = provider.suggestedName.flatMap { $0.isEmpty ? nil : $0 }
                            ?? url.deletingPathExtension().lastPathComponent
                        var tmp = folder.appendingPathComponent(base.replacingOccurrences(of: "/", with: "_"))
                        if !url.pathExtension.isEmpty, tmp.pathExtension.lowercased() != url.pathExtension.lowercased() {
                            tmp = tmp.appendingPathExtension(url.pathExtension)
                        }
                        do {
                            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                            try FileManager.default.copyItem(at: url, to: tmp)
                            cont.resume(returning: tmp)
                        } catch {
                            cont.resume(returning: nil)
                        }
                    }
                }
            }
        }
        return nil
    }
}

// MARK: - UIDocumentPickerDelegate

extension TerminalViewController: UIDocumentPickerDelegate {

    func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
        guard !urls.isEmpty else { return }
        uploadFiles(urls)
    }
}
