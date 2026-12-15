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

    public init(
        frontmostAppName: String? = nil,
        frontmostBundleId: String? = nil,
        runningApps: [RunningAppInfo] = []
    ) {
        self.frontmostAppName = frontmostAppName
        self.frontmostBundleId = frontmostBundleId
        self.runningApps = runningApps
    }

    @MainActor
    public static func capture() -> DesktopContext {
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
        return DesktopContext(
            frontmostAppName: front?.localizedName,
            frontmostBundleId: front?.bundleIdentifier,
            runningApps: apps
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

    public static func aliasCandidates(for normalizedLower: String) -> [String] {
        switch normalizedLower {
        case "browser", "web browser":
            return ["Vivaldi", "Arc", "Safari", "Google Chrome", "Brave Browser", "Firefox", "Orion", "Zen", "Microsoft Edge"]
        case "terminal", "shell", "console":
            return ["iTerm2", "Ghostty", "Warp", "Kitty", "Alacritty", "WezTerm", "Terminal"]
        case "editor", "code", "ide", "code editor":
            return ["Cursor", "Visual Studio Code", "Zed", "Xcode", "Windsurf"]
        case "notes":
            return ["Obsidian", "Notes", "Notion", "Bear"]
        case "mail", "email":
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
        let normalized = Self.normalizeAppQuery(query)
        guard !normalized.isEmpty else { return nil }
        let lower = normalized.lowercased()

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

        return nil
    }

    public static func findInstalledAppURL(matching query: String) -> URL? {
        let normalized = normalizeAppQuery(query)
        guard !normalized.isEmpty else { return nil }
        let lower = normalized.lowercased()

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

        return nil
    }

    public func promptSummary(maxRunningApps: Int = 20) -> String {
        let frontName = frontmostAppName ?? "Unknown"
        let frontLine: String
        if let frontmostBundleId, !frontmostBundleId.isEmpty {
            frontLine = "Frontmost: \(frontName) (\(frontmostBundleId))"
        } else {
            frontLine = "Frontmost: \(frontName)"
        }
        let openNames = runningApps.prefix(maxRunningApps).map(\.name)
        let openLine = openNames.isEmpty ? "Open Apps: none" : "Open Apps: \(openNames.joined(separator: ", "))"
        return "\(frontLine)\n\(openLine)"
    }
}
