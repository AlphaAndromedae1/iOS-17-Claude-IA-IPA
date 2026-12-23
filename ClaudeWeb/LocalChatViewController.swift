import SafariServices
import UIKit
import WebKit

/// One chat page served by the PC. The page is made when its tab is first opened.
@available(iOS 17.0, *)
final class LocalChatViewController: UIViewController {

    private static let downloadsFolder = FileManager.default.temporaryDirectory
        .appendingPathComponent("PCDownloads", isDirectory: true)

    private let name: String
    private let homeURL: URL

    private var webView: WKWebView?
    /// The chat that was open when the page was let go, so it comes back to the same one.
    private var lastURL: URL?
    private var failed = false
    private var crashDates: [Date] = []
    private var colorObservation: NSKeyValueObservation?
    private var downloads: [WKDownload: URL] = [:]
    private var statusBarStyle: UIStatusBarStyle = .default
    private var unloader: PageUnloader?

    private let spinner = UIActivityIndicatorView(style: .medium)
    private let errorView = ErrorView()

    private var isOnScreen: Bool { viewIfLoaded?.window != nil }

    override var preferredStatusBarStyle: UIStatusBarStyle { statusBarStyle }

    init(name: String, homeURL: URL) {
        self.name = name
        self.homeURL = homeURL
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .appBackground
        spinner.hidesWhenStopped = true
        errorView.isHidden = true
        errorView.setOptionsTitle("Change PC Address")
        errorView.onReload = { [weak self] in
            self?.crashDates.removeAll()
            self?.reload()
        }
        errorView.onOptions = { [weak self] in
            guard let self else { return }
            LocalAI.editAddress(from: self)
        }
        for subview in [spinner, errorView] {
            subview.translatesAutoresizingMaskIntoConstraints = false
            view.addSubview(subview)
        }
        NSLayoutConstraint.activate([
            spinner.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            spinner.centerYAnchor.constraint(equalTo: view.centerYAnchor),
            errorView.topAnchor.constraint(equalTo: view.topAnchor),
            errorView.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            errorView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            errorView.trailingAnchor.constraint(equalTo: view.trailingAnchor),
        ])

        unloader = PageUnloader(isAnswering: { [weak self] in await self?.isAnswering() ?? false }) { [weak self] in
            // Not under a sheet: a file being picked or shared belongs to this page.
            guard let self, self.presentedViewController == nil else { return }
            self.releasePage()
        }

        let center = NotificationCenter.default
        center.addObserver(self, selector: #selector(deviceDidShake), name: .deviceDidShake, object: nil)
        center.addObserver(self, selector: #selector(appDidBecomeActive),
                           name: UIApplication.didBecomeActiveNotification, object: nil)
        center.addObserver(self, selector: #selector(memoryWarning),
                           name: UIApplication.didReceiveMemoryWarningNotification, object: nil)
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        unloader?.tabShown()
        loadIfNeeded()
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        unloader?.tabHidden()
    }

    // MARK: - The page

    /// Loads the page if there isn't one, or tries again after a failure (the PC may be back by now).
    private func loadIfNeeded() {
        if webView == nil || failed { reload() }
    }

    private func reload() {
        failed = false
        errorView.isHidden = true
        spinner.startAnimating()
        let page = webView ?? makePage()
        webView = page
        if page.backForwardList.currentItem != nil {
            // Not load(_:): the address ends in the chat's #fragment, so loading it again would only be a jump.
            page.reload()
        } else {
            page.load(URLRequest(url: lastURL ?? homeURL))
        }
    }

    private func makePage() -> WKWebView {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = LocalAI.dataStore
        configuration.applicationNameForUserAgent = UserAgent.safariApplicationName
        configuration.allowsInlineMediaPlayback = true
        configuration.dataDetectorTypes = []
        // WebKit suspends a page that isn't showing. This one has to go on receiving its answer behind another tab.
        configuration.preferences.inactiveSchedulingPolicy = .none

        let page = WKWebView(frame: .zero, configuration: configuration)
        page.navigationDelegate = self
        page.uiDelegate = self
        page.allowsBackForwardNavigationGestures = true
        page.isOpaque = false
        page.backgroundColor = .clear
        page.scrollView.backgroundColor = .clear
        page.scrollView.contentInsetAdjustmentBehavior = .never
        page.isInspectable = true

        page.translatesAutoresizingMaskIntoConstraints = false
        view.insertSubview(page, at: 0)
        let safe = view.safeAreaLayoutGuide
        NSLayoutConstraint.activate([
            page.topAnchor.constraint(equalTo: safe.topAnchor),
            page.bottomAnchor.constraint(equalTo: safe.bottomAnchor),
            page.leadingAnchor.constraint(equalTo: safe.leadingAnchor),
            page.trailingAnchor.constraint(equalTo: safe.trailingAnchor),
        ])
        // Match the strips behind the status bar and the tab bar to the page.
        colorObservation = page.observe(\.underPageBackgroundColor) { [weak self] _, _ in
            Task { @MainActor in self?.matchPageColor() }
        }
        return page
    }

    private func matchPageColor() {
        guard let color = webView?.underPageBackgroundColor else { return }
        view.backgroundColor = color
        statusBarStyle = color.resolvedColor(with: traitCollection).isDark ? .lightContent : .darkContent
        setNeedsStatusBarAppearanceUpdate()
    }

    /// Asks the PC whether it's writing an answer, a few times over because it pauses between the steps of a search.
    /// `/props` comes first: unlike `/slots`, asking for it doesn't wake a model that has gone to sleep.
    private func isAnswering() async -> Bool {
        let script = """
        for (let i = 0; i < 4; i++) {
          if (i) await new Promise(done => setTimeout(done, 3000));
          if ((await (await fetch("/props")).json()).is_sleeping) return false;
          if ((await (await fetch("/slots")).json()).some(slot => slot.is_processing)) return true;
        }
        return false;
        """
        // No answer from the PC (it's off, say) means there's nothing to wait for.
        let result = try? await webView?.callAsyncJavaScript(script, arguments: [:], in: nil, contentWorld: .defaultClient)
        return (result as? NSNumber)?.boolValue ?? false
    }

    /// Lets the page go to free its memory. It's made again when the tab is next opened.
    private func releasePage() {
        guard let page = webView else { return }
        lastURL = page.url ?? lastURL
        colorObservation = nil
        page.navigationDelegate = nil
        page.uiDelegate = nil
        page.stopLoading()
        page.removeFromSuperview()
        webView = nil
    }

    private func showError(title: String, message: String) {
        failed = true
        spinner.stopAnimating()
        errorView.show(title: title, message: message)
    }

    private func showUnreachable(_ reason: String) {
        DebugLog.shared.error("PC chat", "\(name) couldn't be loaded", details: reason)
        showError(
            title: "Couldn't reach \(name)",
            message: "Check that your PC is on, \(name) is running on it, and Tailscale is connected on this phone."
                + "\n\n\(reason)"
        )
        let groq = tabBarController?.viewControllers?.first { $0 is GroqChatViewController }
        errorView.setAlternative("Ask Groq Instead", action: groq == nil ? nil : { [weak self, weak groq] in
            self?.tabBarController?.selectedViewController = groq
        })
    }

    // MARK: - App state

    @objc private func appDidBecomeActive() {
        if isOnScreen { loadIfNeeded() }
    }

    @objc private func memoryWarning() {
        if !isOnScreen, presentedViewController == nil { releasePage() }
    }

    @objc private func deviceDidShake() {
        guard isOnScreen, presentedViewController == nil else { return }
        let sheet = UIAlertController(title: name, message: AppInfo.version, preferredStyle: .actionSheet)
        sheet.addAction(UIAlertAction(title: "Reload", style: .default) { [weak self] _ in
            self?.crashDates.removeAll()
            self?.reload()
        })
        sheet.addAction(UIAlertAction(title: "Change PC Address", style: .default) { [weak self] _ in
            guard let self else { return }
            LocalAI.editAddress(from: self)
        })
        sheet.addAction(UIAlertAction(title: "Cancel", style: .cancel))
        centerPopover(of: sheet)
        present(sheet, animated: true)
    }

    /// iPad shows these sheets as pop-overs, which need a place to point at.
    private func centerPopover(of sheet: UIViewController) {
        guard let popover = sheet.popoverPresentationController else { return }
        popover.sourceView = view
        popover.sourceRect = CGRect(x: view.bounds.midX, y: view.bounds.midY, width: 0, height: 0)
        popover.permittedArrowDirections = []
    }

    /// Links in answers: web pages open in a Safari sheet, anything else (mailto:, tel:) in its own app.
    private func openElsewhere(_ url: URL) {
        if url.scheme == "https" || url.scheme == "http" {
            let safari = SFSafariViewController(url: url)
            safari.preferredControlTintColor = .accent
            safari.dismissButtonStyle = .close
            topmostPresented.present(safari, animated: true)
        } else {
            UIApplication.shared.open(url)
        }
    }
}

// MARK: - WKNavigationDelegate

@available(iOS 17.0, *)
extension LocalChatViewController: WKNavigationDelegate {

    func webView(
        _ webView: WKWebView,
        decidePolicyFor navigationAction: WKNavigationAction,
        decisionHandler: @escaping (WKNavigationActionPolicy) -> Void
    ) {
        if navigationAction.shouldPerformDownload {
            decisionHandler(.download)
            return
        }
        guard let url = navigationAction.request.url,
              navigationAction.targetFrame?.isMainFrame ?? true,
              url.host != homeURL.host || url.port != homeURL.port else {
            decisionHandler(.allow)
            return
        }
        // Only the PC's own page shows here. Another address opens elsewhere, and only if it was tapped.
        decisionHandler(.cancel)
        if navigationAction.navigationType == .linkActivated { openElsewhere(url) }
    }

    func webView(
        _ webView: WKWebView,
        decidePolicyFor navigationResponse: WKNavigationResponse,
        decisionHandler: @escaping (WKNavigationResponsePolicy) -> Void
    ) {
        // Tailscale answers with an error of its own while the chat isn't running on the PC.
        if navigationResponse.isForMainFrame,
           let status = (navigationResponse.response as? HTTPURLResponse)?.statusCode, status >= 400 {
            decisionHandler(.cancel)
            showUnreachable("The PC answered with error \(status).")
            return
        }
        decisionHandler(navigationResponse.shouldDownload ? .download : .allow)
    }

    func webView(_ webView: WKWebView, navigationAction: WKNavigationAction, didBecome download: WKDownload) {
        download.delegate = self
    }

    func webView(_ webView: WKWebView, navigationResponse: WKNavigationResponse, didBecome download: WKDownload) {
        download.delegate = self
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        spinner.stopAnimating()
        matchPageColor()
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        let error = error as NSError
        if error.domain == NSURLErrorDomain && error.code == NSURLErrorCancelled { return }
        // 102: cancelled by the checks above, or it became a download.
        if error.domain == "WebKitErrorDomain" && error.code == 102 { return }
        lastURL = error.userInfo[NSURLErrorFailingURLErrorKey] as? URL ?? lastURL
        showUnreachable(error.localizedDescription)
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        spinner.stopAnimating()
    }

    /// Only called if WebKit doesn't use the private version below.
    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        pageStopped(reasonCode: nil)
    }

    /// WebKit's private version, which also says why (see `WebViewController`).
    @objc(_webView:webContentProcessDidTerminateWithReason:)
    func webView(_ webView: WKWebView, webContentProcessDidTerminateWithReason reason: Int) {
        pageStopped(reasonCode: reason)
    }

    private func pageStopped(reasonCode code: Int?) {
        let reason = WebViewController.describeStop(code)
        DebugLog.shared.error("PC chat", "The \(name) page \(reason)")
        // Stopped while nobody was looking: make it again when the tab is next opened.
        guard isOnScreen, UIApplication.shared.applicationState != .background else {
            releasePage()
            return
        }
        let now = Date()
        crashDates = crashDates.filter { now.timeIntervalSince($0) < 120 } + [now]
        if crashDates.count >= 3 {
            showError(title: "\(name) keeps stopping", message: "The page \(reason) \(crashDates.count) times in a short while.")
        } else {
            reload()
        }
    }
}

// MARK: - WKUIDelegate

@available(iOS 17.0, *)
extension LocalChatViewController: WKUIDelegate {

    func webView(
        _ webView: WKWebView,
        createWebViewWith configuration: WKWebViewConfiguration,
        for navigationAction: WKNavigationAction,
        windowFeatures: WKWindowFeatures
    ) -> WKWebView? {
        if let url = navigationAction.request.url, navigationAction.navigationType == .linkActivated { openElsewhere(url) }
        return nil
    }

    func webView(
        _ webView: WKWebView,
        runJavaScriptAlertPanelWithMessage message: String,
        initiatedByFrame frame: WKFrameInfo,
        completionHandler: @escaping () -> Void
    ) {
        JavaScriptPanels.alert(message, from: self, completion: completionHandler)
    }

    func webView(
        _ webView: WKWebView,
        runJavaScriptConfirmPanelWithMessage message: String,
        initiatedByFrame frame: WKFrameInfo,
        completionHandler: @escaping (Bool) -> Void
    ) {
        JavaScriptPanels.confirm(message, from: self, completion: completionHandler)
    }

    func webView(
        _ webView: WKWebView,
        runJavaScriptTextInputPanelWithPrompt prompt: String,
        defaultText: String?,
        initiatedByFrame frame: WKFrameInfo,
        completionHandler: @escaping (String?) -> Void
    ) {
        JavaScriptPanels.prompt(prompt, defaultText: defaultText, from: self, completion: completionHandler)
    }
}

// MARK: - WKDownloadDelegate

/// Exported chats go to the share sheet, as downloads from claude.ai do.
@available(iOS 17.0, *)
extension LocalChatViewController: WKDownloadDelegate {

    func download(
        _ download: WKDownload,
        decideDestinationUsing response: URLResponse,
        suggestedFilename: String,
        completionHandler: @escaping (URL?) -> Void
    ) {
        let name = (suggestedFilename as NSString).lastPathComponent
        let file = Self.downloadsFolder.appendingPathComponent(name.isEmpty || name == "/" ? "download" : name)
        do {
            try FileManager.default.createDirectory(at: Self.downloadsFolder, withIntermediateDirectories: true)
        } catch {
            completionHandler(nil)
            return
        }
        try? FileManager.default.removeItem(at: file)
        downloads[download] = file
        completionHandler(file)
    }

    func downloadDidFinish(_ download: WKDownload) {
        guard let file = downloads.removeValue(forKey: download) else { return }
        let sheet = UIActivityViewController(activityItems: [file], applicationActivities: nil)
        sheet.completionWithItemsHandler = { _, _, _, _ in
            try? FileManager.default.removeItem(at: file)
        }
        centerPopover(of: sheet)
        topmostPresented.present(sheet, animated: true)
    }

    func download(_ download: WKDownload, didFailWithError error: Error, resumeData: Data?) {
        downloads.removeValue(forKey: download)
        showAlert(title: "Download failed", message: error.localizedDescription)
    }
}
