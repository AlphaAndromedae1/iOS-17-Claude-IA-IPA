import UIKit
import WebKit

extension Notification.Name {
    /// The PC address or the Groq key changed, and with it which tabs there are.
    static let extraTabsDidChange = Notification.Name("ExtraTabsDidChange")
}

/// The chats running on your own PC (llama.cpp's web page), reached over Tailscale.
/// The PC's address is typed in Settings and kept on the phone; it is never part of the code.
@MainActor
enum LocalAI {

    struct Chat {
        let name: String
        let icon: String
        let port: Int
    }

    static let chats = [
        Chat(name: "Glimmer", icon: "desktopcomputer", port: 8088),
        Chat(name: "Quick Chat", icon: "bolt", port: 8086),
    ]

    private static let hostKey = "LocalAIHost"

    /// The PC's name, such as "my-pc.example.ts.net". Nil until it has been set, and then there are no PC tabs.
    static var host: String? {
        get { UserDefaults.standard.string(forKey: hostKey) }
        set {
            guard newValue != host else { return }
            UserDefaults.standard.set(newValue, forKey: hostKey)
            NotificationCenter.default.post(name: .extraTabsDidChange, object: nil)
        }
    }

    /// Storage of its own, apart from claude.ai's. The PC's pages can't see the Claude sign-in, and `CacheJanitor`,
    /// which clears the offline databases of the default store, doesn't delete these chats: the page keeps them there.
    @available(iOS 17.0, *)
    static var dataStore: WKWebsiteDataStore {
        WKWebsiteDataStore(forIdentifier: UUID(uuidString: "6E0B1D0C-6C0E-4B7B-9B57-3C1F0A6D8E21")!)
    }

    /// The PC's name out of what was typed or pasted: a bare name, or a full link with a port.
    static func parseHost(_ text: String) -> String? {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let link = text.contains("://") ? text : "https://" + text
        guard let host = URLComponents(string: link)?.host?.lowercased(), host.contains(".") else { return nil }
        return host
    }

    static func url(host: String, port: Int) -> URL? {
        var parts = URLComponents()
        parts.scheme = "https"
        parts.host = host
        parts.port = port
        parts.path = "/"
        return parts.url
    }

    static func editAddress(from presenter: UIViewController, completion: @escaping () -> Void = {}) {
        let alert = UIAlertController(
            title: "PC address",
            message: "Your PC's Tailscale name, ending in .ts.net. Leave it empty to remove the PC tabs.",
            preferredStyle: .alert
        )
        alert.addTextField { field in
            field.text = host
            field.placeholder = "my-pc.example.ts.net"
            field.keyboardType = .URL
            field.autocapitalizationType = .none
            field.autocorrectionType = .no
            field.clearButtonMode = .whileEditing
        }
        alert.addAction(UIAlertAction(title: "Cancel", style: .cancel))
        alert.addAction(UIAlertAction(title: "Save", style: .default) { [weak alert, weak presenter] _ in
            let text = alert?.textFields?.first?.text?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            if text.isEmpty {
                host = nil
            } else if let parsed = parseHost(text) {
                host = parsed
            } else {
                presenter?.showAlert(title: "That isn't an address", message: "It should look like my-pc.example.ts.net.")
            }
            completion()
        })
        presenter.present(alert, animated: true)
    }
}

/// Lets a PC or Groq page go once nobody needs it, so the app doesn't hold on to WebKit's memory: after a while in
/// the background, as `WebViewController` does with Claude's, or behind another tab. A quick switch keeps the page.
@MainActor
final class PageUnloader: NSObject {

    /// iOS gives about 30 seconds of background time; an answer being written gets most of it to finish.
    private static let delay: TimeInterval = 20
    /// How long another tab can show first. A page that is still answering then is left alone and asked again later.
    private static let hiddenDelay: TimeInterval = 600
    private static let busyDelay: TimeInterval = 60

    private let isAnswering: () async -> Bool
    private let unload: () -> Void
    private var hiddenWait: Task<Void, Never>?
    private var task: UIBackgroundTaskIdentifier = .invalid
    private var pending: DispatchWorkItem?

    init(isAnswering: @escaping () async -> Bool, unload: @escaping () -> Void) {
        self.isAnswering = isAnswering
        self.unload = unload
        super.init()
        let center = NotificationCenter.default
        center.addObserver(self, selector: #selector(appDidEnterBackground),
                           name: UIApplication.didEnterBackgroundNotification, object: nil)
        center.addObserver(self, selector: #selector(cancel),
                           name: UIApplication.willEnterForegroundNotification, object: nil)
    }

    func tabHidden() {
        hiddenWait?.cancel()
        hiddenWait = Task { [weak self] in
            var delay = Self.hiddenDelay
            while true {
                try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
                guard !Task.isCancelled, let self else { return }
                let answering = await self.isAnswering()
                if Task.isCancelled { return }  // the tab was opened during the check
                if !answering {
                    self.unload()
                    return
                }
                delay = Self.busyDelay
            }
        }
    }

    func tabShown() {
        hiddenWait?.cancel()
        hiddenWait = nil
    }

    @objc private func appDidEnterBackground() {
        cancel()
        task = UIApplication.shared.beginBackgroundTask(withName: "PageUnload") { [weak self] in self?.finish() }
        guard task != .invalid else {
            finish()  // iOS is about to suspend the app: unload now
            return
        }
        let work = DispatchWorkItem { [weak self] in Task { @MainActor in self?.finish() } }
        pending = work
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.delay, execute: work)
    }

    private func finish() {
        // The app may have come back between the timer and this call.
        if UIApplication.shared.applicationState == .background { unload() }
        cancel()
    }

    @objc private func cancel() {
        pending?.cancel()
        pending = nil
        guard task != .invalid else { return }
        UIApplication.shared.endBackgroundTask(task)
        task = .invalid
    }
}

/// Claude, plus a tab for each chat on the PC and one for Groq. With neither set up there is no tab bar.
final class MainTabController: UITabBarController {

    private let claude = WebViewController()

    override var childForStatusBarStyle: UIViewController? { selectedViewController }

    override func viewDidLoad() {
        super.viewDidLoad()
        claude.tabBarItem = UITabBarItem(title: "Claude", image: UIImage(systemName: "sparkles"), selectedImage: nil)
        updateTabs()
        NotificationCenter.default.addObserver(
            self, selector: #selector(updateTabs), name: .extraTabsDidChange, object: nil
        )
    }

    @objc private func updateTabs() {
        let selected = selectedIndex
        var tabs: [UIViewController] = [claude]
        if #available(iOS 17.0, *), let host = LocalAI.host {
            for chat in LocalAI.chats {
                guard let url = LocalAI.url(host: host, port: chat.port) else { continue }
                let screen = LocalChatViewController(name: chat.name, homeURL: url)
                screen.tabBarItem = UITabBarItem(title: chat.name, image: UIImage(systemName: chat.icon), selectedImage: nil)
                tabs.append(screen)
            }
        }
        if #available(iOS 17.0, *), GroqKey.isSet {
            let groq = GroqChatViewController()
            groq.tabBarItem = UITabBarItem(title: "Groq", image: UIImage(systemName: "cloud"), selectedImage: nil)
            tabs.append(groq)
        }
        setViewControllers(tabs, animated: false)
        selectedIndex = tabs.indices.contains(selected) ? selected : 0
        tabBar.isHidden = tabs.count == 1
    }
}
