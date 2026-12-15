import AppKit

final class RulesEngine: ObservableObject {
    static let shared = RulesEngine()
    @Published var config: AppConfig
    private let ioQueue = DispatchQueue(label: "openin.config-io", qos: .utility)
    private var lastWrittenData: Data?

    init() {
        self.config = AppConfig.load()
    }

    /// Encodes on main, writes off main so routing a URL never waits on disk.
    func save() {
        objectWillChange.send()
        guard let data = config.encoded() else { return }
        lastWrittenData = data
        ioQueue.async { try? data.write(to: AppConfig.configURL, options: .atomic) }
    }

    /// Called by the file watcher; skips reloads caused by our own writes.
    func reloadFromDiskIfChanged() {
        guard let data = try? Data(contentsOf: AppConfig.configURL), data != lastWrittenData,
              let fresh = try? JSONDecoder().decode(AppConfig.self, from: data) else { return }
        lastWrittenData = data
        config = fresh
    }

    func resolve(url: URL, sourceApp: String?) -> (rule: Rule, browser: Browser)? {
        for rule in config.rules where rule.matches(url: url, sourceApp: sourceApp) {
            if let browser = BrowserManager.shared.browser(for: rule.targetBrowserID) {
                return (rule, browser)
            }
        }
        return nil
    }

    func recordURL(_ url: URL, browserID: String, sourceApp: String?) {
        let browserName = BrowserManager.shared.browser(for: browserID)?.name
            ?? NativeAppRouter.targets.first { $0.bundleID == browserID }?.name
            ?? browserID
        config.addRecentURL(url, browserID: browserID, sourceApp: sourceApp)
        config.recordStat(url: url, browserName: browserName)
        save()
    }

    var recentURLs: [RecentURL] {
        config.recentURLs
    }

    func lastUsedBrowser(forHost host: String) -> String? {
        config.recentURLs.first { URL(string: $0.url)?.host == host }?.browserID
    }
}
