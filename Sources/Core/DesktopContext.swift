import AppKit
import Foundation

public struct RunningAppInfo: Codable, Sendable, Equatable {
    public let name: String
    public let bundleId: String?
    public let bundleURLPath: String?
    public let pid: Int32

    public init(name: String, bundleId: String? = nil, bundleURLPath: String? = nil, pid: Int32 = 0) {
        self.name = name
        self.bundleId = bundleId
        self.bundleURLPath = bundleURLPath
        self.pid = pid
    }
}

public struct DesktopContext: Codable, Sendable, Equatable {
    public let frontmostAppName: String?
    public let frontmostBundleId: String?
    public let runningApps: [RunningAppInfo]
    public let defaultBrowserName: String?
    public let defaultBrowserBundleId: String?
    public let defaultMailAppName: String?
    public let previousApp: RunningAppInfo?

    public init(
        frontmostAppName: String? = nil,
        frontmostBundleId: String? = nil,
        runningApps: [RunningAppInfo] = [],
        defaultBrowserName: String? = nil,
        defaultBrowserBundleId: String? = nil,
        defaultMailAppName: String? = nil,
        previousApp: RunningAppInfo? = nil
    ) {
        self.frontmostAppName = frontmostAppName
        self.frontmostBundleId = frontmostBundleId
        self.runningApps = runningApps
        self.defaultBrowserName = defaultBrowserName
        self.defaultBrowserBundleId = defaultBrowserBundleId
        self.defaultMailAppName = defaultMailAppName
        self.previousApp = previousApp
    }

    @MainActor
    public static func capture(previousApp: RunningAppInfo? = nil) -> DesktopContext {
        let workspace = NSWorkspace.shared
        let front = workspace.frontmostApplication
        var seenPids = Set<Int32>()
        var seenBundles = Set<String>()
        var apps: [RunningAppInfo] = []

        for app in workspace.runningApplications where app.activationPolicy == .regular {
            guard let name = app.localizedName, !name.isEmpty else { continue }
            let pid = app.processIdentifier
            if seenPids.contains(pid) { continue }
            if let bid = app.bundleIdentifier, seenBundles.contains(bid) { continue }
            seenPids.insert(pid)
            if let bid = app.bundleIdentifier { seenBundles.insert(bid) }
            apps.append(RunningAppInfo(
                name: name,
                bundleId: app.bundleIdentifier,
                bundleURLPath: app.bundleURL?.path,
                pid: pid
            ))
        }

        apps.sort { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }

        let defaultBrowserURL = URL(string: "https://example.com").flatMap { workspace.urlForApplication(toOpen: $0) }
        let defaultBrowserBundle = defaultBrowserURL.flatMap { Bundle(url: $0) }
        let defaultBrowserBundleId = defaultBrowserBundle?.bundleIdentifier
        let defaultBrowserName = defaultBrowserURL?.deletingPathExtension().lastPathComponent

        let defaultMailURL = URL(string: "mailto:example@example.com").flatMap { workspace.urlForApplication(toOpen: $0) }
        let defaultMailAppName = defaultMailURL?.deletingPathExtension().lastPathComponent

        return DesktopContext(
            frontmostAppName: front?.localizedName,
            frontmostBundleId: front?.bundleIdentifier,
            runningApps: apps,
            defaultBrowserName: defaultBrowserName,
            defaultBrowserBundleId: defaultBrowserBundleId,
            defaultMailAppName: defaultMailAppName,
            previousApp: previousApp
        )
    }

    public static func normalizeAppQuery(_ raw: String) -> String {
        var value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        value = value.trimmingCharacters(in: CharacterSet(charactersIn: ".!?\"' "))

        let leadingPrefixes = ["the ", "my ", "application ", "app "]
        var changed = true
        while changed {
            changed = false
            let lower = value.lowercased()
            for prefix in leadingPrefixes where lower.hasPrefix(prefix) {
                value = String(value.dropFirst(prefix.count)).trimmingCharacters(in: .whitespacesAndNewlines)
                changed = true
                break
            }
        }

        let trailingSuffixes = [
            " into focus",
            " to focus",
            " in focus",
            " to the front",
            " to front",
            " forward",
            " window",
            " application",
            " app",
            ".app"
        ]
        changed = true
        while changed {
            changed = false
            let lower = value.lowercased()
            for suffix in trailingSuffixes where lower.hasSuffix(suffix) {
                value = String(value.dropLast(suffix.count)).trimmingCharacters(in: .whitespacesAndNewlines)
                changed = true
                break
            }
        }

        return value.trimmingCharacters(in: CharacterSet(charactersIn: ".!?\"' "))
    }

    public static func phoneticNormalizeAppQuery(_ raw: String) -> String {
        let normalized = normalizeAppQuery(raw).lowercased()
        let compact = normalized.components(separatedBy: .whitespacesAndNewlines).joined()
        switch compact {
        case "eyeterm", "iturn", "eyeturn", "hiterm", "eterm", "item2":
            return "iTerm2"
        case "vivelle", "vivaldy", "vivalde", "bivaldi", "vivaldi":
            return "Vivaldi"
        case "excode", "xcode":
            return "Xcode"
        case "vscode", "vs code", "beecode":
            return "Visual Studio Code"
        case "chrome", "googlechrome":
            return "Google Chrome"
        case "systempreferences", "preferences", "systemsettings", "settingsapp":
            return "System Settings"
        case "activitymonitor":
            return "Activity Monitor"
        case "cursor", "curser":
            return "Cursor"
        default:
            return normalizeAppQuery(raw)
        }
    }

    public static func aliasCandidates(for normalizedLower: String) -> [String] {
        switch normalizedLower {
        case "browser", "web browser", "default browser":
            return ["Vivaldi", "Arc", "Safari", "Google Chrome", "Brave Browser", "Firefox", "Orion", "Zen", "Microsoft Edge"]
        case "system settings", "system preferences", "preferences":
            return ["System Settings", "System Preferences"]
        case "chrome":
            return ["Google Chrome"]
        case "terminal", "shell", "console":
            return ["iTerm2", "Ghostty", "Warp", "Kitty", "Alacritty", "WezTerm", "Terminal"]
        case "editor", "code", "ide", "code editor":
            return ["Cursor", "Visual Studio Code", "Zed", "Xcode", "Windsurf"]
        case "notes":
            return ["Obsidian", "Notes", "Notion", "Bear"]
        case "mail", "email", "default mail":
            return ["Mail", "Mimestream", "Spark"]
        case "messages", "chat":
            return ["Messages", "Slack", "Discord", "Microsoft Teams"]
        case "music":
            return ["Music", "Spotify"]
        case "files", "file manager":
            return ["Finder"]
        case "vscode", "vs code":
            return ["Visual Studio Code"]
        case "iterm":
            return ["iTerm2"]
        default:
            return []
        }
    }

    public func resolveRunningApp(matching query: String) -> RunningAppInfo? {
        let normalized = Self.phoneticNormalizeAppQuery(query)
        guard !normalized.isEmpty else { return nil }
        let lower = normalized.lowercased()

        // Default browser / default mail awareness first
        if ["browser", "web browser", "default browser"].contains(lower) {
            if let defId = defaultBrowserBundleId?.lowercased(),
               let match = runningApps.first(where: { $0.bundleId?.lowercased() == defId }) {
                return match
            }
            if let defName = defaultBrowserName?.lowercased(),
               let match = runningApps.first(where: { $0.name.lowercased() == defName }) {
                return match
            }
        }
        if ["mail", "email", "default mail"].contains(lower), let defMail = defaultMailAppName?.lowercased() {
            if let match = runningApps.first(where: { $0.name.lowercased() == defMail }) {
                return match
            }
        }

        // 1. Exact match on name or bundle identifier
        if let exact = runningApps.first(where: {
            $0.name.lowercased() == lower || $0.bundleId?.lowercased() == lower
        }) {
            return exact
        }

        // 2. Priority alias match
        let aliases = Self.aliasCandidates(for: lower)
        for alias in aliases {
            let aliasLower = alias.lowercased()
            if let match = runningApps.first(where: { $0.name.lowercased() == aliasLower }) {
                return match
            }
        }

        // 3. Prefix and substring match (minimum 3 characters to prevent accidental hits)
        if lower.count >= 3 {
            if let prefixMatch = runningApps.first(where: {
                $0.name.lowercased().hasPrefix(lower) || ($0.bundleId?.lowercased().hasPrefix(lower) ?? false)
            }) {
                return prefixMatch
            }
            if let subMatch = runningApps.first(where: {
                $0.name.lowercased().contains(lower) || ($0.bundleId?.lowercased().contains(lower) ?? false)
            }) {
                return subMatch
            }
        }

        // 4. Space-collapsed & bounded Levenshtein fuzzy reconciliation
        let compactQuery = lower.components(separatedBy: .whitespacesAndNewlines).joined()
        let maxEdits = compactQuery.count >= 5 ? 2 : (compactQuery.count == 4 ? 1 : 0)
        if maxEdits > 0 {
            var bestMatch: (app: RunningAppInfo, distance: Int)?
            for app in runningApps {
                let compactName = app.name.lowercased().components(separatedBy: .whitespacesAndNewlines).joined()
                let dist = Self.levenshteinDistance(compactQuery, compactName)
                if dist <= maxEdits {
                    if bestMatch == nil || dist < bestMatch!.distance {
                        bestMatch = (app, dist)
                    }
                }
            }
            if let bestMatch {
                return bestMatch.app
            }
        }

        return nil
    }

    public static func findInstalledAppURL(matching query: String) -> URL? {
        let normalized = phoneticNormalizeAppQuery(query)
        guard !normalized.isEmpty else { return nil }
        let lower = normalized.lowercased()

        if ["browser", "web browser", "default browser"].contains(lower),
           let httpsURL = URL(string: "https://example.com"),
           let defBrowserURL = NSWorkspace.shared.urlForApplication(toOpen: httpsURL) {
            return defBrowserURL
        }
        if ["mail", "email", "default mail"].contains(lower),
           let mailtoURL = URL(string: "mailto:example@example.com"),
           let defMailURL = NSWorkspace.shared.urlForApplication(toOpen: mailtoURL) {
            return defMailURL
        }

        if lower.contains("."), let byBundle = NSWorkspace.shared.urlForApplication(withBundleIdentifier: normalized) {
            return byBundle
        }

        let searchDirs = [
            "/Applications",
            "/System/Applications",
            "/System/Applications/Utilities",
            FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Applications").path
        ]

        var discoveredApps: [(stemLower: String, url: URL)] = []
        let fm = FileManager.default
        for dirPath in searchDirs {
            let dirURL = URL(fileURLWithPath: dirPath, isDirectory: true)
            guard let items = try? fm.contentsOfDirectory(at: dirURL, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]) else {
                continue
            }
            for item in items {
                if item.pathExtension.lowercased() == "app" {
                    let stem = item.deletingPathExtension().lastPathComponent.lowercased()
                    discoveredApps.append((stem, item))
                } else if dirPath == "/Applications",
                          (try? item.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true,
                          let subItems = try? fm.contentsOfDirectory(at: item, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]) {
                    for sub in subItems where sub.pathExtension.lowercased() == "app" {
                        let stem = sub.deletingPathExtension().lastPathComponent.lowercased()
                        discoveredApps.append((stem, sub))
                    }
                }
            }
        }

        // 1. Exact stem match
        if let exact = discoveredApps.first(where: { $0.stemLower == lower }) {
            return exact.url
        }

        // 2. Alias match in priority order
        for alias in aliasCandidates(for: lower) {
            let aliasLower = alias.lowercased()
            if let match = discoveredApps.first(where: { $0.stemLower == aliasLower }) {
                return match.url
            }
        }

        // 3. Prefix / substring match
        if lower.count >= 3 {
            if let prefix = discoveredApps.first(where: { $0.stemLower.hasPrefix(lower) }) {
                return prefix.url
            }
            if let sub = discoveredApps.first(where: { $0.stemLower.contains(lower) }) {
                return sub.url
            }
        }

        // 4. Bounded Levenshtein fuzzy match on space-collapsed stem
        let compactQuery = lower.components(separatedBy: .whitespacesAndNewlines).joined()
        let maxEdits = compactQuery.count >= 5 ? 2 : (compactQuery.count == 4 ? 1 : 0)
        if maxEdits > 0 {
            var bestMatch: (url: URL, distance: Int)?
            for item in discoveredApps {
                let compactStem = item.stemLower.components(separatedBy: .whitespacesAndNewlines).joined()
                let dist = levenshteinDistance(compactQuery, compactStem)
                if dist <= maxEdits {
                    if bestMatch == nil || dist < bestMatch!.distance {
                        bestMatch = (item.url, dist)
                    }
                }
            }
            if let bestMatch {
                return bestMatch.url
            }
        }

        return nil
    }

    public func promptSummary(maxRunningApps: Int = 20) -> String {
        let frontName = frontmostAppName ?? "Unknown"
        var lines: [String] = []
        if let frontmostBundleId, !frontmostBundleId.isEmpty {
            lines.append("Frontmost: \(frontName) (\(frontmostBundleId))")
        } else {
            lines.append("Frontmost: \(frontName)")
        }
        if let previousApp {
            lines.append("Previous App: \(previousApp.name)")
        }
        if let defaultBrowserName, !defaultBrowserName.isEmpty {
            lines.append("Default Browser: \(defaultBrowserName)")
        }
        let openNames = runningApps.prefix(maxRunningApps).map(\.name)
        lines.append(openNames.isEmpty ? "Open Apps: none" : "Open Apps: \(openNames.joined(separator: ", "))")
        return lines.joined(separator: "\n")
    }

    static func levenshteinDistance(_ lhs: String, _ rhs: String) -> Int {
        let a = Array(lhs)
        let b = Array(rhs)
        if a.isEmpty { return b.count }
        if b.isEmpty { return a.count }
        var prev = Array(0...b.count)
        var curr = Array(repeating: 0, count: b.count + 1)
        for i in 1...a.count {
            curr[0] = i
            for j in 1...b.count {
                let cost = a[i - 1] == b[j - 1] ? 0 : 1
                curr[j] = min(
                    prev[j] + 1,
                    curr[j - 1] + 1,
                    prev[j - 1] + cost
                )
            }
            prev = curr
        }
        return prev[b.count]
    }
}
