import SwiftUI
import UIKit

/// Eingabeansicht mit Tastenklick (UIDevice.playInputClick).
final class KeyboardInputView: UIInputView, UIInputViewAudioFeedback {
    var enableInputClicksWhenVisible: Bool { true }
}

/// „Whisper Tastatur“ – deutsche QWERTZ-Tastatur mit Whisper-Diktat über die App.
final class KeyboardViewController: UIInputViewController {
    private let model = KeyboardModel()
    private var hosting: UIHostingController<KeyboardRootView>?
    private var heightConstraint: NSLayoutConstraint?

    override func loadView() {
        let input = KeyboardInputView(frame: CGRect(x: 0, y: 0, width: 390, height: 260), inputViewStyle: .keyboard)
        input.allowsSelfSizing = true
        inputView = input
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        model.controller = self
        KeyboardModel.current = self.model
        Self.registerDarwinObservers()

        let host = UIHostingController(rootView: KeyboardRootView(model: model))
        host.view.backgroundColor = .clear
        host.sizingOptions = []
        host.safeAreaRegions = []
        addChild(host)
        host.view.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(host.view)
        NSLayoutConstraint.activate([
            host.view.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            host.view.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            host.view.topAnchor.constraint(equalTo: view.topAnchor),
            host.view.bottomAnchor.constraint(equalTo: view.bottomAnchor),
        ])
        host.didMove(toParent: self)
        hosting = host

        let height = view.heightAnchor.constraint(equalToConstant: Self.height(for: view.bounds.size))
        height.priority = UILayoutPriority(999)
        height.isActive = true
        heightConstraint = height

        registerForTraitChanges([UITraitUserInterfaceStyle.self]) { (vc: KeyboardViewController, _) in
            vc.updateAppearance()
        }

        Task { [weak self] in
            guard let self else { return }
            let lexicon = await self.requestSupplementaryLexicon()
            let entries = lexicon.entries.map { ($0.userInput, $0.documentText) }
            self.model.suggester.setLexicon(entries)
        }
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        KeyboardModel.current = model
        syncState()
        model.checkSessionAfterAppear()
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        if model.dictation == .opening { model.stopPolling() }
    }

    override func viewWillLayoutSubviews() {
        super.viewWillLayoutSubviews()
        let h = Self.height(for: view.window?.bounds.size ?? view.bounds.size)
        if heightConstraint?.constant != h { heightConstraint?.constant = h }
    }

    /// Hochformat: 4 Tastenreihen + Vorschlagsleiste; Querformat flacher.
    static func height(for size: CGSize) -> CGFloat {
        size.width > size.height ? 200 : 268
    }

    override func textWillChange(_ textInput: (any UITextInput)?) {
        super.textWillChange(textInput)
    }

    override func textDidChange(_ textInput: (any UITextInput)?) {
        super.textDidChange(textInput)
        syncState()
    }

    private func syncState() {
        model.hasFullAccess = hasFullAccess
        model.showsGlobe = needsInputModeSwitchKey
        updateAppearance()
        model.refresh()
    }

    private func updateAppearance() {
        switch textDocumentProxy.keyboardAppearance ?? .default {
        case .dark: model.isDark = true
        case .light: model.isDark = false
        default: model.isDark = traitCollection.userInterfaceStyle == .dark
        }
    }

    // MARK: App öffnen (Tastatur-Erweiterungen haben kein UIApplication.shared)

    /// Sucht in der Responder-Kette das UIApplication-Objekt und ruft `openURL:options:completionHandler:` auf.
    @discardableResult
    func openContainingApp(_ url: URL) -> Bool {
        // Tastaturen dürfen keine URLs öffnen; der übliche Weg führt über die Responder-Kette.
        // Wichtig: UIScene und UIApplication haben dieselbe Selector-Signatur, aber
        // unterschiedliche Options-Typen (UISceneOpenExternalURLOptions vs. NSDictionary).
        // Die Szene bekommt daher `nil`, die Application ein leeres Dictionary.
        let selector = NSSelectorFromString("openURL:options:completionHandler:")
        typealias OpenURL = @convention(c) (AnyObject, Selector, NSURL, AnyObject?, AnyObject?) -> Void
        var responder: UIResponder? = self
        var scene: UIResponder?
        while let current = responder {
            if current is UIApplication, current.responds(to: selector),
               let imp = current.method(for: selector) {
                unsafeBitCast(imp, to: OpenURL.self)(current, selector, url as NSURL, NSDictionary(), nil)
                return true
            }
            if scene == nil, current is UIScene, current.responds(to: selector) { scene = current }
            responder = current.next
        }
        if let scene, let imp = scene.method(for: selector) {
            unsafeBitCast(imp, to: OpenURL.self)(scene, selector, url as NSURL, nil, nil)
            return true
        }
        return false
    }

    // MARK: Darwin-Benachrichtigungen der App

    private static var observersRegistered = false

    private static func registerDarwinObservers() {
        guard !observersRegistered else { return }
        observersRegistered = true
        let center = CFNotificationCenterGetDarwinNotifyCenter()
        for name in [DictationShared.Note.result, DictationShared.Note.state] {
            CFNotificationCenterAddObserver(center, nil, { _, _, cfName, _, _ in
                let name = (cfName?.rawValue as String?) ?? ""
                Task { @MainActor in KeyboardModel.current?.darwin(name) }
            }, name as CFString, nil, .deliverImmediately)
        }
    }
}

/// Globus-Taste: echtes UIKit-Steuerelement, damit iOS die Tastaturliste anzeigen kann.
struct GlobeKeyButton: UIViewRepresentable {
    weak var controller: KeyboardViewController?
    var isDark: Bool

    func makeUIView(context: Context) -> UIButton {
        let button = UIButton(type: .system)
        let config = UIImage.SymbolConfiguration(pointSize: 19, weight: .regular)
        button.setImage(UIImage(systemName: "globe", withConfiguration: config), for: .normal)
        button.accessibilityLabel = "Nächste Tastatur"
        if let controller {
            button.addTarget(controller, action: #selector(UIInputViewController.handleInputModeList(from:with:)), for: .allTouchEvents)
        }
        return button
    }

    func updateUIView(_ button: UIButton, context: Context) {
        button.tintColor = isDark ? .white : .black
    }
}
