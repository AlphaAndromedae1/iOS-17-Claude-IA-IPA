import Darwin
import SafariServices
import UIKit
import WebKit

/// Shows claude.ai full screen in a single WKWebView.
///
/// iOS 16.4 and later ship a WebKit that runs claude.ai unmodified, so unlike wrappers
/// built for older iOS this one does not intercept, transpile or re-evaluate the site's
/// JavaScript. Doing that for every module is what exhausted memory and made iOS stop
/// the web process. The page gets two small read-only scripts (see `PageScripts`), and
/// requests to known trackers are blocked inside WebKit (see `BlockList`).
final class WebViewController: UIViewController {

    private static let homeURL = URL(string: "https://claude.ai/")!
    private static let newChatURL = URL(string: "https://claude.ai/new")!
    private static let claudeCodeURL = URL(string: "https://claude.ai/code")!
    private static let lastPageKey = "LastPageURL"
    private static let downloadsFolder = FileManager.default.temporaryDirectory
        .appendingPathComponent("Downloads", isDirectory: true)

    /// iOS stops the web content process when memory runs low, most often while the app
    /// is in the background. The page is reloaded quietly, unless it keeps happening.
    private static let crashWindow: TimeInterval = 120
    private static let crashLimit = 3
    /// How long the app stays in the background before its page is dropped. A quick switch back keeps the page.
    private static let dropDelay: TimeInterval = 20
    /// How long another tab can show before Claude's page, much the biggest, is dropped.
    private static let hiddenDropDelay: TimeInterval = 120

    private var webView: WKWebView!  // nil while the app is in the background: the page is made again on return
    private let progressBar = UIProgressView(progressViewStyle: .bar)
    private let spinner = UIActivityIndicatorView(style: .medium)
    private let bottomFill = UIView()
    private let errorView = ErrorView()
    private let blockList = BlockList()
    private let networkLog = NetworkLog()
    private let styleSheetFetcher = StyleSheetFetcher()

    private var progressObservation: NSKeyValueObservation?
    private var failedURL: URL?
    private var crashDates: [Date] = []
    fileprivate var stopLog: [(date: Date, reason: String)] = []
    private var pagesFinished = 0
    /// Set by Settings > Measure the Page for the one reload it measures; cleared once that page has loaded.
    private var probeArmed = false
    /// True while the built-in test page is showing, so Measure the Page measures that page instead of claude.ai.
    private var showingTestPage = false
    /// Set by Troubleshoot > Reload Without Add-ons, until the app is next opened.
    private var addOnsDisabled = false
    private var reloadWhenActive = false
    private var lastMemoryRelief: Date?
    private var backgroundedAt: Date?
    private var reportMemoryAfterLoad = false
    /// The page was dropped when the app went to the background, and is rebuilt on return from `pageBeforeDrop`.
    private var droppedPage = false
    /// Set from the background notification to the foreground one, so a clean-up that finishes meanwhile knows.
    private var inBackground = false
    /// The compiled rule lists, kept between page rebuilds. Cleared when a setting changes what they contain.
    private var compiledRules: (styleFix: WKContentRuleList?, tracker: WKContentRuleList?)?
    private var rulesGeneration = 0
    private var pageBeforeDrop: URL?
    /// Keeps the app running for a moment after it goes to the background, so the drop can happen before iOS suspends it.
    private var backgroundTask: UIBackgroundTaskIdentifier = .invalid
    private var pendingDrop: DispatchWorkItem?
    private var pendingHiddenDrop: DispatchWorkItem?
    /// The web content process of the page that was dropped, checked on return to see whether it exited.
    private var processBeforeDrop: pid_t?
    /// Counts each time the app goes to the background, so every memory entry in the log has its own message.
    private var memoryCycle = UserDefaults.standard.integer(forKey: "MemoryCycle")
    private var downloads: [WKDownload: URL] = [:]
    private var statusBarStyle: UIStatusBarStyle = .default

    override var preferredStatusBarStyle: UIStatusBarStyle { statusBarStyle }

    /// False while another tab is showing.
    private var isOnScreen: Bool { viewIfLoaded?.window != nil }

    // MARK: - Setup

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        pendingHiddenDrop?.cancel()
        // Dropped or stopped while another tab was showing: this tab is open again, so bring the page back.
        guard !inBackground else { return }
        if droppedPage {
            rebuildPage()
        } else if reloadWhenActive {
            reloadWhenActive = false
            reloadPage()
        }
    }

    /// Another tab was opened. (A full-screen sheet over this one gets here too; `dropPage` leaves the page then.)
    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        pendingHiddenDrop?.cancel()
        let work = DispatchWorkItem { [weak self] in
            Task { @MainActor in
                guard let self, !self.isOnScreen else { return }
                self.dropPage()
                if self.droppedPage { DebugLog.shared.info("Memory", "Dropped the page while another tab was showing") }
            }
        }
        pendingHiddenDrop = work
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.hiddenDropDelay, execute: work)
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .appBackground
        bottomFill.backgroundColor = .appBackground

        progressBar.trackTintColor = .clear
        progressBar.progressTintColor = .accent
        progressBar.isHidden = true
        spinner.hidesWhenStopped = true
        errorView.isHidden = true
        errorView.onReload = { [weak self] in self?.reloadPage() }
        errorView.onOptions = { [weak self] in self?.showSettings() }

        webView = makeWebView()
        placeWebView()

        let subviews: [UIView] = [bottomFill, progressBar, spinner, errorView]
        for subview in subviews {
            subview.translatesAutoresizingMaskIntoConstraints = false
            view.addSubview(subview)
        }

        // The page sits inside the safe area; the strips behind the status bar and the home
        // indicator are native views tinted to match the page (see `applyPageColors`).
        let safe = view.safeAreaLayoutGuide
        NSLayoutConstraint.activate([
            bottomFill.topAnchor.constraint(equalTo: safe.bottomAnchor),
            bottomFill.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            bottomFill.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            bottomFill.trailingAnchor.constraint(equalTo: view.trailingAnchor),

            progressBar.topAnchor.constraint(equalTo: safe.topAnchor),
            progressBar.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            progressBar.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            progressBar.heightAnchor.constraint(equalToConstant: 2),

            spinner.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            spinner.centerYAnchor.constraint(equalTo: view.centerYAnchor),

            errorView.topAnchor.constraint(equalTo: view.topAnchor),
            errorView.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            errorView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            errorView.trailingAnchor.constraint(equalTo: view.trailingAnchor),
        ])

        let center = NotificationCenter.default
        center.addObserver(self, selector: #selector(deviceDidShake), name: .deviceDidShake, object: nil)
        center.addObserver(self, selector: #selector(appDidEnterBackground),
                           name: UIApplication.didEnterBackgroundNotification, object: nil)
        center.addObserver(self, selector: #selector(appWillEnterForeground),
                           name: UIApplication.willEnterForegroundNotification, object: nil)
        center.addObserver(self, selector: #selector(memoryWarning),
                           name: UIApplication.didReceiveMemoryWarningNotification, object: nil)
        center.addObserver(self, selector: #selector(deviceLocked),
                           name: UIApplication.protectedDataWillBecomeUnavailableNotification, object: nil)
        center.addObserver(self, selector: #selector(deviceUnlocked),
                           name: UIApplication.protectedDataDidBecomeAvailableNotification, object: nil)
        center.addObserver(self, selector: #selector(thermalStateChanged),
                           name: ProcessInfo.thermalStateDidChangeNotification, object: nil)

        DebugLog.shared.info("App", "Opened \(AppInfo.version)", details: DeviceInfo.summary)

        // Downloads are only kept until they've been shared; drop any left over from last time.
        try? FileManager.default.removeItem(at: Self.downloadsFolder)

        spinner.startAnimating()
        // Install the content rules first, so the very first page load already has the iOS 17
        // style fix and tracker blocking.
        let firstPage = restoredPage() ?? Self.homeURL
        // A cache clean-up, if one is due, runs before the page loads, so nothing it's using goes.
        let started = Date()
        CacheJanitor.cleanIfNeeded { [weak self] cleared in
            self?.installContentRules { [weak self] in
                DebugLog.shared.info(
                    "App", "Ready to load the first page",
                    details: "\(Int(Date().timeIntervalSince(started) * 1000)) ms after opening, spent on the storage "
                        + "check" + (cleared ? " (it cleared the cache this time)" : "") + " and the block lists."
                )
                self?.load(firstPage)
            }
        }
    }

    /// Installs the iOS 17 style fix rules and the tracker block list together. Each takes effect for
    /// requests made after `completion`. The lists are compiled once and reused until a setting changes them.
    private func installContentRules(completion: @escaping () -> Void) {
        if let rules = compiledRules {
            useContentRules(rules, completion: completion)
            return
        }
        let generation = rulesGeneration
        StyleFixRules.compile { [weak self] styleFixRules in
            guard let self else { return }
            self.blockList.compileRuleList { [weak self] trackerRules in
                guard let self else { return }
                let rules = (styleFix: styleFixRules, tracker: trackerRules)
                // A failed compile is tried again next time; a setting changed during the compile wins.
                if generation == self.rulesGeneration, styleFixRules != nil, trackerRules != nil || !self.blockList.isEnabled {
                    self.compiledRules = rules
                }
                self.useContentRules(rules, completion: completion)
            }
        }
    }

    /// Puts the rule lists on the current page. Nothing is done while the app is in the background.
    private func useContentRules(_ rules: (styleFix: WKContentRuleList?, tracker: WKContentRuleList?), completion: @escaping () -> Void) {
        guard let webView = self.webView else { return }
        let controller = webView.configuration.userContentController
        controller.removeAllContentRuleLists()
        if !addOnsDisabled {
            if let styleFix = rules.styleFix, AppSettings.styleFixEnabled { controller.add(styleFix) }
            if let tracker = rules.tracker { controller.add(tracker) }
        }
        completion()
    }

    /// Forgets the compiled lists, so the next install compiles them from the current settings.
    private func forgetContentRules() {
        rulesGeneration += 1
        compiledRules = nil
    }

    /// Adds the page scripts that Settings > Blocking has switched on. Takes effect on the next page load.
    private func installUserScripts(on content: WKUserContentController) {
        content.removeAllUserScripts()
        if probeArmed {
            content.addUserScript(WKUserScript(source: PageScripts.pageProbe, injectionTime: .atDocumentStart,
                                               forMainFrameOnly: true))
        }
        guard !addOnsDisabled else { return }
        func add(_ source: String, _ time: WKUserScriptInjectionTime, mainFrameOnly: Bool = true) {
            content.addUserScript(WKUserScript(source: source, injectionTime: time, forMainFrameOnly: mainFrameOnly))
        }
        if AppSettings.styleFixEnabled {
            if let styleFix = PageScripts.styleFix {
                // First, so it's watching before the page's first style sheet arrives. In every frame:
                // claude.ai can draw the app inside a frame, where its style sheets are blocked too.
                add(styleFix, .atDocumentStart, mainFrameOnly: false)
            } else {
                DebugLog.shared.error(
                    "Style fix", "style-fix.js is missing from the app",
                    details: "Without it, claude.ai's style sheets are blocked but never put back, so pages "
                        + "will look unstyled. The build should have copied Shared/style-fix.js into the app."
                )
            }
        }
        if AppSettings.pageScriptsEnabled {
            add(PageScripts.errorReporter, .atDocumentStart)
            add(PageScripts.networkObserver, .atDocumentStart)
            add(PageScripts.pageColors, .atDocumentEnd)
        }
    }

    /// After a switch in Settings > Blocking changes: reinstall scripts and rules, then reload. Only the tracker
    /// list depends on a tracker setting, so the other switches reuse the compiled rules.
    private func applyBlockingSettings(trackersChanged: Bool) {
        guard !addOnsDisabled else { return }  // everything comes back when the app is reopened
        if trackersChanged { forgetContentRules() }
        if let controller = webView?.configuration.userContentController { installUserScripts(on: controller) }
        installContentRules { [weak self] in
            self?.reloadPage()
        }
    }

    private func makeWebView() -> WKWebView {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .default()  // persistent, so you stay signed in
        configuration.applicationNameForUserAgent = UserAgent.safariApplicationName
        configuration.allowsInlineMediaPlayback = true
        configuration.mediaTypesRequiringUserActionForPlayback = []
        configuration.dataDetectorTypes = []
        configuration.preferences.javaScriptCanOpenWindowsAutomatically = true
        configuration.defaultWebpagePreferences.preferredContentMode = .mobile

        let content = configuration.userContentController
        content.addScriptMessageHandler(styleSheetFetcher, contentWorld: .page, name: PageScripts.styleSheetMessage)
        for name in [PageScripts.pageColorsMessage, PageScripts.networkMessage,
                     PageScripts.pageErrorMessage] {
            content.add(WeakScriptMessageHandler(self), name: name)
        }
        installUserScripts(on: content)

        let webView = WKWebView(frame: .zero, configuration: configuration)
        webView.navigationDelegate = self
        webView.uiDelegate = self
        webView.allowsBackForwardNavigationGestures = true
        webView.isOpaque = false
        webView.backgroundColor = .clear
        webView.scrollView.backgroundColor = .clear
        webView.scrollView.contentInsetAdjustmentBehavior = .never
        // Lets Safari's Web Inspector on a paired Mac attach to the page (iOS 16.4 and later, release builds too).
        webView.isInspectable = true
        return webView
    }

    /// Puts the page at the bottom of the view, inside the safe area. Used at launch and when the page is rebuilt.
    private func placeWebView() {
        webView.translatesAutoresizingMaskIntoConstraints = false
        view.insertSubview(webView, at: 0)
        let safe = view.safeAreaLayoutGuide
        NSLayoutConstraint.activate([
            webView.topAnchor.constraint(equalTo: safe.topAnchor),
            webView.bottomAnchor.constraint(equalTo: safe.bottomAnchor),
            webView.leadingAnchor.constraint(equalTo: safe.leadingAnchor),
            webView.trailingAnchor.constraint(equalTo: safe.trailingAnchor),
        ])
    }

    /// Drops the page when the app goes to the background, so WebKit can end the process it ran in and
    /// free its memory. A reload on return would only rebuild the page inside that same process.
    private func dropPage() {
        // Only claude.ai's own pages: a sign-in in progress (a one-time link, an email code) must not be rebuilt.
        guard let page = webView, let url = page.url, url.scheme == "https", url.host?.lowercased() == "claude.ai",
              ["/", "/new", "/code"].contains(url.path) || ["/chat/", "/project/", "/code/"].contains(where: url.path.hasPrefix),
              presentedViewController == nil else { return }
        pageBeforeDrop = url
        processBeforeDrop = MemoryReport.webContentProcess(of: page)
        droppedPage = true
        progressObservation = nil
        // Detach first, so late callbacks from the dropped page don't reach this controller.
        page.navigationDelegate = nil
        page.uiDelegate = nil
        page.stopLoading()
        page.removeFromSuperview()
        // Nothing is made until the app is back: a page made now would start a blank web process in the background.
        webView = nil
    }

    /// Makes the page again after `dropPage`, at the address it had.
    private func rebuildPage() {
        droppedPage = false
        reloadWhenActive = false  // a stop reported for the dropped page isn't this one's
        reportMemoryAfterLoad = true
        spinner.startAnimating()  // the page is blank until it loads
        webView = makeWebView()
        placeWebView()
        installContentRules { [weak self] in self?.load(self?.pageBeforeDrop ?? Self.homeURL) }
    }

    /// Closes the page and opens it again, where a reload would keep the process it runs in and that process's memory.
    private func freeUpMemory() {
        dropPage()
        guard droppedPage else {
            reloadPage()  // not a page that can be rebuilt, such as a sign-in
            return
        }
        emptyMemoryCaches()
        spinner.startAnimating()
        DebugLog.shared.info("Memory", "Free Up Memory: closed the page")
        // A moment for WebKit to end the old process before a new page is made.
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in
            // If the tab or the app was left meanwhile, coming back rebuilds the page.
            guard let self, self.droppedPage, self.isOnScreen, !self.inBackground else { return }
            self.rebuildPage()
        }
    }

    // MARK: - Loading

    private func load(_ url: URL) {
        failedURL = nil
        errorView.isHidden = true
        showingTestPage = false
        webView?.load(URLRequest(url: url))
    }

    /// Reloads the current web page, or goes to claude.ai if there isn't one (after the test page, say).
    private func reloadPage(resettingStops: Bool = true) {
        if resettingStops {
            crashDates.removeAll()
        }
        let current = webView?.url.flatMap { $0.scheme == "https" || $0.scheme == "http" ? $0 : nil }
        if current == nil || failedURL != nil {
            spinner.startAnimating()
        }
        load(failedURL ?? current ?? Self.homeURL)
    }

    private func showError(title: String, message: String) {
        endProgress()
        spinner.stopAnimating()
        errorView.show(title: title, message: message)
    }

    private func handleLoadError(_ error: Error, pageWasShowing: Bool) {
        let error = error as NSError
        if error.domain == NSURLErrorDomain && error.code == NSURLErrorCancelled { return }
        // 102: the load became a download or was cancelled by policy. 204: handled by a plug-in.
        if error.domain == "WebKitErrorDomain" && (error.code == 102 || error.code == 204) { return }
        reportMemoryAfterLoad = false  // a real failure: the page after the reload won't be the one reported

        let failing = error.userInfo[NSURLErrorFailingURLErrorKey] as? URL ?? webView.url
        DebugLog.shared.error(
            "Loading", error.localizedDescription,
            details: "\(error.domain) error \(error.code)\nAddress: \(failing?.absoluteString ?? "unknown")"
                + (pageWasShowing ? "\nThe page was already showing, so no error screen was shown." : "")
        )
        // A failure after the page is already up isn't worth hiding it behind a full-screen error.
        if pageWasShowing { return }

        failedURL = error.userInfo[NSURLErrorFailingURLErrorKey] as? URL ?? webView.url
        showError(title: "Couldn't load Claude", message: error.localizedDescription)
    }

    // MARK: - Progress bar

    private func beginProgress() {
        progressBar.alpha = 1
        progressBar.isHidden = false
        progressBar.setProgress(0.1, animated: false)
        // WebKit tells us each time its estimate changes, so there's no need to poll it.
        progressObservation = webView.observe(\.estimatedProgress) { [weak self] web, _ in
            let estimate = web.estimatedProgress
            Task { @MainActor in self?.showProgress(estimate) }
        }
    }

    private func showProgress(_ estimate: Double) {
        let progress = Float(max(0.1, estimate))
        if progress > progressBar.progress {
            progressBar.setProgress(progress, animated: true)
        }
    }

    private func endProgress() {
        progressObservation = nil
        guard !progressBar.isHidden else { return }
        progressBar.setProgress(1, animated: true)
        UIView.animate(withDuration: 0.25, delay: 0.15, options: [], animations: {
            self.progressBar.alpha = 0
        }, completion: { _ in
            // A new load may have started while this faded out.
            if self.progressObservation == nil {
                self.progressBar.isHidden = true
            }
        })
    }

    // MARK: - App state

    /// iOS suspends the app within seconds of this and runs no code until it's opened again, so this is
    /// the last chance to leave it light: the page's memory cache goes now, the log is saved, and the
    /// address is remembered for the next launch.
    @objc private func appDidEnterBackground() {
        inBackground = true
        backgroundedAt = Date()
        memoryCycle += 1
        UserDefaults.standard.set(memoryCycle, forKey: "MemoryCycle")  // kept across launches, so entries stay distinct
        DebugLog.shared.info("Memory", "Going to the background, cycle \(memoryCycle)", details: MemoryReport.summary(of: webView))
        rememberCurrentPage()
        DebugLog.shared.save()
        emptyMemoryCaches()
        scheduleDrop()
    }

    /// Drops the page once the app has stayed in the background for `dropDelay`. iOS gives about 30 seconds of
    /// background time, so the drop happens inside it; if the app is suspended first, the page stays loaded.
    private func scheduleDrop() {
        cancelDrop()  // an earlier task still open would otherwise be lost
        backgroundTask = UIApplication.shared.beginBackgroundTask(withName: "DelayedPageDrop") { [weak self] in
            self?.finishDrop()  // iOS is about to suspend the app: drop now
        }
        // iOS refused the background task: it would suspend the app now, so drop now rather than wait.
        if backgroundTask == .invalid {
            finishDrop()
            return
        }
        let work = DispatchWorkItem { [weak self] in Task { @MainActor in self?.finishDrop() } }
        pendingDrop = work
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.dropDelay, execute: work)
    }

    private func finishDrop() {
        pendingDrop?.cancel()
        pendingDrop = nil
        if inBackground, webView != nil {
            let away = backgroundedAt.map { Int(Date().timeIntervalSince($0)) } ?? Int(Self.dropDelay)
            dropPage()
            if webView == nil {
                DebugLog.shared.info("Memory", "Dropped the page after \(away) seconds in the background, cycle \(memoryCycle)")
                DebugLog.shared.save()  // saved now, in case iOS closes the suspended app before it's next saved
            }
        }
        endBackgroundTask()
    }

    /// Called when the app comes back: a drop that hasn't happened yet is cancelled, so the page stays.
    private func cancelDrop() {
        pendingDrop?.cancel()
        pendingDrop = nil
        endBackgroundTask()
    }

    private func endBackgroundTask() {
        guard backgroundTask != .invalid else { return }
        UIApplication.shared.endBackgroundTask(backgroundTask)
        backgroundTask = .invalid
    }

    @objc private func thermalStateChanged() {
        let name = MemoryReport.thermalName
        Task { @MainActor [weak self] in
            DebugLog.shared.info("Device", "Thermal state \(name), cycle \(self?.memoryCycle ?? 0)")
        }
    }

    /// The device locks and unlocks separately from the app: an unlock can bring the app back without a tap.
    @objc private func deviceLocked() {
        DebugLog.shared.info("Device", "Locked, cycle \(memoryCycle)")
    }

    @objc private func deviceUnlocked() {
        DebugLog.shared.info("Device", "Unlocked, cycle \(memoryCycle)")
    }

    /// Gives back what memory the app can without affecting the page: WebKit's in-memory cache
    /// and the in-memory part of the URL cache. Nothing on disk is touched, so sign-in stays.
    private func emptyMemoryCaches() {
        let capacity = URLCache.shared.memoryCapacity
        URLCache.shared.memoryCapacity = 0  // drops what it holds in memory; the disk part stays
        URLCache.shared.memoryCapacity = capacity
        WKWebsiteDataStore.default().removeData(ofTypes: [WKWebsiteDataTypeMemoryCache], modifiedSince: .distantPast) {}
    }

    @objc private func memoryWarning() {
        if !isOnScreen { dropPage() }  // another tab is showing: the page comes back when this one is opened
        // iOS often sends several in a row; one clear-out every half minute is plenty.
        let now = Date()
        if let last = lastMemoryRelief, now.timeIntervalSince(last) < 30 {
            DebugLog.shared.warning("App", "iOS reported low memory")
            return
        }
        lastMemoryRelief = now
        emptyMemoryCaches()

        DebugLog.shared.warning(
            "App", "iOS reported low memory",
            details: "Emptied WebKit's in-memory cache to help. Nothing on disk was touched, so you stay signed in."
        )
    }

    @objc private func appWillEnterForeground() {
        inBackground = false
        cancelDrop()
        let away = backgroundedAt.map { Date().timeIntervalSince($0) } ?? 0
        backgroundedAt = nil
        DebugLog.shared.info("Memory", "Back in the app, cycle \(memoryCycle)", details: MemoryReport.summary(of: webView))
        if let pid = processBeforeDrop {
            // kill with signal 0 only asks whether the process exists. ESRCH means it has gone.
            let exists = kill(pid, 0) == 0 || errno == EPERM
            processBeforeDrop = nil
            DebugLog.shared.info("Memory", "Dropped page's process \(pid): " + (exists ? "still running" : "gone"))
        }
        // Clean first, then load once: loading while it cleans, then reloading, cut the first load short
        // and every file it was fetching reported "Couldn't load".
        CacheJanitor.cleanIfNeeded(throttled: true) { [weak self] cleared in
            guard let self else { return }
            // Another tab is showing: the page is brought back when this one is opened (see `viewWillAppear`).
            if self.droppedPage || self.reloadWhenActive, !self.isOnScreen { return }
            // Not if the app has gone back to the background during the clean: the page waits for the next return.
            if self.droppedPage, !self.inBackground {
                DebugLog.shared.info("App", "Rebuilt the page after \(Int(away / 60)) minutes in the background")
                self.rebuildPage()
            } else if self.reloadWhenActive {
                self.reloadWhenActive = false
                self.reportMemoryAfterLoad = true
                self.reloadPage()  // not the URL it had: after the Troubleshoot test page that's about:blank
            } else if cleared {
                self.reloadPage()
            }
        }
    }

    /// Reopen the conversation you were in, like Safari reopening its tab.
    private func rememberCurrentPage() {
        guard let url = webView?.url, url.host?.lowercased() == "claude.ai" else { return }
        // Claude Code sessions (/code/) are remembered as well.
        if url.path.hasPrefix("/chat/") || url.path.hasPrefix("/project/") || url.path.hasPrefix("/code/") {
            UserDefaults.standard.set(url.absoluteString, forKey: Self.lastPageKey)
        } else {
            UserDefaults.standard.removeObject(forKey: Self.lastPageKey)
        }
    }

    private func restoredPage() -> URL? {
        guard let string = UserDefaults.standard.string(forKey: Self.lastPageKey),
              let url = URL(string: string),
              url.scheme == "https", url.host?.lowercased() == "claude.ai" else { return nil }
        return url
    }

    // MARK: - Page colours

    private func applyPageColors(top: UIColor, bottom: UIColor) {
        view.backgroundColor = top
        bottomFill.backgroundColor = bottom
        let style: UIStatusBarStyle = top.isDark ? .lightContent : .darkContent
        if style != statusBarStyle {
            statusBarStyle = style
            setNeedsStatusBarAppearanceUpdate()
        }
    }

    // MARK: - Opening things elsewhere

    private func openInSafariSheet(_ url: URL) {
        let safari = SFSafariViewController(url: url)
        safari.preferredControlTintColor = .accent
        safari.dismissButtonStyle = .close
        topmostPresented.present(safari, animated: true)
    }

    private func openInOtherApp(_ url: URL) {
        UIApplication.shared.open(url, options: [:]) { [weak self] opened in
            if !opened {
                self?.showAlert(title: "Can't open this link", message: url.absoluteString)
            }
        }
    }

    private func share(_ file: URL) {
        let presenter = topmostPresented
        let sheet = UIActivityViewController(activityItems: [file], applicationActivities: nil)
        // Whatever was chosen (Save to Files, AirDrop, ...) has its own copy by now.
        sheet.completionWithItemsHandler = { _, _, _, _ in
            try? FileManager.default.removeItem(at: file)
        }
        if let popover = sheet.popoverPresentationController {
            popover.sourceView = presenter.view
            popover.sourceRect = CGRect(x: presenter.view.bounds.midX, y: presenter.view.bounds.midY, width: 0, height: 0)
            popover.permittedArrowDirections = []
        }
        presenter.present(sheet, animated: true)
    }

    // MARK: - Menu (shake the phone)

    @objc private func deviceDidShake() {
        // Only from the main screen; a sheet or alert on top has its own controls.
        guard isOnScreen, presentedViewController == nil else { return }
        showMenu()
    }

    private func showMenu() {
        guard presentedViewController == nil else { return }
        let sheet = UIAlertController(title: AppInfo.name, message: AppInfo.version, preferredStyle: .actionSheet)

        sheet.addAction(UIAlertAction(title: "Reload", style: .default) { [weak self] _ in
            self?.reloadPage()
        })
        sheet.addAction(UIAlertAction(title: "Free Up Memory", style: .default) { [weak self] _ in
            self?.freeUpMemory()
        })
        sheet.addAction(UIAlertAction(title: "New Chat", style: .default) { [weak self] _ in
            self?.load(WebViewController.newChatURL)
        })
        sheet.addAction(UIAlertAction(title: "Claude Code", style: .default) { [weak self] _ in
            self?.load(WebViewController.claudeCodeURL)
        })
        sheet.addAction(UIAlertAction(title: "Open Copied Link", style: .default) { [weak self] _ in
            self?.openCopiedLink()
        })
        if let url = webView?.url, url.scheme == "https" {
            sheet.addAction(UIAlertAction(title: "Open in Safari", style: .default) { _ in
                UIApplication.shared.open(url)
            })
        }
        sheet.addAction(UIAlertAction(title: "Settings & Debug Log", style: .default) { [weak self] _ in
            self?.showSettings()
        })
        sheet.addAction(UIAlertAction(title: "Cancel", style: .cancel))

        if let popover = sheet.popoverPresentationController {
            popover.sourceView = view
            popover.sourceRect = CGRect(x: view.bounds.midX, y: view.bounds.midY, width: 0, height: 0)
            popover.permittedArrowDirections = []
        }
        present(sheet, animated: true)
    }

    /// The email sign-in link opens in Safari when tapped in Mail. Copying it and opening it
    /// here signs you in to the app instead.
    private func openCopiedLink() {
        let text = UIPasteboard.general.string?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard let url = URL(string: text), url.scheme?.lowercased() == "https", LinkRouter.isAppHost(url.host) else {
            showAlert(
                title: "No Claude link copied",
                message: "Copy a claude.ai link first, then try again. For the sign-in email, "
                    + "press and hold the link in Mail and choose Copy Link."
            )
            return
        }
        spinner.startAnimating()
        load(url)
    }

    // MARK: - Settings and troubleshooting

    private func showSettings() {
        guard presentedViewController == nil else { return }
        let actions = SettingsViewController.Actions(
            addOnsEnabled: { [weak self] in !(self?.addOnsDisabled ?? false) },
            diagnostics: { [weak self] in self?.diagnosticsText() ?? "" },
            makePrivacyReport: { [weak self] in self?.makePrivacyReport() ?? UIViewController() },
            trackerBlocking: .init(
                isOn: { [weak self] in self?.blockList.isEnabled ?? true },
                set: { [weak self] on in
                    self?.blockList.isEnabled = on
                    DebugLog.shared.info("Settings", "Tracker blocking turned \(on ? "on" : "off")")
                    self?.applyBlockingSettings(trackersChanged: true)
                }
            ),
            styleFix: .init(
                isOn: { AppSettings.styleFixEnabled },
                set: { [weak self] on in
                    AppSettings.styleFixEnabled = on
                    DebugLog.shared.info("Settings", "iOS 17 style fix turned \(on ? "on" : "off")")
                    self?.applyBlockingSettings(trackersChanged: false)
                }
            ),
            pageScripts: .init(
                isOn: { AppSettings.pageScriptsEnabled },
                set: { [weak self] on in
                    AppSettings.pageScriptsEnabled = on
                    DebugLog.shared.info("Settings", "Page scripts turned \(on ? "on" : "off")")
                    self?.applyBlockingSettings(trackersChanged: false)
                }
            ),
            loadTestPage: { [weak self] in self?.loadTestPage() },
            measurePage: { [weak self] in self?.measurePage() },
            reloadWithoutAddOns: { [weak self] in self?.reloadWithoutAddOns() },
            clearCache: { [weak self] in self?.clearCache() },
            signOutAndReset: { [weak self] in self?.signOutAndReset() }
        )
        present(UINavigationController(rootViewController: SettingsViewController(actions: actions)), animated: true)
    }

    /// A tiny page made by the app itself, with no network. If even this stops, WebKit is failing in
    /// this app no matter what page it shows; if it stays up, the problem is specific to claude.ai.
    private func loadTestPage() {
        failedURL = nil
        crashDates.removeAll()
        errorView.isHidden = true
        spinner.startAnimating()
        showingTestPage = true
        webView?.loadHTMLString(Self.testPageHTML, baseURL: nil)
    }

    /// Settings > Measure the Page: reloads the page with the probe installed at document start, then
    /// measures 30 seconds once the page has settled. The reload is the only change; the probe is gone
    /// from later loads.
    private func measurePage() {
        guard let webView = webView else { return }
        probeArmed = true
        installUserScripts(on: webView.configuration.userContentController)
        DebugLog.shared.info("Page activity", "Reloading the page to measure it. Stay in the app until the result is logged: about 45 seconds, longer if the page keeps loading.")
        // The test page has no address to reload, so it is loaded again from its HTML.
        if showingTestPage { loadTestPage() } else { reloadPage() }
    }

    /// Waits for the reloaded page to settle, measures 30 seconds with the probe, then logs what it counted.
    private func runProbeMeasurement() {
        let onTestPage = showingTestPage
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 10_000_000_000)
            guard self?.webView != nil else {
                DebugLog.shared.info("Page activity", "No result: the app went to the background during the measurement")
                return
            }
            // Then wait until the page has stopped loading code and styles (no such loads for 5 seconds), for up to a
            // minute more, so the window measures a page that is idle. Polling doesn't count, so a page that polls
            // still settles.
            let quietScript = "window.__claudeWebProbe ? window.__claudeWebProbe.quietFor() : 0"
            var waited = 0
            var quiet = (await self?.probeNumber(quietScript)) ?? 0
            while quiet < 5000 && waited < 60 {
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                waited += 1
                quiet = (await self?.probeNumber(quietScript)) ?? 0
            }
            let settle = quiet >= 5000
                ? "The page settled after \(waited) s and had been quiet for \(Int(quiet / 1000)) s."
                : "The page did not settle within \(waited) s (its last load was \(Int(quiet / 1000)) s ago); measuring anyway."
            // The style fix, page scripts and tracker blocking are add-ons too, so they read as off once add-ons are off.
            let addOnsOff = self?.addOnsDisabled ?? false
            let addOns = addOnsOff ? "off until the app is reopened" : "on"
            let styleFix = !addOnsOff && AppSettings.styleFixEnabled ? "on" : "off"
            let pageScripts = !addOnsOff && AppSettings.pageScriptsEnabled ? "on" : "off"
            let trackers = !addOnsOff && (self?.blockList.isEnabled ?? false) ? "on" : "off"
            let power = ProcessInfo.processInfo.isLowPowerModeEnabled ? "on" : "off"
            let thermal: String
            switch ProcessInfo.processInfo.thermalState {
            case .nominal: thermal = "nominal"
            case .fair: thermal = "fair"
            case .serious: thermal = "serious"
            case .critical: thermal = "critical"
            @unknown default: thermal = "unknown"
            }
            let appState = "App state: add-ons \(addOns), style fix \(styleFix), page scripts \(pageScripts), tracker blocking \(trackers). Low Power Mode \(power), thermal state \(thermal). \(settle)"
            guard let web = self?.webView else {
                DebugLog.shared.info("Page activity", "No result: the app went to the background during the measurement")
                return
            }
            web.evaluateJavaScript("window.__claudeWebProbe && window.__claudeWebProbe.begin()") { _, _ in }
            try? await Task.sleep(nanoseconds: 30_000_000_000)
            guard let page = self?.webView else {
                DebugLog.shared.info("Page activity", "No result: the app went to the background during the measurement")
                return
            }
            page.evaluateJavaScript(
                "window.__claudeWebProbe ? window.__claudeWebProbe.end() : 'No result: the probe was not on this page'"
            ) { result, _ in
                // The first line names the page. Adding the time keeps two runs from merging in the debug log.
                let lines = ((result as? String) ?? "No result").components(separatedBy: "\n")
                let stamp = DebugLog.timestamp.string(from: Date())
                // The probe names the page by its address, which the test page doesn't have.
                let title = onTestPage ? "Result for the test page" : (lines.first ?? "Result")
                DebugLog.shared.info("Page activity", title + " at " + stamp,
                                     details: ([appState] + Array(lines.dropFirst())).joined(separator: "\n"))
            }
        }
    }

    /// Runs a probe call in the page and returns its number, or 0 when the page has no probe.
    private func probeNumber(_ script: String) async -> Double {
        guard let web = webView else { return 0 }
        return await withCheckedContinuation { (continuation: CheckedContinuation<Double, Never>) in
            web.evaluateJavaScript(script) { result, _ in
                continuation.resume(returning: (result as? NSNumber)?.doubleValue ?? 0)
            }
        }
    }

    /// Takes out everything the app adds to the page (both scripts and the tracker block list) until
    /// the app is next opened, to rule them out as the cause.
    private func reloadWithoutAddOns() {
        addOnsDisabled = true
        let controller = webView?.configuration.userContentController
        controller?.removeAllUserScripts()
        controller?.removeAllContentRuleLists()
        crashDates.removeAll()
        reloadPage()
        showAlert(
            title: "Add-ons are off",
            message: "Claude is loading without the app's scripts and tracker blocking, including the iOS 17 style "
                + "fix, so claude.ai may crash again. Everything comes back the next time you open the app."
        )
    }

    /// For Settings > Copy Diagnostics: what's needed to work out a problem, nothing from conversations.
    private func diagnosticsText() -> String {
        let time = DateFormatter()
        time.dateFormat = "HH:mm:ss"
        let currentPage = webView?.url?.host ?? webView?.url?.scheme ?? "none"
        let appData: String = "App data: " + (CacheJanitor.lastMeasuredSize.map(CacheJanitor.format) ?? "not measured yet")
            + ", last cleared " + (CacheJanitor.lastCleaned.map { DebugLog.timestamp.string(from: $0) } ?? "never")
            + (AppSettings.autoClearCache ? " (automatic clean-up on)" : " (automatic clean-up off)")
        var lines: [String] = [
            "\(AppInfo.name) diagnostics",
            AppInfo.version,
            DeviceInfo.summary,
            "Add-ons (iOS 17 style fix, page scripts, tracker blocking): "
                + (addOnsDisabled ? "off until the app is reopened" : "on"),
            "Style sheets loaded through the iOS 17 fix: \(styleSheetFetcher.loadedSheets), fixed: "
                + (styleSheetFetcher.fixedSheets.isEmpty ? "none" : styleSheetFetcher.fixedSheets.joined(separator: ", ")),
            "iOS 17 style fix: \(!addOnsDisabled && AppSettings.styleFixEnabled ? "on" : "off")"
                + ", page scripts: \(!addOnsDisabled && AppSettings.pageScriptsEnabled ? "on" : "off")",
            "Tracker blocking: \(blockList.isEnabled ? "on" : "off"), \(blockList.hosts.count) addresses",
            "Current page: " + currentPage,
            appData,
            "Pages finished loading this session: \(pagesFinished)",
            "Times the page stopped this session: \(stopLog.count)",
        ]
        lines += stopLog.map { "  \(time.string(from: $0.date))  \($0.reason)" }
        let styleFix = DebugLog.shared.entries.filter { $0.category == "Style fix" }.suffix(15)
        lines += ["", "Style fix activity:"]
        lines += styleFix.isEmpty ? ["  none"] : styleFix.map { "  " + DebugLog.describe($0) }
        let problems = DebugLog.shared.text(onlyProblems: true, limit: 25)
        lines += ["", "Latest problems from the debug log:", problems.isEmpty ? "  none" : problems]
        return lines.joined(separator: "\n")
    }

    private static let testPageHTML = """
    <!doctype html>
    <html><head><meta name="viewport" content="width=device-width, initial-scale=1">
    <style>
      body { font: -apple-system-body; margin: 0; padding: 32px 24px; background: #262624; color: #f0eee6; }
      h1 { font-size: 24px; margin-top: 0; }
      p { line-height: 1.5; color: #c2c0b6; }
      a { color: #d97757; font-weight: 600; }
    </style></head>
    <body>
    <h1>The web view works</h1>
    <p>The app made this page itself, without the internet. If you can read this, WebKit is running.</p>
    <p id="js">JavaScript is <b>not</b> running.</p>
    <p>If this page stays up while claude.ai keeps stopping, the problem is specific to claude.ai on this phone.
    If this page stops too, WebKit itself is failing in this app, which usually comes from something
    installed on the phone, such as a jailbreak tweak.</p>
    <p><a href="https://claude.ai/">Back to Claude</a></p>
    <script>document.getElementById("js").textContent = "JavaScript is running.";</script>
    </body></html>
    """

    private func makePrivacyReport() -> UIViewController {
        let report = NetworkReportViewController(log: networkLog, blockList: blockList)
        report.onFinish = { [weak self] changed in
            // With add-ons off for troubleshooting, the new list waits until the app is next opened.
            guard changed, let self, !self.addOnsDisabled else { return }
            // Scripts that already loaded stay loaded, so reload for the new list to take full effect.
            self.forgetContentRules()
            self.installContentRules { [weak self] in
                self?.reloadPage()
            }
        }
        return report
    }

    /// Fixes a page that is stuck on an old or broken copy of the site; keeps you signed in.
    private func clearCache() {
        CacheJanitor.clean(reason: "You tapped Clear Cache") { [weak self] _ in
            self?.reloadPage()
        }
    }

    private func signOutAndReset() {
        UserDefaults.standard.removeObject(forKey: Self.lastPageKey)
        DebugLog.shared.info("App", "Signed out and reset website data")
        let store = WKWebsiteDataStore.default()
        store.removeData(ofTypes: WKWebsiteDataStore.allWebsiteDataTypes(), modifiedSince: .distantPast) { [weak self] in
            self?.spinner.startAnimating()
            self?.load(WebViewController.homeURL)
        }
    }
}

// MARK: - WKNavigationDelegate

extension WebViewController: WKNavigationDelegate {

    func webView(
        _ webView: WKWebView,
        decidePolicyFor navigationAction: WKNavigationAction,
        decisionHandler: @escaping (WKNavigationActionPolicy) -> Void
    ) {
        if navigationAction.shouldPerformDownload {
            decisionHandler(.download)
            return
        }
        guard let url = navigationAction.request.url else {
            decisionHandler(.allow)
            return
        }
        let destination = LinkRouter.destination(
            for: url,
            mainFrame: navigationAction.targetFrame?.isMainFrame ?? true,
            userTapped: navigationAction.navigationType == .linkActivated
        )
        switch destination {
        case .webView:
            let staysInApp = LinkRouter.isAppHost(url.host) || LinkRouter.isFlowHost(url.host)
            decisionHandler(staysInApp ? .allowWithoutTryingAppLink : .allow)
            if url.scheme == "https" || url.scheme == "http" {
                networkLog.recordNavigation(to: url, mainFrame: navigationAction.targetFrame?.isMainFrame ?? true)
            }
        case .safariSheet:
            decisionHandler(.cancel)
            openInSafariSheet(url)
        case .otherApp:
            decisionHandler(.cancel)
            openInOtherApp(url)
        }
    }

    /// WebKit reports each request a content rule list stopped. This is WebKit's private
    /// `WKNavigationDelegatePrivate` callback (iOS 14 and later), the one Safari's own privacy
    /// counts rely on. If WebKit stopped calling it, blocking would still work; only the
    /// "Blocked This Session" list in the Privacy Report would stay empty.
    @objc(_webView:contentRuleListWithIdentifier:performedAction:forURL:)
    func webView(
        _ webView: WKWebView,
        contentRuleListWithIdentifier identifier: String?,
        performedAction action: AnyObject?,
        forURL url: URL?
    ) {
        networkLog.recordBlocked(url)
    }

    func webView(
        _ webView: WKWebView,
        decidePolicyFor navigationResponse: WKNavigationResponse,
        decisionHandler: @escaping (WKNavigationResponsePolicy) -> Void
    ) {
        if navigationResponse.isForMainFrame, let response = navigationResponse.response as? HTTPURLResponse {
            logResponse(response)
        }
        decisionHandler(navigationResponse.shouldDownload ? .download : .allow)
    }

    private func logResponse(_ response: HTTPURLResponse) {
        let address = Self.shortAddress(response.url)
        if (response.value(forHTTPHeaderField: "cf-mitigated") ?? "").lowercased() == "challenge" {
            DebugLog.shared.info("Loading", "Cloudflare security check on \(address)")
        } else if response.statusCode >= 400 {
            let ray = response.value(forHTTPHeaderField: "cf-ray").map { "\nCloudflare ray: \($0)" } ?? ""
            DebugLog.shared.warning(
                "Loading", "HTTP \(response.statusCode) from \(address)",
                details: HTTPURLResponse.localizedString(forStatusCode: response.statusCode).capitalized + ray
            )
        }
    }

    /// Host and path only, without the query or fragment, which can hold tokens.
    static func shortAddress(_ url: URL?) -> String {
        guard let url else { return "unknown address" }
        guard let host = url.host else { return url.scheme ?? "unknown address" }
        return host + url.path
    }

    func webView(_ webView: WKWebView, navigationAction: WKNavigationAction, didBecome download: WKDownload) {
        download.delegate = self
    }

    func webView(_ webView: WKWebView, navigationResponse: WKNavigationResponse, didBecome download: WKDownload) {
        download.delegate = self
    }

    func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
        beginProgress()
        DebugLog.shared.info("Loading", "Started \(Self.shortAddress(webView.url))")
    }

    func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) {
        errorView.isHidden = true
        // A link on the test page, "Back to Claude", leaves it without going through load(_:).
        if let scheme = webView.url?.scheme, scheme == "http" || scheme == "https" { showingTestPage = false }
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        pagesFinished += 1
        if probeArmed {
            // The probe is in this page already. Take it out of the scripts for later loads.
            probeArmed = false
            installUserScripts(on: webView.configuration.userContentController)
            runProbeMeasurement()
        }
        DebugLog.shared.info("Loading", "Finished \(Self.shortAddress(webView.url))")
        if reportMemoryAfterLoad {
            reportMemoryAfterLoad = false
            DebugLog.shared.info("Memory", "After the page reloaded, cycle \(memoryCycle)", details: MemoryReport.summary(of: webView))
        }
        endProgress()
        spinner.stopAnimating()
        errorView.isHidden = true
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        endProgress()
        handleLoadError(error, pageWasShowing: false)
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        endProgress()
        // The spinner is still up only if nothing has been shown yet.
        handleLoadError(error, pageWasShowing: !spinner.isAnimating)
    }

    /// Only called if WebKit doesn't use the private version below.
    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        webContentStopped(reasonCode: nil)
    }

    /// WebKit's private `WKNavigationDelegatePrivate` version of the callback above, which also says
    /// why the page stopped (`_WKProcessTerminationReason`). When a delegate has it, WebKit calls it
    /// instead of the public one.
    @objc(_webView:webContentProcessDidTerminateWithReason:)
    func webView(_ webView: WKWebView, webContentProcessDidTerminateWithReason reason: Int) {
        webContentStopped(reasonCode: reason)
    }
}

// MARK: - When the page stops

extension WebViewController {

    /// Wording for `_WKProcessTerminationReason`.
    static func describeStop(_ code: Int?) -> String {
        switch code {
        case 0?: return "went over the memory limit"
        case 1?: return "used too much processor time"
        case 2?: return "stopped by the app"
        case 3?: return "crashed"
        case let other?: return "stopped (code \(other))"
        case nil: return "stopped (no reason given)"
        }
    }

    fileprivate func webContentStopped(reasonCode code: Int?) {
        endProgress()
        stopLog.append((date: Date(), reason: Self.describeStop(code) + (addOnsDisabled ? " (add-ons off)" : "")))
        // Only a crash can come from a style sheet, so only then point at the style fix.
        let sheetNote = code == 3
            ? "\nA crash on iOS 17 can come from a style sheet WebKit reads, which the iOS 17 style fix works around."
                + " Settings > Debug Log shows whether a sheet was fixed."
            : ""
        DebugLog.shared.error(
            "Web page", "The page \(Self.describeStop(code))",
            details: "Address: \(Self.shortAddress(webView.url))\n"
                + "WebKit reason code: \(code.map { String($0) } ?? "not given")\n"
                + "App state: \(UIApplication.shared.applicationState == .background ? "background" : "foreground")"
                + sheetNote
        )
        if stopLog.count > 30 {
            stopLog.removeFirst(stopLog.count - 30)
        }

        // Stopped in the background or behind another tab: bring the page back when it's next opened.
        if UIApplication.shared.applicationState == .background || !isOnScreen {
            reloadWhenActive = true
            return
        }

        // The Troubleshoot test page (about:blank) stopping is a result worth showing, not retrying.
        if webView.url?.scheme == "about" {
            failedURL = Self.homeURL
            showError(
                title: "The test page stopped too",
                message: "Even a tiny page the app made itself \(Self.describeStop(code)). So WebKit is failing in "
                    + "this app whatever the page, not because of claude.ai. That usually comes from something "
                    + "installed on the phone, such as a jailbreak tweak that loads into apps or web pages."
                    + "\n\n\(DeviceInfo.summary) · \(AppInfo.version)"
            )
            return
        }

        let now = Date()
        crashDates = crashDates.filter { now.timeIntervalSince($0) < Self.crashWindow } + [now]
        if crashDates.count >= Self.crashLimit {
            failedURL = webView.url ?? Self.homeURL
            showError(title: "Claude keeps stopping", message: stopMessage(code: code))
            return
        }
        reloadPage(resettingStops: false)
    }

    private func stopMessage(code: Int?) -> String {
        let count = crashDates.count
        let advice: String
        switch code {
        case 0?:
            advice = "iOS stopped the page \(count) times because it went over the memory limit for web pages. "
                + "Close other apps and tap Reload."
        case 3?:
            advice = "The page crashed \(count) times in a row. That's a crash, not low memory, so clearing the "
                + "cache won't fix it. Settings & Debug Log shows the details and can narrow down the cause."
        default:
            advice = "iOS stopped the page \(count) times in a short while (\(Self.describeStop(code))). "
                + "Settings & Debug Log shows the details and can narrow down the cause."
        }
        return advice + "\n\n\(DeviceInfo.summary) · \(AppInfo.version)"
    }
}

// MARK: - WKUIDelegate

extension WebViewController: WKUIDelegate {

    func webView(
        _ webView: WKWebView,
        createWebViewWith configuration: WKWebViewConfiguration,
        for navigationAction: WKNavigationAction,
        windowFeatures: WKWindowFeatures
    ) -> WKWebView? {
        let url = navigationAction.request.url
        switch LinkRouter.newWindowDestination(for: url) {
        case .safariSheet:
            if let url { openInSafariSheet(url) }
            return nil
        case .otherApp:
            if let url { openInOtherApp(url) }
            return nil
        case .webView:
            DebugLog.shared.info("Window", "Opened a pop-up for \(Self.shortAddress(url))")
            let popup = PopupViewController(configuration: configuration)
            popup.downloadDelegate = self
            topmostPresented.present(UINavigationController(rootViewController: popup), animated: true)
            return popup.webView
        }
    }

    func webView(
        _ webView: WKWebView,
        requestMediaCapturePermissionFor origin: WKSecurityOrigin,
        initiatedByFrame frame: WKFrameInfo,
        type: WKMediaCaptureType,
        decisionHandler: @escaping (WKPermissionDecision) -> Void
    ) {
        // Claude's own pages (dictation, voice mode) don't need a second web prompt on top of
        // the iOS microphone prompt; anything else asks as usual.
        decisionHandler(LinkRouter.isAppHost(origin.host) ? .grant : .prompt)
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

// MARK: - Errors reported by the page

extension WebViewController {

    /// A message from `PageScripts.errorReporter`: `{ kind, message, details, page }`.
    fileprivate func logPageError(_ body: Any) {
        guard let report = body as? [String: Any], let message = report["message"] as? String else { return }
        let kind = report["kind"] as? String ?? "exception"
        var details = report["details"] as? String ?? ""
        if let page = report["page"] as? String, !page.isEmpty {
            details += (details.isEmpty ? "" : "\n") + "Page: \(page)"
        }

        switch kind {
        case "resource":
            // A file that didn't load. Trackers the app blocks are expected to fail, so they're only noted.
            if let url = URL(string: report["url"] as? String ?? ""), let host = url.host,
               let rule = blockList.coveringEntry(for: host) {
                DebugLog.shared.info("Blocked", "\(message) (on the tracker list as \(rule))", details: details)
            } else {
                DebugLog.shared.warning("Page", message, details: details)
            }
        case "csp":
            DebugLog.shared.warning("Page", message, details: details)
        default:
            DebugLog.shared.error("Page", message, details: details)
        }
    }
}

// MARK: - WKScriptMessageHandler

extension WebViewController: WKScriptMessageHandler {

    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        // Pop-ups share this configuration; only the main page counts.
        guard message.webView === webView else { return }

        if message.name == PageScripts.networkMessage {
            networkLog.recordBatch(message.body)
            return
        }
        if message.name == PageScripts.pageErrorMessage {
            logPageError(message.body)
            return
        }
        guard message.name == PageScripts.pageColorsMessage,
              let body = message.body as? [String: Any],
              let top = UIColor(rgbComponents: body["top"]),
              let bottom = UIColor(rgbComponents: body["bottom"]) else { return }
        applyPageColors(top: top, bottom: bottom)
    }
}

// MARK: - WKDownloadDelegate

extension WebViewController: WKDownloadDelegate {

    func download(
        _ download: WKDownload,
        decideDestinationUsing response: URLResponse,
        suggestedFilename: String,
        completionHandler: @escaping (URL?) -> Void
    ) {
        let folder = Self.downloadsFolder
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        } catch {
            completionHandler(nil)
            return
        }
        var name = (suggestedFilename as NSString).lastPathComponent
        if name.isEmpty || name == "/" {
            name = "download"
        }
        let destination = folder.appendingPathComponent(name)
        try? FileManager.default.removeItem(at: destination)
        downloads[download] = destination
        completionHandler(destination)
    }

    func downloadDidFinish(_ download: WKDownload) {
        DebugLog.shared.info("Download", "Downloaded \(downloads[download]?.lastPathComponent ?? "a file")")
        guard let file = downloads.removeValue(forKey: download) else { return }
        // The share sheet offers Save to Files, Save Image, AirDrop and so on.
        share(file)
    }

    func download(_ download: WKDownload, didFailWithError error: Error, resumeData: Data?) {
        downloads.removeValue(forKey: download)
        DebugLog.shared.error("Download", "Download failed: \(error.localizedDescription)")
        showAlert(title: "Download failed", message: error.localizedDescription)
    }
}
