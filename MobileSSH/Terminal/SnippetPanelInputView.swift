import UIKit

// MARK: - SnippetPanelInputView
//
// A UIInputView that replaces the software keyboard when the snippets button is
// tapped. Presents the user's saved command snippets (SnippetStore) as one-tap
// rows; tapping a row sends the command to the remote shell. The "Done" button
// (and onClose) return the system keyboard via TerminalViewController.

final class SnippetPanelInputView: UIInputView {

    var onSnippet: ((String) -> Void)?
    var onClose: (() -> Void)?

    var snippets: [CommandSnippet] = [] {
        didSet { rebuild() }
    }

    // Geometry
    private let closeH: CGFloat = 40
    private let padH: CGFloat = 12
    private let padV: CGFloat = 10
    private let rowGap: CGFloat = 6

    private var listStack: UIStackView?

    static func preferredHeight() -> CGFloat { 260 }

    init() {
        super.init(frame: CGRect(x: 0, y: 0, width: 320, height: Self.preferredHeight()),
                   inputViewStyle: .keyboard)
        allowsSelfSizing = true
        overrideUserInterfaceStyle = .dark
        setup()
    }

    required init?(coder: NSCoder) { fatalError() }

    // MARK: - Setup

    private func setup() {
        backgroundColor = AppTheme.uiBg2

        // ── Header row ────────────────────────────────────────────────────
        let titleLbl = UILabel()
        titleLbl.text = "Snippets"
        titleLbl.font = UIFont.systemFont(ofSize: 12, weight: .semibold)
        titleLbl.textColor = AppTheme.uiMuted
        titleLbl.translatesAutoresizingMaskIntoConstraints = false

        let doneBtn = UIButton(type: .system)
        doneBtn.setTitle("Done", for: .normal)
        doneBtn.setTitleColor(AppTheme.uiGreen, for: .normal)
        doneBtn.titleLabel?.font = UIFont.systemFont(ofSize: 14, weight: .medium)
        doneBtn.translatesAutoresizingMaskIntoConstraints = false
        doneBtn.addTarget(self, action: #selector(closeTapped), for: .touchUpInside)

        let header = UIView()
        header.translatesAutoresizingMaskIntoConstraints = false
        header.addSubview(titleLbl)
        header.addSubview(doneBtn)
        addSubview(header)

        let headerSep = UIView()
        headerSep.backgroundColor = AppTheme.uiBorder
        headerSep.translatesAutoresizingMaskIntoConstraints = false
        addSubview(headerSep)

        // ── Scrollable list ───────────────────────────────────────────────
        let scroll = UIScrollView()
        scroll.translatesAutoresizingMaskIntoConstraints = false
        scroll.showsVerticalScrollIndicator = true
        scroll.alwaysBounceVertical = true
        addSubview(scroll)

        let stack = UIStackView()
        stack.axis = .vertical
        stack.spacing = rowGap
        stack.translatesAutoresizingMaskIntoConstraints = false
        scroll.addSubview(stack)
        listStack = stack

        NSLayoutConstraint.activate([
            header.topAnchor.constraint(equalTo: topAnchor),
            header.leadingAnchor.constraint(equalTo: leadingAnchor),
            header.trailingAnchor.constraint(equalTo: trailingAnchor),
            header.heightAnchor.constraint(equalToConstant: closeH),

            titleLbl.centerXAnchor.constraint(equalTo: header.centerXAnchor),
            titleLbl.centerYAnchor.constraint(equalTo: header.centerYAnchor),

            doneBtn.centerYAnchor.constraint(equalTo: header.centerYAnchor),
            doneBtn.trailingAnchor.constraint(equalTo: header.trailingAnchor, constant: -12),

            headerSep.topAnchor.constraint(equalTo: header.bottomAnchor),
            headerSep.leadingAnchor.constraint(equalTo: leadingAnchor),
            headerSep.trailingAnchor.constraint(equalTo: trailingAnchor),
            headerSep.heightAnchor.constraint(equalToConstant: 0.5),

            scroll.topAnchor.constraint(equalTo: headerSep.bottomAnchor, constant: padV),
            scroll.leadingAnchor.constraint(equalTo: leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: trailingAnchor),
            scroll.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -padV),

            stack.topAnchor.constraint(equalTo: scroll.contentLayoutGuide.topAnchor),
            stack.bottomAnchor.constraint(equalTo: scroll.contentLayoutGuide.bottomAnchor),
            stack.leadingAnchor.constraint(equalTo: scroll.contentLayoutGuide.leadingAnchor, constant: padH),
            stack.trailingAnchor.constraint(equalTo: scroll.contentLayoutGuide.trailingAnchor, constant: -padH),
            stack.widthAnchor.constraint(equalTo: scroll.frameLayoutGuide.widthAnchor, constant: -2 * padH),
        ])

        rebuild()
    }

    // MARK: - Rows

    private func rebuild() {
        guard let stack = listStack else { return }
        stack.arrangedSubviews.forEach { $0.removeFromSuperview() }

        if snippets.isEmpty {
            let empty = UILabel()
            empty.text = "No snippets yet.\nAdd them in Settings → Snippets."
            empty.font = UIFont.systemFont(ofSize: 13)
            empty.textColor = AppTheme.uiMuted
            empty.numberOfLines = 0
            empty.textAlignment = .center
            stack.addArrangedSubview(empty)
            return
        }

        for snippet in snippets {
            stack.addArrangedSubview(makeRow(snippet))
        }
    }

    private func makeRow(_ snippet: CommandSnippet) -> UIButton {
        let btn = UIButton(type: .custom)
        btn.backgroundColor = AppTheme.uiBg3
        btn.layer.cornerRadius = 6
        btn.contentHorizontalAlignment = .left
        btn.contentEdgeInsets = UIEdgeInsets(top: 8, left: 12, bottom: 8, right: 12)

        // Two-line title: snippet title (white, semibold) over command (muted, mono).
        let title = NSMutableAttributedString(
            string: snippet.title + "\n",
            attributes: [
                .font: UIFont.monospacedSystemFont(ofSize: 14, weight: .semibold),
                .foregroundColor: AppTheme.uiWhite,
            ]
        )
        title.append(NSAttributedString(
            string: snippet.command,
            attributes: [
                .font: UIFont.monospacedSystemFont(ofSize: 12, weight: .regular),
                .foregroundColor: AppTheme.uiMuted,
            ]
        ))
        btn.setAttributedTitle(title, for: .normal)
        btn.titleLabel?.numberOfLines = 0
        btn.titleLabel?.lineBreakMode = .byTruncatingTail

        btn.accessibilityLabel = snippet.title
        btn.accessibilityHint = snippet.command

        btn.addAction(UIAction { [weak self] _ in
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
            self?.onSnippet?(snippet.command)
        }, for: .touchUpInside)

        return btn
    }

    // MARK: - Actions

    @objc private func closeTapped() {
        onClose?()
    }

    // MARK: - Sizing

    override var intrinsicContentSize: CGSize {
        CGSize(width: UIView.noIntrinsicMetric,
               height: Self.preferredHeight() + safeAreaInsets.bottom)
    }

    override func safeAreaInsetsDidChange() {
        super.safeAreaInsetsDidChange()
        invalidateIntrinsicContentSize()
    }
}
