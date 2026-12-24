import AppKit
import Foundation
import ShermanStCore

@MainActor
final class GitHubReleaseUpdateChecker: ObservableObject {
    static let shared = GitHubReleaseUpdateChecker()

    nonisolated static let autoCheckDailyDefaultsKey = "shermanst.updates.autoCheckDaily"
    nonisolated static let lastCheckedDefaultsKey = "shermanst.updates.lastCheckedAt"
    nonisolated static let latestReleasesAPIURL = URL(string: "https://api.github.com/repos/faridparsa/shermanSt/releases/latest")!
    nonisolated static let latestReleasesPageURL = URL(string: "https://github.com/faridparsa/shermanSt/releases/latest")!

    @Published var autoCheckDailyEnabled: Bool {
        didSet {
            defaults.set(autoCheckDailyEnabled, forKey: Self.autoCheckDailyDefaultsKey)
        }
    }
    @Published private(set) var isChecking: Bool = false
    @Published private(set) var lastCheckedAt: Date?
    @Published private(set) var evaluation: UpdateCheckEvaluation?
    @Published private(set) var errorMessage: String?

    private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        self.autoCheckDailyEnabled = defaults.bool(forKey: Self.autoCheckDailyDefaultsKey)
        if let ts = defaults.object(forKey: Self.lastCheckedDefaultsKey) as? Double {
            self.lastCheckedAt = Date(timeIntervalSince1970: ts)
        } else {
            self.lastCheckedAt = nil
        }
    }

    var currentAppVersion: String {
        let info = Bundle.main.infoDictionary
        if let short = info?["CFBundleShortVersionString"] as? String,
           !short.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return short
        }
        return "1.4.1"
    }

    var recommendedDMGAsset: GitHubReleaseAsset? {
        evaluation?.latestRelease.assets.first(where: { $0.name.lowercased().hasSuffix(".dmg") })
            ?? evaluation?.latestRelease.assets.first
    }

    func maybeRunDailyAutoCheckIfOptedIn() {
        guard autoCheckDailyEnabled else { return }
        if let lastCheckedAt, Date().timeIntervalSince(lastCheckedAt) < 86_400 {
            return
        }
        Task { await checkNow() }
    }

    func checkNow() async {
        guard !isChecking else { return }
        isChecking = true
        errorMessage = nil
        defer { isChecking = false }

        var request = URLRequest(url: Self.latestReleasesAPIURL, timeoutInterval: 10.0)
        request.httpMethod = "GET"
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.setValue("2022-11-28", forHTTPHeaderField: "X-GitHub-Api-Version")
        request.setValue("ShermanSt/\(currentAppVersion)", forHTTPHeaderField: "User-Agent")

        let config = URLSessionConfiguration.ephemeral
        config.waitsForConnectivity = false
        config.httpCookieAcceptPolicy = .never
        config.httpShouldSetCookies = false
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }

        do {
            let (data, response) = try await session.data(for: request)
            if let http = response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
                if http.statusCode == 404 {
                    errorMessage = "No published GitHub releases found yet for this repository."
                } else {
                    errorMessage = "GitHub Releases returned HTTP \(http.statusCode)."
                }
                return
            }

            let release = try ReleaseUpdateEvaluator.parseReleaseJSON(data)
            let result = ReleaseUpdateEvaluator.evaluateUpdate(
                currentVersionString: currentAppVersion,
                latestRelease: release
            )
            let now = Date()
            self.evaluation = result
            self.lastCheckedAt = now
            defaults.set(now.timeIntervalSince1970, forKey: Self.lastCheckedDefaultsKey)
        } catch {
            errorMessage = "Update check failed: \(error.localizedDescription)"
        }
    }

    func openReleasePage() {
        let urlString = evaluation?.latestRelease.htmlURL
        let url = urlString.flatMap { URL(string: $0) } ?? Self.latestReleasesPageURL
        NSWorkspace.shared.open(url)
    }
}
