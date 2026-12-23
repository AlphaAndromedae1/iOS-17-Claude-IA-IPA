import SafariServices
import UIKit
import WebKit

/// Your own Groq API key, typed on the phone. It's a file in the app's private folder, encrypted while the phone is locked
/// and left out of backups. (Not the keychain, which can refuse apps that were sideloaded without an Apple signature.)
@MainActor
enum GroqKey {

    private static var file: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("GroqKey")
    }

    static var isSet: Bool { FileManager.default.fileExists(atPath: file.path) }

    static func read() -> String? { try? String(contentsOf: file, encoding: .utf8) }

    private static func save(_ key: String) throws {
        var file = Self.file
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(key.utf8).write(to: file, options: [.atomic, .completeFileProtection])
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try file.setResourceValues(values)
    }

    static func edit(from presenter: UIViewController, completion: @escaping () -> Void = {}) {
        let alert = UIAlertController(
            title: "Groq API key",
            message: "Paste a key from console.groq.com. Leave it empty to remove the key and the Groq tab.",
            preferredStyle: .alert
        )
        alert.addTextField { field in
            field.placeholder = isSet ? "Paste a new key" : "gsk_…"
            field.isSecureTextEntry = true
            field.autocapitalizationType = .none
            field.autocorrectionType = .no
        }
        alert.addAction(UIAlertAction(title: "Cancel", style: .cancel))
        alert.addAction(UIAlertAction(title: "Save", style: .default) { [weak alert, weak presenter] _ in
            let key = alert?.textFields?.first?.text?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            do {
                if !key.isEmpty {
                    try save(key)
                } else if isSet {
                    try FileManager.default.removeItem(at: file)
                }
            } catch {
                presenter?.showAlert(title: "Couldn't save the key", message: error.localizedDescription)
            }
            NotificationCenter.default.post(name: .extraTabsDidChange, object: nil)
            completion()
        })
        presenter.present(alert, animated: true)
    }
}

/// A small chat with models hosted by Groq, for when the PC is off. The page is `groq-chat.html`, built into the app.
@available(iOS 17.0, *)
final class GroqChatViewController: UIViewController {

    /// Not a real site (.invalid never is): it only gives the page an address to keep its chat under.
    private static let pageURL = URL(string: "https://groq-chat.invalid/")!

    private var webView: WKWebView!

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .appBackground

        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = LocalAI.dataStore
        configuration.dataDetectorTypes = []
        configuration.userContentController.addScriptMessageHandler(
            KeyProvider(), contentWorld: .page, name: "groqKey"
        )
        webView = WKWebView(frame: .zero, configuration: configuration)
        webView.navigationDelegate = self
        webView.uiDelegate = self
        webView.isOpaque = false
        webView.backgroundColor = .clear
        webView.scrollView.backgroundColor = .clear
        webView.scrollView.contentInsetAdjustmentBehavior = .never
        webView.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(webView)
        let safe = view.safeAreaLayoutGuide
        NSLayoutConstraint.activate([
            webView.topAnchor.constraint(equalTo: safe.topAnchor),
            webView.bottomAnchor.constraint(equalTo: safe.bottomAnchor),
            webView.leadingAnchor.constraint(equalTo: safe.leadingAnchor),
            webView.trailingAnchor.constraint(equalTo: safe.trailingAnchor),
        ])
        NotificationCenter.default.addObserver(
            self, selector: #selector(deviceDidShake), name: .deviceDidShake, object: nil
        )
        loadPage()
    }

    private func loadPage() {
        guard let file = Bundle.main.url(forResource: "groq-chat", withExtension: "html"),
              let html = try? String(contentsOf: file, encoding: .utf8) else {
            DebugLog.shared.error("Groq", "groq-chat.html is missing from the app")
            return
        }
        webView.loadHTMLString(html, baseURL: Self.pageURL)
    }

    @objc private func deviceDidShake() {
        guard viewIfLoaded?.window != nil, presentedViewController == nil else { return }
        GroqKey.edit(from: self)
    }

    /// Hands the key to the app's own page, and to nothing else.
    private final class KeyProvider: NSObject, WKScriptMessageHandlerWithReply {
        func userContentController(
            _ userContentController: WKUserContentController,
            didReceive message: WKScriptMessage,
            replyHandler: @escaping (Any?, String?) -> Void
        ) {
            guard message.frameInfo.isMainFrame,
                  message.frameInfo.securityOrigin.host == GroqChatViewController.pageURL.host,
                  let key = GroqKey.read() else {
                replyHandler(nil, "The Groq key couldn't be read")
                return
            }
            replyHandler(key, nil)
        }
    }
}

@available(iOS 17.0, *)
extension GroqChatViewController: WKNavigationDelegate, WKUIDelegate {

    /// Only the built-in page shows here. A tapped link opens in a Safari sheet.
    func webView(
        _ webView: WKWebView,
        decidePolicyFor navigationAction: WKNavigationAction,
        decisionHandler: @escaping (WKNavigationActionPolicy) -> Void
    ) {
        guard let url = navigationAction.request.url, url != Self.pageURL else {
            decisionHandler(.allow)
            return
        }
        decisionHandler(.cancel)
        guard navigationAction.navigationType == .linkActivated, url.scheme == "https" || url.scheme == "http" else { return }
        let safari = SFSafariViewController(url: url)
        safari.preferredControlTintColor = .accent
        safari.dismissButtonStyle = .close
        topmostPresented.present(safari, animated: true)
    }

    /// The chat is saved in the page's storage, so it comes back with the page.
    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        DebugLog.shared.warning("Groq", "The Groq page stopped and was loaded again")
        loadPage()
    }

    func webView(
        _ webView: WKWebView,
        runJavaScriptConfirmPanelWithMessage message: String,
        initiatedByFrame frame: WKFrameInfo,
        completionHandler: @escaping (Bool) -> Void
    ) {
        JavaScriptPanels.confirm(message, from: self, completion: completionHandler)
    }
}
