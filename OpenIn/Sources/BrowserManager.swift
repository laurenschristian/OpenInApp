import AppKit

final class BrowserManager: ObservableObject {
    static let shared = BrowserManager()
    @Published var browsers: [Browser] = []
    @Published var browserOptions: [Browser] = []
    private let selfBundleID = Bundle.main.bundleIdentifier ?? "com.lgn.openin"

    static let chromiumProfilePaths: [String: String] = [
        "com.brave.browser": "BraveSoftware/Brave-Browser",
        "com.brave.browser.beta": "BraveSoftware/Brave-Browser-Beta",
        "com.brave.browser.nightly": "BraveSoftware/Brave-Browser-Nightly",
        "com.google.chrome": "Google/Chrome",
        "com.google.chrome.beta": "Google/Chrome Beta",
        "com.google.chrome.dev": "Google/Chrome Dev",
        "com.google.chrome.canary": "Google/Chrome Canary",
        "org.chromium.chromium": "Chromium",
        "com.microsoft.edgemac": "Microsoft Edge",
        "com.microsoft.edgemac.beta": "Microsoft Edge Beta",
        "com.microsoft.edgemac.dev": "Microsoft Edge Dev",
        "com.vivaldi.vivaldi": "Vivaldi",
        "net.imput.helium": "net.imput.helium",
    ]
    private let reloadQueue = DispatchQueue(label: "openin.browsers", qos: .userInitiated)

    init() {
        reload()
    }

    func reloadInBackground() {
        let pinned = RulesEngine.shared.config.pinnedBrowserIDs
        reloadQueue.async { [weak self] in self?.reload(pinned: pinned) }
    }

    func reload(pinned pinnedIDs: [String]? = nil) {
        var seen = Set<String>()
        var result: [Browser] = []

        let handlers = LSCopyAllHandlersForURLScheme("https" as CFString)?.takeRetainedValue() as? [String] ?? []
        for bundleID in handlers {
            let bid = bundleID.lowercased()
            guard bid != selfBundleID.lowercased(), !seen.contains(bid) else { continue }
            seen.insert(bid)

            guard let appURL = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) else { continue }
            let name = FileManager.default.displayName(atPath: appURL.path)
                .replacingOccurrences(of: ".app", with: "")
            result.append(Browser(bundleID: bundleID, name: name))
        }

        result.sort { a, b in
            let order = ["com.apple.safari": 0, "com.google.chrome": 1, "org.mozilla.firefox": 2]
            let oa = order[a.bundleID.lowercased()] ?? 99
            let ob = order[b.bundleID.lowercased()] ?? 99
            if oa != ob { return oa < ob }
            return a.name.localizedCaseInsensitiveCompare(b.name) == .orderedAscending
        }

        var options: [Browser] = []
        for browser in result {
            let profiles = detectProfiles(for: browser)
            if profiles.count <= 1 {
                options.append(browser)
            } else {
                for (dir, displayName) in profiles {
                    options.append(Browser(
                        bundleID: browser.bundleID,
                        name: "\(browser.name) (\(displayName))",
                        profileDir: dir,
                        profileName: displayName
                    ))
                }
            }
        }

        // Sort options: pinned profiles first, then alphabetical
        let pinned = pinnedIDs ?? RulesEngine.shared.config.pinnedBrowserIDs

        options.sort { a, b in
            let aPin = pinned.firstIndex(of: a.id)
            let bPin = pinned.firstIndex(of: b.id)
            // Pinned items come first, in pinned order
            if let ai = aPin, let bi = bPin { return ai < bi }
            if aPin != nil { return true }
            if bPin != nil { return false }
            // Then alphabetical
            return a.name.localizedCaseInsensitiveCompare(b.name) == .orderedAscending
        }

        if Thread.isMainThread {
            self.browsers = result
            self.browserOptions = options
        } else {
            DispatchQueue.main.async {
                self.browsers = result
                self.browserOptions = options
            }
        }
    }

    /// Accepts a bare bundle ID or a profile option ID ("bundle::profileDir").
    func browser(for id: String) -> Browser? {
        let key = id.lowercased()
        if let option = browserOptions.first(where: { $0.id.lowercased() == key }) { return option }
        let bid = key.components(separatedBy: "::")[0]
        guard let base = browsers.first(where: { $0.bundleID.lowercased() == bid }) else { return nil }
        if key.contains("::") {
            let dir = String(id[id.range(of: "::")!.upperBound...])
            return Browser(bundleID: base.bundleID, name: base.name, profileDir: dir, profileName: dir)
        }
        return base
    }

    /// Last resort when the target app is gone: never hand the URL back to LaunchServices, which would route it to OpenIn again.
    func openFallback(_ url: URL, excluding bundleID: String? = nil) {
        let config = RulesEngine.shared.config
        if let id = config.defaultBrowserID, let b = browser(for: id),
           b.bundleID.lowercased() != bundleID?.lowercased() {
            b.open(url, profile: b.profileDir == nil ? config.defaultBrowserProfile : nil)
            return
        }
        guard let b = browsers.first(where: { $0.bundleID.lowercased() != bundleID?.lowercased() }),
              let appURL = NSWorkspace.shared.urlForApplication(withBundleIdentifier: b.bundleID) else { return }
        NSWorkspace.shared.open([url], withApplicationAt: appURL, configuration: NSWorkspace.OpenConfiguration())
    }

    func browserOption(for id: String) -> Browser? {
        browserOptions.first { $0.id.lowercased() == id.lowercased() }
    }

    func setAsDefaultBrowser() {
        LSSetDefaultHandlerForURLScheme("http" as CFString, selfBundleID as CFString)
        LSSetDefaultHandlerForURLScheme("https" as CFString, selfBundleID as CFString)
    }

    var isDefaultBrowser: Bool {
        guard let current = LSCopyDefaultHandlerForURLScheme("https" as CFString)?.takeRetainedValue() as String? else {
            return false
        }
        return current.lowercased() == selfBundleID.lowercased()
    }

    // MARK: - Profile Detection

    private func detectProfiles(for browser: Browser) -> [(dir: String, name: String)] {
        let bid = browser.bundleID.lowercased()

        if let chromiumDir = Self.chromiumProfilePaths[bid] {
            return detectChromiumProfiles(appSupportSubdir: chromiumDir)
        }

        if bid == "org.mozilla.firefox" {
            return detectFirefoxProfiles()
        }

        return []
    }

    // macOS blocks unsigned/ad-hoc apps from reading other apps' data without Full Disk Access,
    // so remember the last good read in ~/.config/openin/profiles.json (also seedable via `make profiles`).
    static let profileCacheURL = AppConfig.configURL.deletingLastPathComponent().appendingPathComponent("profiles.json")

    private func cachedProfiles(_ key: String, fresh: [(String, String)]?) -> [(dir: String, name: String)] {
        var cache = (try? Data(contentsOf: Self.profileCacheURL))
            .flatMap { try? JSONDecoder().decode([String: [[String]]].self, from: $0) } ?? [:]
        if let fresh {
            let rows = fresh.map { [$0.0, $0.1] }
            if cache[key] != rows {
                cache[key] = rows
                if let data = try? JSONEncoder().encode(cache) { try? data.write(to: Self.profileCacheURL, options: .atomic) }
            }
            return fresh
        }
        return (cache[key] ?? []).compactMap { $0.count == 2 ? ($0[0], $0[1]) : nil }
    }

    private func detectChromiumProfiles(appSupportSubdir: String) -> [(dir: String, name: String)] {
        let localStateURL = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support")
            .appendingPathComponent(appSupportSubdir)
            .appendingPathComponent("Local State")

        guard let data = try? Data(contentsOf: localStateURL),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let profile = json["profile"] as? [String: Any],
              let infoCache = profile["info_cache"] as? [String: Any] else {
            return cachedProfiles(appSupportSubdir, fresh: nil)
        }

        var profiles: [(String, String)] = []
        for (dirName, value) in infoCache {
            guard let info = value as? [String: Any], info["is_ephemeral"] as? Bool != true else { continue }
            profiles.append((dirName, info["name"] as? String ?? dirName))
        }
        profiles.sort { $0.0.localizedStandardCompare($1.0) == .orderedAscending }
        return cachedProfiles(appSupportSubdir, fresh: profiles)
    }

    private func detectFirefoxProfiles() -> [(dir: String, name: String)] {
        let home = FileManager.default.homeDirectoryForCurrentUser
        let iniURL = home.appendingPathComponent("Library/Application Support/Firefox/profiles.ini")

        guard let contents = try? String(contentsOf: iniURL, encoding: .utf8) else {
            return cachedProfiles("Firefox", fresh: nil)
        }

        var profiles: [(String, String)] = []
        var currentName: String?
        var currentPath: String?

        // `-P` takes the profile name, so the name doubles as the profile "dir"
        func flush() {
            if let name = currentName, currentPath != nil {
                profiles.append((name, name))
            }
            currentName = nil
            currentPath = nil
        }

        for line in contents.components(separatedBy: .newlines) {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("[") {
                flush()
                continue
            }
            let parts = trimmed.split(separator: "=", maxSplits: 1)
            guard parts.count == 2 else { continue }
            let key = parts[0].trimmingCharacters(in: .whitespaces)
            let val = parts[1].trimmingCharacters(in: .whitespaces)
            switch key {
            case "Name": currentName = val
            case "Path": currentPath = val
            default: break
            }
        }
        flush()

        return cachedProfiles("Firefox", fresh: profiles)
    }
}
