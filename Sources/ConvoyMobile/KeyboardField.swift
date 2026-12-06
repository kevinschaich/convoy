import UIKit

/// Brings up the on-screen keyboard and types what is typed on it on the Mac. A row above it has the
/// keys the on-screen keyboard lacks: Escape, Tab, Control, Option and Command, and the arrows. A
/// modifier tapped there applies to the next key, so ⌘ then C copies on the Mac.
final class KeyboardField: UIView, UIKeyInput {
    var onInput: ((InputEvent) -> Void)?
    /// A hardware keyboard's keys while this has them, passed on as the picture would.
    var onPresses: ((Set<UIPress>, Bool) -> Bool)?
    var onHide: (() -> Void)?

    private var armedModifiers: UInt64 = 0 {
        didSet { updateModifierButtons() }
    }
    private var modifierButtons: [(flag: UInt64, button: UIButton)] = []
    private lazy var accessory = makeAccessory()

    // MARK: UIKeyInput

    var autocorrectionType: UITextAutocorrectionType = .no
    var autocapitalizationType: UITextAutocapitalizationType = .none
    var spellCheckingType: UITextSpellCheckingType = .no
    var smartQuotesType: UITextSmartQuotesType = .no
    var smartDashesType: UITextSmartDashesType = .no
    var smartInsertDeleteType: UITextSmartInsertDeleteType = .no
    var keyboardAppearance: UIKeyboardAppearance = .dark
    var inlinePredictionType: UITextInlinePredictionType = .no

    override var canBecomeFirstResponder: Bool { true }
    override var inputAccessoryView: UIView? { accessory }

    var hasText: Bool { true }

    func insertText(_ text: String) {
        if text == "\n" {
            press(MacKeys.returnKey)
            return
        }
        if armedModifiers != 0, text.count == 1, let character = text.first, let code = MacKeys.code(for: character) {
            press(code)
            return
        }
        var input = InputEvent(kind: .text)
        input.text = text
        onInput?(input)
    }

    func deleteBackward() {
        press(MacKeys.delete)
    }

    override func pressesBegan(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        if onPresses?(presses, true) != true { super.pressesBegan(presses, with: event) }
    }

    override func pressesEnded(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        if onPresses?(presses, false) != true { super.pressesEnded(presses, with: event) }
    }

    /// Presses and lets go of a key, with any modifiers tapped beforehand, which are then let go.
    private func press(_ code: Int) {
        let flags = armedModifiers
        if flags != 0 { sendFlags(flags) }
        for kind in [InputEvent.Kind.keyDown, .keyUp] {
            var input = InputEvent(kind: kind)
            input.keyCode = code
            input.flags = flags
            onInput?(input)
        }
        if flags != 0 {
            sendFlags(0)
            armedModifiers = 0
        }
    }

    private func sendFlags(_ flags: UInt64) {
        var input = InputEvent(kind: .flagsChanged)
        input.keyCode = 0x37
        input.flags = flags
        onInput?(input)
    }

    // MARK: the row of keys

    private func makeAccessory() -> UIView {
        let bar = UIInputView(frame: CGRect(x: 0, y: 0, width: 100, height: 48), inputViewStyle: .keyboard)
        bar.allowsSelfSizing = true
        var keys: [UIView] = [
            keyButton("esc") { [weak self] in self?.press(MacKeys.escape) },
            keyButton("tab") { [weak self] in self?.press(MacKeys.tab) },
        ]
        for (title, flag) in [("⌃", MacKeys.control), ("⌥", MacKeys.option), ("⌘", MacKeys.command), ("⇧", MacKeys.shift)] {
            let button = keyButton(title) { [weak self] in
                guard let self else { return }
                self.armedModifiers ^= flag
            }
            modifierButtons.append((flag, button))
            keys.append(button)
        }
        for (symbol, code) in [
            ("arrow.left", MacKeys.leftArrow), ("arrow.down", MacKeys.downArrow), ("arrow.up", MacKeys.upArrow),
            ("arrow.right", MacKeys.rightArrow),
        ] {
            keys.append(keyButton(symbol: symbol) { [weak self] in self?.press(code) })
        }
        let hide = keyButton(symbol: "keyboard.chevron.compact.down") { [weak self] in self?.onHide?() }

        let row = UIStackView(arrangedSubviews: keys)
        row.spacing = 6
        row.distribution = .fillEqually
        let line = UIStackView(arrangedSubviews: [row, hide])
        line.spacing = 10
        line.translatesAutoresizingMaskIntoConstraints = false
        bar.addSubview(line)
        NSLayoutConstraint.activate([
            line.leadingAnchor.constraint(equalTo: bar.layoutMarginsGuide.leadingAnchor),
            line.trailingAnchor.constraint(equalTo: bar.layoutMarginsGuide.trailingAnchor),
            line.topAnchor.constraint(equalTo: bar.topAnchor, constant: 6),
            line.bottomAnchor.constraint(equalTo: bar.bottomAnchor, constant: -6),
            hide.widthAnchor.constraint(equalToConstant: 44),
        ])
        return bar
    }

    private func keyButton(_ title: String? = nil, symbol: String? = nil, action: @escaping () -> Void) -> UIButton {
        var configuration = Glass.button()
        configuration.cornerStyle = .medium
        configuration.baseForegroundColor = .label
        if let title {
            configuration.attributedTitle = AttributedString(
                title, attributes: AttributeContainer([.font: UIFont.systemFont(ofSize: 15, weight: .medium)]))
        }
        if let symbol {
            configuration.image = UIImage(
                systemName: symbol, withConfiguration: UIImage.SymbolConfiguration(pointSize: 14, weight: .medium))
        }
        configuration.contentInsets = NSDirectionalEdgeInsets(top: 6, leading: 2, bottom: 6, trailing: 2)
        let button = UIButton(configuration: configuration, primaryAction: UIAction { _ in action() })
        button.accessibilityLabel = title ?? symbol
        return button
    }

    private func updateModifierButtons() {
        for (flag, button) in modifierButtons {
            var configuration = button.configuration
            configuration?.baseBackgroundColor = armedModifiers & flag != 0 ? .tintColor : nil
            configuration?.baseForegroundColor = armedModifiers & flag != 0 ? .white : .label
            button.configuration = configuration
        }
    }
}
