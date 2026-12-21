import AppKit
import AVFoundation
import Foundation
import WingsuitCore
import WingsuitSensors

@MainActor
public final class StatusBarController: NSObject, NSMenuDelegate {
    private let statusItem: NSStatusItem
    private let modeManager: ModeManager
    private let eventBus: EventBus
    private let onTogglePill: @MainActor () -> Void
    private let onToggleScreenshareVisibility: @MainActor () -> Void
    private let onOpenSettings: @MainActor (SettingsTab) -> Void
    private let onShowSettings: @MainActor () -> Void
    private let onToggleListening: @MainActor () -> Void
    private let onToggleLiveDuplex: @MainActor () -> Void
    private let onSelectFeedbackMode: @MainActor (FeedbackMode) -> Void
    private let onShowSetupWizard: @MainActor () -> Void
    private let onLaunchSetupWizard: @MainActor () -> Void
    private let onBringWindowsToFront: @MainActor () -> Void
    private let isSetupWizardOpen: @MainActor () -> Bool
    private let isSettingsOpen: @MainActor () -> Bool
    private let rootMenu = NSMenu()

    private var currentStatus: HUDStatus = .idle
    private var currentModes: [ModeManifest] = []
    private var activeMode: ModeManifest?
    private var visibleInScreenshare: Bool = false
    private var isListening: Bool = true
    private var isLiveDuplexActive: Bool = false
    private var feedbackMode: FeedbackMode = .silentHUD

    private var iconIdle: NSImage?
    private var iconActive: NSImage?
    private var iconYield: NSImage?
    private var eventTask: Task<Void, Never>?

    public init(
        modeManager: ModeManager,
        eventBus: EventBus,
        onTogglePill: @escaping @MainActor () -> Void,
        onToggleScreenshareVisibility: @escaping @MainActor () -> Void,
        onOpenSettings: @escaping @MainActor (SettingsTab) -> Void = { _ in },
        onShowSettings: @escaping @MainActor () -> Void = {},
        onToggleListening: @escaping @MainActor () -> Void = {},
        onToggleLiveDuplex: @escaping @MainActor () -> Void = {},
        onSelectFeedbackMode: @escaping @MainActor (FeedbackMode) -> Void = { _ in },
        onShowSetupWizard: @escaping @MainActor () -> Void = {},
        onLaunchSetupWizard: @escaping @MainActor () -> Void = {},
        onBringWindowsToFront: @escaping @MainActor () -> Void = {},
        isSetupWizardOpen: @escaping @MainActor () -> Bool = { false },
        isSettingsOpen: @escaping @MainActor () -> Bool = { false }
    ) {
        self.statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        self.modeManager = modeManager
        self.eventBus = eventBus
        self.onTogglePill = onTogglePill
        self.onToggleScreenshareVisibility = onToggleScreenshareVisibility
        self.onOpenSettings = onOpenSettings
        self.onShowSettings = onShowSettings
        self.onToggleListening = onToggleListening
        self.onToggleLiveDuplex = onToggleLiveDuplex
        self.onSelectFeedbackMode = onSelectFeedbackMode
        self.onShowSetupWizard = onShowSetupWizard
        self.onLaunchSetupWizard = onLaunchSetupWizard
        self.onBringWindowsToFront = onBringWindowsToFront
        self.isSetupWizardOpen = isSetupWizardOpen
        self.isSettingsOpen = isSettingsOpen
        super.init()

        self.iconIdle = loadMenuBarIcon(baseName: "menubar-idle", fallbackSymbol: "paperplane")
        self.iconActive = loadMenuBarIcon(baseName: "menubar-active", fallbackSymbol: "paperplane.fill")
        self.iconYield = loadMenuBarIcon(baseName: "menubar-yield", fallbackSymbol: "hand.raised.fill")

        self.currentModes = modeManager.allModes()
        self.activeMode = modeManager.activeMode()
        self.visibleInScreenshare = activeMode?.hud.visibleInScreenshare ?? false

        rootMenu.delegate = self
        statusItem.menu = rootMenu

        updateIcon()
        startListening()
    }

    deinit {
        eventTask?.cancel()
    }

    public func menuWillOpen(_ menu: NSMenu) {
        rebuildMenu()
    }

    private func startListening() {
        let stream = eventBus.subscribe()
        eventTask = Task { @MainActor [weak self] in
            for await event in stream {
                guard let self else { break }
                switch event {
                case .hudStatusChanged(let status):
                    if self.currentStatus != status {
                        self.currentStatus = status
                        self.updateIcon()
                    }
                case .modeChanged(let mode):
                    self.activeMode = mode
                    self.visibleInScreenshare = mode.hud.visibleInScreenshare
                    self.updateIcon()
                case .modesReloaded(let modes):
                    self.currentModes = modes
                    self.activeMode = self.modeManager.activeMode()
                case .screenshareVisibilityChanged(let visible):
                    self.visibleInScreenshare = visible
                case .listeningToggled(let enabled):
                    self.isListening = enabled
                case .liveDuplexToggled(let active):
                    self.isLiveDuplexActive = active
                case .feedbackModeChanged(let mode):
                    self.feedbackMode = mode
                default:
                    break
                }
            }
        }
    }

    private func updateIcon() {
        guard let button = statusItem.button else { return }
        switch currentStatus {
        case .idle:
            button.image = iconIdle
        case .humanYield:
            button.image = iconYield
        case .listening, .speculating, .executing, .escalatedSys2:
            button.image = iconActive
        }
        button.toolTip = "Wingsuit — \(activeMode?.name ?? "Standby") (\(currentStatus.rawValue))"
    }

    public func rebuildMenu() {
        rootMenu.removeAllItems()

        let headerTitle = "Wingsuit · \(activeMode?.name ?? "No Mode")"
        let headerItem = NSMenuItem(title: headerTitle, action: nil, keyEquivalent: "")
        headerItem.isEnabled = false
        rootMenu.addItem(headerItem)

        let statusLine = NSMenuItem(title: "State: \(currentStatus.rawValue.uppercased())", action: nil, keyEquivalent: "")
        statusLine.isEnabled = false
        rootMenu.addItem(statusLine)

        rootMenu.addItem(.separator())

        let wizardOpen = isSetupWizardOpen()
        let settingsOpen = isSettingsOpen()

        let showWizardItem = NSMenuItem(
            title: wizardOpen ? "Show Setup Wizard (Open)" : "Show Setup Wizard…",
            action: #selector(showSetupWizardAction),
            keyEquivalent: ""
        )
        showWizardItem.target = self
        rootMenu.addItem(showWizardItem)

        let showSettingsItem = NSMenuItem(
            title: settingsOpen ? "Show Settings (Open)…" : "Show Settings…",
            action: #selector(showSettingsAction),
            keyEquivalent: ","
        )
        showSettingsItem.target = self
        rootMenu.addItem(showSettingsItem)

        if wizardOpen || settingsOpen {
            let bringFrontItem = NSMenuItem(
                title: "Bring All Wingsuit Windows to Front",
                action: #selector(bringWindowsToFrontAction),
                keyEquivalent: ""
            )
            bringFrontItem.target = self
            rootMenu.addItem(bringFrontItem)
        }

        rootMenu.addItem(.separator())

        let modesHeader = NSMenuItem(title: "Switch Mode", action: nil, keyEquivalent: "")
        modesHeader.isEnabled = false
        rootMenu.addItem(modesHeader)

        for mode in currentModes {
            let item = NSMenuItem(title: "  \(mode.name) (\(mode.id))", action: #selector(selectMode(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = mode.id
            item.state = (mode.id == activeMode?.id) ? .on : .off
            rootMenu.addItem(item)
        }

        rootMenu.addItem(.separator())

        let pillItem = NSMenuItem(title: "Toggle Floating Pill (⌃Space)", action: #selector(togglePillAction), keyEquivalent: "")
        pillItem.target = self
        rootMenu.addItem(pillItem)

        let listenItem = NSMenuItem(
            title: isListening ? "Microphone Listening: ON (⌘⇧L)" : "Microphone Listening: OFF (⌘⇧L)",
            action: #selector(toggleListeningAction),
            keyEquivalent: ""
        )
        listenItem.target = self
        listenItem.state = isListening ? .on : .off
        rootMenu.addItem(listenItem)

        let liveDuplexItem = NSMenuItem(
            title: isLiveDuplexActive ? "Full-Duplex Live Mode: ON (⌘⇧D)" : "Full-Duplex Live Mode: OFF (⌘⇧D)",
            action: #selector(toggleLiveDuplexAction),
            keyEquivalent: ""
        )
        liveDuplexItem.target = self
        liveDuplexItem.state = isLiveDuplexActive ? .on : .off
        rootMenu.addItem(liveDuplexItem)

        let fbMenu = NSMenu()
        for mode in FeedbackMode.allCases {
            let item = NSMenuItem(title: mode.displayName, action: #selector(selectFeedbackModeAction(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = mode.rawValue
            item.state = (mode == feedbackMode) ? .on : .off
            fbMenu.addItem(item)
        }
        let fbParent = NSMenuItem(title: "Feedback Mode: \(feedbackMode.shortLabel) (⌘⇧V)", action: nil, keyEquivalent: "")
        fbParent.submenu = fbMenu
        rootMenu.addItem(fbParent)

        // 8-Position Pill Docking Submenu
        let dockMenu = NSMenu()
        for pos in PillDockPosition.allCases {
            let posItem = NSMenuItem(title: pos.displayName, action: #selector(dockPillPosition(_:)), keyEquivalent: "")
            posItem.target = self
            posItem.representedObject = pos.rawValue
            dockMenu.addItem(posItem)
        }
        let dockParent = NSMenuItem(title: "Pill Position (or Two-Finger Swipe)", action: nil, keyEquivalent: "")
        dockParent.submenu = dockMenu
        rootMenu.addItem(dockParent)

        let shareTitle = visibleInScreenshare ? "Screen-Share Privacy: Visible (.readOnly)" : "Screen-Share Privacy: Hidden (.none)"
        let shareItem = NSMenuItem(title: shareTitle, action: #selector(toggleScreenshareAction), keyEquivalent: "")
        shareItem.target = self
        shareItem.state = visibleInScreenshare ? .off : .on
        rootMenu.addItem(shareItem)

        let openModesItem = NSMenuItem(title: "Open Modes Folder (~/.config/wingsuit/modes)", action: #selector(openModesDirectory), keyEquivalent: "")
        openModesItem.target = self
        rootMenu.addItem(openModesItem)

        rootMenu.addItem(.separator())

        let settingsItem = NSMenuItem(title: "Settings & Configuration…", action: #selector(showSettingsAction), keyEquivalent: "")
        settingsItem.target = self
        rootMenu.addItem(settingsItem)

        let providersItem = NSMenuItem(title: "  Providers & Models…", action: #selector(openProvidersSettings), keyEquivalent: "")
        providersItem.target = self
        rootMenu.addItem(providersItem)

        let modeItem = NSMenuItem(title: "  Mode & Behavior…", action: #selector(openModeSettings), keyEquivalent: "")
        modeItem.target = self
        rootMenu.addItem(modeItem)

        let rolesItem = NSMenuItem(title: "  Model Roles…", action: #selector(openModelRolesSettings), keyEquivalent: "")
        rolesItem.target = self
        rootMenu.addItem(rolesItem)

        let routinesItem = NSMenuItem(title: "  Routines & Agents…", action: #selector(openRoutinesSettings), keyEquivalent: "")
        routinesItem.target = self
        rootMenu.addItem(routinesItem)

        let mcpItem = NSMenuItem(title: "  MCP & Diagnostics…", action: #selector(openMCPSettings), keyEquivalent: "")
        mcpItem.target = self
        rootMenu.addItem(mcpItem)

        let wizardItem = NSMenuItem(title: "Restart Setup Wizard from Step 1…", action: #selector(launchSetupWizardAction), keyEquivalent: "")
        wizardItem.target = self
        rootMenu.addItem(wizardItem)

        rootMenu.addItem(.separator())

        // TCC Permission Diagnostics Submenu
        let tccMenu = NSMenu()
        let axTrusted = SemanticMapEngine.isAccessibilityTrusted(prompt: false)
        let screenGranted = ScreenStream.hasScreenCapturePermission()
        let micStatus = AVCaptureDevice.authorizationStatus(for: .audio)

        let axItem = NSMenuItem(
            title: "Accessibility: \(axTrusted ? "Granted" : "Missing — Click to Prompt")",
            action: #selector(requestAccessibility),
            keyEquivalent: ""
        )
        axItem.target = self
        tccMenu.addItem(axItem)

        let screenItem = NSMenuItem(
            title: "Screen Recording: \(screenGranted ? "Granted" : "Missing — Click to Request")",
            action: #selector(requestScreenRecording),
            keyEquivalent: ""
        )
        screenItem.target = self
        tccMenu.addItem(screenItem)

        let micLabel: String
        switch micStatus {
        case .authorized: micLabel = "Granted"
        case .notDetermined: micLabel = "Not Determined — Click to Request"
        default: micLabel = "Denied — Open Settings"
        }
        let micItem = NSMenuItem(
            title: "Microphone: \(micLabel)",
            action: #selector(requestMicrophone),
            keyEquivalent: ""
        )
        micItem.target = self
        tccMenu.addItem(micItem)

        let speechStatus = HexAudioBridge.speechAuthorizationStatus()
        let speechLabel: String
        switch speechStatus {
        case .authorized: speechLabel = "Granted"
        case .notDetermined: speechLabel = "Not Determined — Click to Request"
        default: speechLabel = "Denied — Open Settings"
        }
        let speechItem = NSMenuItem(
            title: "Speech Recognition: \(speechLabel)",
            action: #selector(requestSpeechRecognition),
            keyEquivalent: ""
        )
        speechItem.target = self
        tccMenu.addItem(speechItem)

        let tccParent = NSMenuItem(title: "TCC Permissions", action: nil, keyEquivalent: "")
        tccParent.submenu = tccMenu
        rootMenu.addItem(tccParent)

        // Diagnostics & Unified Logs Submenu
        let diagMenu = NSMenu()
        let viewLogsItem = NSMenuItem(title: "View Logs in Settings…", action: #selector(openDiagnosticsSettings), keyEquivalent: "")
        viewLogsItem.target = self
        diagMenu.addItem(viewLogsItem)

        let consoleItem = NSMenuItem(title: "Open Console.app", action: #selector(openConsoleApp), keyEquivalent: "")
        consoleItem.target = self
        diagMenu.addItem(consoleItem)

        let copyStreamItem = NSMenuItem(title: "Copy `log stream` Command", action: #selector(copyLogStreamCommand), keyEquivalent: "")
        copyStreamItem.target = self
        diagMenu.addItem(copyStreamItem)

        let exportLogItem = NSMenuItem(title: "Export Diagnostic Log…", action: #selector(exportDiagnosticLog), keyEquivalent: "")
        exportLogItem.target = self
        diagMenu.addItem(exportLogItem)

        let diagParent = NSMenuItem(title: "Diagnostics & Unified Logs", action: nil, keyEquivalent: "")
        diagParent.submenu = diagMenu
        rootMenu.addItem(diagParent)

        let rpcItem = NSMenuItem(title: "Extension RPC: 127.0.0.1:\(WingsuitConfig.extensionServerPort)", action: nil, keyEquivalent: "")
        rpcItem.isEnabled = false
        rootMenu.addItem(rpcItem)

        rootMenu.addItem(.separator())

        let quitItem = NSMenuItem(title: "Quit Wingsuit", action: #selector(quitApp), keyEquivalent: "q")
        quitItem.target = self
        rootMenu.addItem(quitItem)
    }

    @objc private func selectMode(_ sender: NSMenuItem) {
        guard let modeId = sender.representedObject as? String else { return }
        _ = try? modeManager.activateMode(id: modeId)
    }

    @objc private func togglePillAction() {
        onTogglePill()
    }

    @objc private func dockPillPosition(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String,
              let pos = PillDockPosition(rawValue: raw) else { return }
        eventBus.publish(.dockPill(pos))
    }

    @objc private func toggleScreenshareAction() {
        onToggleScreenshareVisibility()
    }

    @objc private func openModesDirectory() {
        try? FileManager.default.createDirectory(at: WingsuitConfig.modesDirectory, withIntermediateDirectories: true)
        NSWorkspace.shared.open(WingsuitConfig.modesDirectory)
    }

    @objc private func openModeSettings() {
        onOpenSettings(.mode)
    }

    @objc private func openProvidersSettings() {
        onOpenSettings(.providers)
    }

    @objc private func openModelRolesSettings() {
        onOpenSettings(.modelRoles)
    }

    @objc private func openRoutinesSettings() {
        onOpenSettings(.routines)
    }

    @objc private func openMCPSettings() {
        onOpenSettings(.mcpDiagnostics)
    }

    @objc private func openDiagnosticsSettings() {
        onOpenSettings(.mcpDiagnostics)
    }

    @objc private func toggleListeningAction() {
        onToggleListening()
    }

    @objc private func toggleLiveDuplexAction() {
        onToggleLiveDuplex()
    }

    @objc private func selectFeedbackModeAction(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String,
              let mode = FeedbackMode(rawValue: raw) else { return }
        onSelectFeedbackMode(mode)
    }

    @objc private func showSettingsAction() {
        onShowSettings()
    }

    @objc private func showSetupWizardAction() {
        onShowSetupWizard()
    }

    @objc private func bringWindowsToFrontAction() {
        onBringWindowsToFront()
    }

    @objc private func launchSetupWizardAction() {
        onLaunchSetupWizard()
    }

    @objc private func openConsoleApp() {
        NSWorkspace.shared.open(URL(fileURLWithPath: "/System/Applications/Utilities/Console.app"))
    }

    @objc private func copyLogStreamCommand() {
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(WingsuitLog.logStreamCommand, forType: .string)
    }

    @objc private func exportDiagnosticLog() {
        do {
            let url = try WingsuitDiagnostics.exportLogsToFile()
            NSWorkspace.shared.activateFileViewerSelecting([url])
        } catch {
            WingsuitLog.ui.error("Failed to export diagnostic log: \(error.localizedDescription, privacy: .public)")
        }
    }

    @objc private func requestAccessibility() {
        _ = SemanticMapEngine.isAccessibilityTrusted(prompt: true)
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
            NSWorkspace.shared.open(url)
        }
    }

    @objc private func requestScreenRecording() {
        _ = ScreenStream.requestScreenCapturePermission()
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture") {
            NSWorkspace.shared.open(url)
        }
    }

    @objc private func requestMicrophone() {
        AVCaptureDevice.requestAccess(for: .audio) { _ in }
    }

    @objc private func requestSpeechRecognition() {
        HexAudioBridge.requestSpeechAuthorization { _ in }
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_SpeechRecognition") {
            NSWorkspace.shared.open(url)
        }
    }

    @objc private func quitApp() {
        NSApp.terminate(nil)
    }

    private func loadMenuBarIcon(baseName: String, fallbackSymbol: String) -> NSImage? {
        let searchRoots: [URL?] = [
            Bundle.main.resourceURL?.appendingPathComponent("MenuBarIcons"),
            URL(fileURLWithPath: FileManager.default.currentDirectoryPath).appendingPathComponent("Resources/MenuBarIcons")
        ]

        for root in searchRoots.compactMap({ $0 }) {
            let oneX = root.appendingPathComponent("\(baseName).png")
            let twoX = root.appendingPathComponent("\(baseName)@2x.png")
            let threeX = root.appendingPathComponent("\(baseName)@3x.png")
            if FileManager.default.fileExists(atPath: oneX.path) {
                let image = NSImage(size: NSSize(width: 18, height: 18))
                for url in [oneX, twoX, threeX] where FileManager.default.fileExists(atPath: url.path) {
                    if let rep = NSImageRep(contentsOf: url) {
                        image.addRepresentation(rep)
                    }
                }
                image.isTemplate = true
                return image
            }
        }

        let symbol = NSImage(systemSymbolName: fallbackSymbol, accessibilityDescription: "Wingsuit")
        symbol?.isTemplate = true
        return symbol
    }
}
