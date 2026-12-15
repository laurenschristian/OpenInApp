import AppKit

struct Browser: Identifiable, Codable, Hashable {
    let bundleID: String
    let name: String
    var profileDir: String?
    var profileName: String?

    var id: String {
        if let profileDir = profileDir {
            return "\(bundleID)::\(profileDir)"
        }
        return bundleID
    }

    private static var iconCache: [String: NSImage] = [:]

    var icon: NSImage {
        if let cached = Self.iconCache[bundleID] { return cached }
        let image = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID)
            .map { NSWorkspace.shared.icon(forFile: $0.path) } ?? NSWorkspace.shared.icon(for: .applicationBundle)
        Self.iconCache[bundleID] = image
        return image
    }

    var isChromium: Bool {
        let bid = bundleID.lowercased()
        return BrowserManager.chromiumProfilePaths[bid] != nil
            || ["chrome", "chromium", "brave", "edge", "vivaldi", "thebrowser", "helium", "opera"].contains { bid.contains($0) }
    }

    var isFirefox: Bool { bundleID.lowercased().contains("firefox") }

    func open(_ url: URL, profile: String? = nil, incognito: Bool = false) {
        guard let appURL = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) else {
            BrowserManager.shared.openFallback(url, excluding: bundleID)
            return
        }
        let activate = RulesEngine.shared.config.activateBrowser
        let config = NSWorkspace.OpenConfiguration()
        config.activates = activate

        var args: [String] = []
        let effectiveProfile = profile ?? profileDir
        if isChromium {
            if incognito { args.append("--incognito") }
            if let effectiveProfile { args.append("--profile-directory=\(effectiveProfile)") }
        } else if isFirefox {
            if incognito { args.append("-private-window") }
            if let effectiveProfile { args.append(contentsOf: ["-P", effectiveProfile]) }
        }

        guard !args.isEmpty else {
            NSWorkspace.shared.open([url], withApplicationAt: appURL, configuration: config)
            return
        }

        // A running browser ignores launch args; a fresh instance hands them to the running one and exits.
        // Launching via LaunchServices (not Process) keeps TCC prompts attributed to the browser, not OpenIn.
        config.arguments = args + [url.absoluteString]
        config.createsNewApplicationInstance = true
        let bid = bundleID
        NSWorkspace.shared.openApplication(at: appURL, configuration: config) { _, _ in
            guard activate else { return }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) {
                guard let app = NSRunningApplication.runningApplications(withBundleIdentifier: bid)
                    .min(by: { ($0.launchDate ?? .distantFuture) < ($1.launchDate ?? .distantFuture) }) else { return }
                NSApp.yieldActivation(to: app)
                app.activate(from: .current, options: [])
            }
        }
    }
}

struct Rule: Identifiable, Codable {
    var id: String = UUID().uuidString
    var name: String
    var pattern: String
    var isRegex: Bool = false
    var sourceAppBundleID: String?
    var targetBrowserID: String
    var browserProfile: String?
    var openIncognito: Bool = false
    var enabled: Bool = true
    var timeStart: String?
    var timeEnd: String?

    init(id: String = UUID().uuidString, name: String, pattern: String, isRegex: Bool = false,
         sourceAppBundleID: String? = nil, targetBrowserID: String, browserProfile: String? = nil,
         openIncognito: Bool = false, enabled: Bool = true,
         timeStart: String? = nil, timeEnd: String? = nil) {
        self.id = id; self.name = name; self.pattern = pattern; self.isRegex = isRegex
        self.sourceAppBundleID = sourceAppBundleID; self.targetBrowserID = targetBrowserID
        self.browserProfile = browserProfile; self.openIncognito = openIncognito; self.enabled = enabled
        self.timeStart = timeStart; self.timeEnd = timeEnd
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = (try? c.decode(String.self, forKey: .id)) ?? UUID().uuidString
        name = try c.decode(String.self, forKey: .name)
        pattern = try c.decode(String.self, forKey: .pattern)
        isRegex = (try? c.decode(Bool.self, forKey: .isRegex)) ?? false
        sourceAppBundleID = try? c.decode(String.self, forKey: .sourceAppBundleID)
        targetBrowserID = try c.decode(String.self, forKey: .targetBrowserID)
        browserProfile = try? c.decode(String.self, forKey: .browserProfile)
        openIncognito = (try? c.decode(Bool.self, forKey: .openIncognito)) ?? false
        enabled = (try? c.decode(Bool.self, forKey: .enabled)) ?? true
        timeStart = try? c.decode(String.self, forKey: .timeStart)
        timeEnd = try? c.decode(String.self, forKey: .timeEnd)
    }

    private static var regexCache: [String: NSRegularExpression] = [:]

    static func regex(_ pattern: String) -> NSRegularExpression? {
        if let cached = regexCache[pattern] { return cached }
        let compiled = try? NSRegularExpression(pattern: pattern, options: .caseInsensitive)
        regexCache[pattern] = compiled
        return compiled
    }

    var hasTimeWindow: Bool {
        Self.minutesOfDay(timeStart) != nil && Self.minutesOfDay(timeEnd) != nil
    }

    static func minutesOfDay(_ hhmm: String?) -> Int? {
        guard let hhmm else { return nil }
        let parts = hhmm.split(separator: ":")
        guard parts.count == 2, let h = Int(parts[0]), let m = Int(parts[1]),
              (0...23).contains(h), (0...59).contains(m) else { return nil }
        return h * 60 + m
    }

    func matches(url: URL, sourceApp: String?, now: Date = Date()) -> Bool {
        guard enabled else { return false }

        if let requiredSource = sourceAppBundleID, !requiredSource.isEmpty {
            guard let source = sourceApp, source.lowercased() == requiredSource.lowercased() else { return false }
        }

        if let start = Self.minutesOfDay(timeStart), let end = Self.minutesOfDay(timeEnd) {
            let comps = Calendar.current.dateComponents([.hour, .minute], from: now)
            let minute = (comps.hour ?? 0) * 60 + (comps.minute ?? 0)
            // start > end means the window wraps past midnight (e.g. 22:00 to 06:00)
            let inWindow = start <= end ? (minute >= start && minute < end) : (minute >= start || minute < end)
            if !inWindow { return false }
        }

        let host = url.host ?? ""
        let fullURL = url.absoluteString

        if isRegex {
            return Self.regex(pattern)?.firstMatch(in: fullURL, range: NSRange(fullURL.startIndex..., in: fullURL)) != nil
        }

        // Glob-style matching
        let p = pattern.lowercased()
        let h = host.lowercased()
        let u = fullURL.lowercased()

        if p.hasPrefix("*.") {
            let suffix = String(p.dropFirst(2))
            return h.hasSuffix(suffix) || h == suffix
        }
        if p.contains("*") {
            let parts = p.split(separator: "*", omittingEmptySubsequences: false).map(String.init)
            var searchIn = u
            for part in parts {
                guard !part.isEmpty else { continue }
                guard let range = searchIn.range(of: part) else { return false }
                searchIn = String(searchIn[range.upperBound...])
            }
            return true
        }
        return h == p || u.contains(p)
    }
}

struct URLRewriteRule: Identifiable, Codable {
    var id: String = UUID().uuidString
    var name: String
    var enabled: Bool = true
    var type: RewriteType

    enum RewriteType: Codable {
        case stripQueryParams([String])
        case forceHTTPS
        case regexReplace(pattern: String, replacement: String)
    }
}

struct RecentURL: Codable, Identifiable {
    var id: String = UUID().uuidString
    let url: String
    let browserID: String
    let timestamp: Date
    let sourceApp: String?
}

struct AppConfig: Codable {
    struct Stats: Codable {
        var totalURLsRouted: Int = 0
        var domainCounts: [String: Int] = [:]
        var browserCounts: [String: Int] = [:]
    }

    var pinnedBrowserIDs: [String] = []
    var rules: [Rule] = []
    var rewriteRules: [URLRewriteRule] = []
    var defaultBrowserID: String?
    var defaultBrowserProfile: String?
    var showPickerOnNoMatch: Bool = true
    var activateBrowser: Bool = true
    var launchAtLogin: Bool = false
    var recentURLs: [RecentURL] = []
    var stripTrackingParams: Bool = true
    var forceHTTPS: Bool = false
    var showNotifications: Bool = true
    var stats: Stats = Stats()
    var nativeAppRouting: Bool = true
    var disabledNativeApps: [String] = []
    var showLinkPreview: Bool = true

    init() {}

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        pinnedBrowserIDs = (try? c.decode([String].self, forKey: .pinnedBrowserIDs)) ?? []
        rules = (try? c.decode([Rule].self, forKey: .rules)) ?? []
        rewriteRules = (try? c.decode([URLRewriteRule].self, forKey: .rewriteRules)) ?? []
        defaultBrowserID = try? c.decode(String.self, forKey: .defaultBrowserID)
        defaultBrowserProfile = try? c.decode(String.self, forKey: .defaultBrowserProfile)
        showPickerOnNoMatch = (try? c.decode(Bool.self, forKey: .showPickerOnNoMatch)) ?? true
        activateBrowser = (try? c.decode(Bool.self, forKey: .activateBrowser)) ?? true
        launchAtLogin = (try? c.decode(Bool.self, forKey: .launchAtLogin)) ?? false
        recentURLs = (try? c.decode([RecentURL].self, forKey: .recentURLs)) ?? []
        stripTrackingParams = (try? c.decode(Bool.self, forKey: .stripTrackingParams)) ?? true
        forceHTTPS = (try? c.decode(Bool.self, forKey: .forceHTTPS)) ?? false
        showNotifications = (try? c.decode(Bool.self, forKey: .showNotifications)) ?? true
        stats = (try? c.decode(Stats.self, forKey: .stats)) ?? Stats()
        nativeAppRouting = (try? c.decode(Bool.self, forKey: .nativeAppRouting)) ?? true
        disabledNativeApps = (try? c.decode([String].self, forKey: .disabledNativeApps)) ?? []
        showLinkPreview = (try? c.decode(Bool.self, forKey: .showLinkPreview)) ?? true
    }

    static let defaultTrackingParams = [
        "utm_source", "utm_medium", "utm_campaign", "utm_term", "utm_content",
        "fbclid", "gclid", "gclsrc", "dclid", "gb_budget_id",
        "msclkid", "mc_cid", "mc_eid",
        "ref", "referer", "referrer",
        "igshid", "twclid",
        "yclid", "ymclid",
        "_hsenc", "_hsmi", "hsCtaTracking",
        "vero_id", "mkt_tok",
        "s_cid", "sc_cmp", "sc_uid"
    ]

    static let trackingParamSet = Set(defaultTrackingParams.map { $0.lowercased() })

    static let configURL: URL = {
        let dir = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".config/openin")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("config.json")
    }()

    static func load() -> AppConfig {
        guard let data = try? Data(contentsOf: configURL),
              let config = try? JSONDecoder().decode(AppConfig.self, from: data) else {
            return AppConfig()
        }
        return config
    }

    func encoded() -> Data? {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return try? encoder.encode(self)
    }

    func save() {
        guard let data = encoded() else { return }
        try? data.write(to: Self.configURL, options: .atomic)
    }

    mutating func recordStat(url: URL, browserName: String) {
        stats.totalURLsRouted += 1
        let host = url.host ?? "unknown"
        stats.domainCounts[host, default: 0] += 1
        stats.browserCounts[browserName, default: 0] += 1
    }

    mutating func addRecentURL(_ url: URL, browserID: String, sourceApp: String?) {
        let entry = RecentURL(url: url.absoluteString, browserID: browserID, timestamp: Date(), sourceApp: sourceApp)
        recentURLs.insert(entry, at: 0)
        if recentURLs.count > 20 { recentURLs = Array(recentURLs.prefix(20)) }
    }

    func rewriteURL(_ url: URL) -> URL {
        var urlString = url.absoluteString

        // Force HTTPS
        if forceHTTPS && urlString.hasPrefix("http://") {
            urlString = "https://" + urlString.dropFirst(7)
        }

        guard var components = URLComponents(string: urlString) else { return url }

        // Strip tracking params (case-insensitive comparison)
        if stripTrackingParams, let queryItems = components.queryItems {
            let trackingSet = Self.trackingParamSet
            let filtered = queryItems.filter { item in
                !trackingSet.contains(item.name.lowercased())
            }
            components.queryItems = filtered.isEmpty ? nil : filtered
        }

        // Custom rewrite rules
        for rule in rewriteRules where rule.enabled {
            switch rule.type {
            case .stripQueryParams(let params):
                if let queryItems = components.queryItems {
                    let filtered = queryItems.filter { !params.contains($0.name) }
                    components.queryItems = filtered.isEmpty ? nil : filtered
                }
            case .forceHTTPS:
                components.scheme = "https"
            case .regexReplace(let pattern, let replacement):
                if var str = components.string, let regex = Rule.regex(pattern) {
                    str = regex.stringByReplacingMatches(in: str, range: NSRange(str.startIndex..., in: str), withTemplate: replacement)
                    if let newComponents = URLComponents(string: str) {
                        components = newComponents
                    }
                }
            }
        }

        return components.url ?? url
    }
}
