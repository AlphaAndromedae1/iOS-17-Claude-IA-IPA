import Foundation

/// Looks for a newer release of the app on GitHub. TrollStore Lite installs it from a link, once
/// Settings > URL Scheme Enabled is on there.
enum Updater {
    struct Update {
        let version: String
        let installLink: URL
    }

    private static let repository = "AlphaAndromedae1/iOS-17-Claude-IA-IPA"

    private struct Release: Decodable {
        struct Asset: Decodable {
            let name: String
            let browser_download_url: URL
        }
        let tag_name: String
        let assets: [Asset]
    }

    /// The latest release if it's newer than `current`, else nil.
    static func check(current: String) async throws -> Update? {
        let url = URL(string: "https://api.github.com/repos/\(repository)/releases/latest")!
        let (data, response) = try await URLSession.shared.data(from: url)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard status == 200 else {
            throw NSError(domain: "Updater", code: status,
                          userInfo: [NSLocalizedDescriptionKey: "GitHub answered \(status)."])
        }
        return try update(in: data, current: current)
    }

    static func update(in data: Data, current: String) throws -> Update? {
        let release = try JSONDecoder().decode(Release.self, from: data)
        let version = String(release.tag_name.drop { $0 == "v" })
        // Only an IPA from this repository's own releases is ever handed to the installer.
        guard version.compare(current, options: .numeric) == .orderedDescending,
              let ipa = release.assets.first(where: { $0.name == "ClaudeWeb.ipa" })?.browser_download_url,
              ipa.scheme == "https", ipa.host == "github.com",
              ipa.path.hasPrefix("/\(repository)/releases/download/") else { return nil }
        var link = URLComponents(string: "apple-magnifier://install")!
        link.queryItems = [URLQueryItem(name: "url", value: ipa.absoluteString)]
        return Update(version: version, installLink: link.url!)
    }
}
