import Foundation
import WebKit

/// The rules half of the iOS 17.3 style fix: WebKit isn't allowed to load style sheets from Claude's
/// own servers itself, so it never parses the originals that crash it. `Shared/style-fix.js` loads
/// each of them instead and adds a corrected copy to the page. A content rule list is checked
/// before a request is even made, so unlike changing the `<link>` from a script there's no race
/// with the download.
enum StyleFixRules {

    static let identifier = "ClaudeWebStyleFix"

    /// Keep in step with `OWN_HOST` in `Shared/style-fix.js`.
    static let hosts = ["claude.ai", "claude.com", "anthropic.com"]

    @MainActor
    static func compile(completion: @escaping (WKContentRuleList?) -> Void) {
        let rules: [[String: Any]] = hosts.map { host in
            let pattern = "^https?://([^:/]+\\.)?" + host.replacingOccurrences(of: ".", with: "\\.") + "[:/]"
            return [
                "trigger": ["url-filter": pattern, "resource-type": ["style-sheet"]],
                "action": ["type": "block"],
            ]
        }
        guard let data = try? JSONSerialization.data(withJSONObject: rules),
              let json = String(data: data, encoding: .utf8) else {
            completion(nil)
            return
        }
        ContentRuleLists.load(identifier: identifier, json: json) { list, error in
            if let error {
                DebugLog.shared.error(
                    "Style fix", "Couldn't install the iOS 17 style fix rules",
                    details: error.localizedDescription + "\nWithout them, claude.ai may crash on iOS 17.3."
                )
            }
            completion(list)
        }
    }
}

/// The native half of `Shared/style-fix.js` in the app.
///
/// The page script downloads claude.ai's style sheets itself, but browsers only let a page read a
/// file from another server if that server allows it (CORS). When it doesn't, the script asks the
/// app, which isn't bound by that rule, to download the file. It sends the page's cookies and user
/// agent so the request looks like the page's own. Only .css files on Claude's own domains are
/// fetched, and only for Claude's own pages.
///
/// The script also reports each sheet it had to fix, which Settings > Copy Diagnostics lists.
@MainActor
final class StyleSheetFetcher: NSObject, WKScriptMessageHandlerWithReply {

    /// File names of the style sheets fixed this session.
    private(set) var fixedSheets: [String] = []
    /// Style sheets the page script loaded in WebKit's place this session, fixed or not.
    private(set) var loadedSheets = 0

    func userContentController(
        _ userContentController: WKUserContentController,
        didReceive message: WKScriptMessage,
        replyHandler: @escaping (Any?, String?) -> Void
    ) {
        guard let body = message.body as? [String: Any] else {
            replyHandler(nil, "Unexpected message")
            return
        }

        // Routine work isn't logged: only failures, the check after a page loads, and unexpected sheets.
        if let fixed = body["fixed"] as? String {
            let name = URL(string: fixed)?.lastPathComponent ?? fixed
            let changes = ((body["count"] as? NSNumber)?.intValue ?? 0) + ((body["hasCount"] as? NSNumber)?.intValue ?? 0)
            loadedSheets += 1
            if changes > 0 && !fixedSheets.contains(name) && fixedSheets.count < 50 {
                fixedSheets.append(name)
            }
            replyHandler(nil, nil)
            return
        }

        if let failed = body["failed"] as? String {
            DebugLog.shared.error(
                "Style fix", "Couldn't load \(URL(string: failed)?.lastPathComponent ?? failed)",
                details: "The page will be missing these styles.\n"
                    + "Reason: \(body["error"] as? String ?? "unknown")\nFile: \(failed.components(separatedBy: "?")[0])"
            )
            replyHandler(nil, nil)
            return
        }

        if body["runtime"] != nil {
            replyHandler(nil, nil)
            return
        }

        if let check = body["check"] as? String {
            func number(_ key: String) -> Int { (body[key] as? NSNumber)?.intValue ?? 0 }
            func names(_ key: String) -> String {
                let list = body[key] as? [String] ?? []
                return list.isEmpty ? "none" : list.joined(separator: ", ")
            }
            let missing = body["missing"] as? [String] ?? []
            let mismatched = body["mismatched"] as? [String] ?? []
            let off = body["off"] as? [String] ?? []
            var details = "Claude style sheet links: \(number("links")), without a corrected copy: " + names("missing")
            details += "\nCorrected copies in the page: \(number("copies")), in use: \(number("inUse")), "
            details += "rules: \(number("rules")), media: \((body["media"] as? [String] ?? []).joined(separator: ", "))"
            details += "\nCopies made since the page opened: \(number("made"))"
            details += "\nStyle sheets in the page: \(number("sheets")), constructed: \(number("adopted")), "
            details += "frames: \(number("frames"))\nFont: \(body["font"] as? String ?? "")"
            details += "\nCopies whose media differs from their link: " + names("mismatched")
            details += "\nCopies switched off (media not all): " + names("off")
            if missing.isEmpty && mismatched.isEmpty && off.isEmpty && number("inUse") == number("copies") {
                DebugLog.shared.info("Style fix", "Checked \(check)", details: details)
            } else {
                DebugLog.shared.warning("Style fix", "Styles missing on \(check)", details: details)
            }
            replyHandler(nil, nil)
            return
        }

        if let seen = body["seen"] as? String {
            let address = seen.components(separatedBy: "?")[0]
            DebugLog.shared.info(
                "Style fix", "Style sheet from another server: \(URL(string: seen)?.host ?? address)",
                details: "The iOS 17 style fix only covers Claude's own servers, so WebKit loads this one "
                    + "itself. If the page still crashes, this could be the file.\nFile: \(address)"
            )
            replyHandler(nil, nil)
            return
        }

        // Any frame can send this, an artifact included, and the request carries claude.ai's cookies:
        // answer only Claude's own pages, and only for style sheets, so nothing else can read the API.
        let frameHost = message.frameInfo.securityOrigin.host.lowercased()
        guard StyleFixRules.hosts.contains(where: { frameHost == $0 || frameHost.hasSuffix("." + $0) }),
              let string = body["url"] as? String,
              let url = URL(string: string),
              url.scheme == "https",
              url.path.lowercased().hasSuffix(".css"),
              let host = url.host?.lowercased(),
              LinkRouter.isAppHost(host) else {
            replyHandler(nil, "Only Claude's own style sheets can be fetched")
            return
        }
        let userAgent = body["userAgent"] as? String

        WKWebsiteDataStore.default().httpCookieStore.getAllCookies { cookies in
            var request = URLRequest(url: url, cachePolicy: .useProtocolCachePolicy, timeoutInterval: 30)
            request.setValue("text/css,*/*;q=0.1", forHTTPHeaderField: "Accept")
            if let userAgent, !userAgent.isEmpty {
                request.setValue(userAgent, forHTTPHeaderField: "User-Agent")
            }
            let matching = cookies.filter { cookie in
                let domain = cookie.domain.hasPrefix(".") ? String(cookie.domain.dropFirst()) : cookie.domain
                return host == domain || host.hasSuffix("." + domain)
            }
            for (field, value) in HTTPCookie.requestHeaderFields(with: matching) {
                request.setValue(value, forHTTPHeaderField: field)
            }

            URLSession.shared.dataTask(with: request) { data, response, error in
                let status = (response as? HTTPURLResponse)?.statusCode ?? 0
                let text = data.flatMap { String(data: $0, encoding: .utf8) ?? String(data: $0, encoding: .isoLatin1) }
                DispatchQueue.main.async {
                    if let text, (200..<300).contains(status) {
                        replyHandler(text, nil)
                    } else {
                        replyHandler(nil, error?.localizedDescription ?? "HTTP \(status)")
                    }
                }
            }.resume()
        }
    }
}
