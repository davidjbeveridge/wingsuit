import AppKit
import AVFoundation
import Foundation
import WingsuitCore
import WingsuitSensors

@MainActor
public final class StatusBarController: NSObject {
    private let statusItem: NSStatusItem
    private let modeManager: ModeManager
    private let eventBus: EventBus
    private let onTogglePill: @MainActor () -> Void
    private let onToggleScreenshareVisibility: @MainActor () -> Void
    private let onOpenSettings: @MainActor (SettingsTab) -> Void

    private var currentStatus: HUDStatus = .idle
    private var currentModes: [ModeManifest] = []
    private var activeMode: ModeManifest?
    private var visibleInScreenshare: Bool = false

    private var iconIdle: NSImage?
    private var iconActive: NSImage?
    private var iconYield: NSImage?
    private var eventTask: Task<Void, Never>?

    public init(
        modeManager: ModeManager,
        eventBus: EventBus,
        onTogglePill: @escaping @MainActor () -> Void,
        onToggleScreenshareVisibility: @escaping @MainActor () -> Void,
        onOpenSettings: @escaping @MainActor (SettingsTab) -> Void = { _ in }
    ) {
        self.statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        self.modeManager = modeManager
        self.eventBus = eventBus
        self.onTogglePill = onTogglePill
        self.onToggleScreenshareVisibility = onToggleScreenshareVisibility
        self.onOpenSettings = onOpenSettings
        super.init()

        self.iconIdle = loadMenuBarIcon(baseName: "menubar-idle", fallbackSymbol: "paperplane")
        self.iconActive = loadMenuBarIcon(baseName: "menubar-active", fallbackSymbol: "paperplane.fill")
        self.iconYield = loadMenuBarIcon(baseName: "menubar-yield", fallbackSymbol: "hand.raised.fill")

        self.currentModes = modeManager.allModes()
        self.activeMode = modeManager.activeMode()
        self.visibleInScreenshare = activeMode?.hud.visibleInScreenshare ?? false

        updateIcon()
        rebuildMenu()
        startListening()
    }

    deinit {
        eventTask?.cancel()
    }

    private func startListening() {
        let stream = eventBus.subscribe()
        eventTask = Task { @MainActor [weak self] in
            for await event in stream {
                guard let self else { break }
                switch event {
                case .hudStatusChanged(let status):
                    self.currentStatus = status
                    self.updateIcon()
                    self.rebuildMenu()
                case .modeChanged(let mode):
                    self.activeMode = mode
                    self.visibleInScreenshare = mode.hud.visibleInScreenshare
                    self.rebuildMenu()
                case .modesReloaded(let modes):
                    self.currentModes = modes
                    self.activeMode = self.modeManager.activeMode()
                    self.rebuildMenu()
                case .screenshareVisibilityChanged(let visible):
                    self.visibleInScreenshare = visible
                    self.rebuildMenu()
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
        let menu = NSMenu()

        let headerTitle = "Wingsuit · \(activeMode?.name ?? "No Mode")"
        let headerItem = NSMenuItem(title: headerTitle, action: nil, keyEquivalent: "")
        headerItem.isEnabled = false
        menu.addItem(headerItem)

        let statusLine = NSMenuItem(title: "State: \(currentStatus.rawValue.uppercased())", action: nil, keyEquivalent: "")
        statusLine.isEnabled = false
        menu.addItem(statusLine)

        menu.addItem(.separator())

        let modesHeader = NSMenuItem(title: "Switch Mode", action: nil, keyEquivalent: "")
        modesHeader.isEnabled = false
        menu.addItem(modesHeader)

        for mode in currentModes {
            let item = NSMenuItem(title: "  \(mode.name) (\(mode.id))", action: #selector(selectMode(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = mode.id
            item.state = (mode.id == activeMode?.id) ? .on : .off
            menu.addItem(item)
        }

        menu.addItem(.separator())

        let pillItem = NSMenuItem(title: "Toggle Floating Pill (⌃Space)", action: #selector(togglePillAction), keyEquivalent: "")
        pillItem.target = self
        menu.addItem(pillItem)

        let shareTitle = visibleInScreenshare ? "Screen-Share Privacy: Visible (.readOnly)" : "Screen-Share Privacy: Hidden (.none)"
        let shareItem = NSMenuItem(title: shareTitle, action: #selector(toggleScreenshareAction), keyEquivalent: "")
        shareItem.target = self
        shareItem.state = visibleInScreenshare ? .off : .on
        menu.addItem(shareItem)

        let openModesItem = NSMenuItem(title: "Open Modes Folder (~/.config/wingsuit/modes)", action: #selector(openModesDirectory), keyEquivalent: "")
        openModesItem.target = self
        menu.addItem(openModesItem)

        menu.addItem(.separator())

        let settingsItem = NSMenuItem(title: "Settings & Configuration…", action: #selector(openProvidersSettings), keyEquivalent: ",")
        settingsItem.target = self
        menu.addItem(settingsItem)

        let providersItem = NSMenuItem(title: "  Providers & Models…", action: #selector(openProvidersSettings), keyEquivalent: "")
        providersItem.target = self
        menu.addItem(providersItem)

        let modesEditorItem = NSMenuItem(title: "  Mode Editor…", action: #selector(openModeEditorSettings), keyEquivalent: "")
        modesEditorItem.target = self
        menu.addItem(modesEditorItem)

        let mcpItem = NSMenuItem(title: "  MCP & Local Agents…", action: #selector(openMCPSettings), keyEquivalent: "")
        mcpItem.target = self
        menu.addItem(mcpItem)

        menu.addItem(.separator())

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

        let tccParent = NSMenuItem(title: "TCC Permissions", action: nil, keyEquivalent: "")
        tccParent.submenu = tccMenu
        menu.addItem(tccParent)

        let rpcItem = NSMenuItem(title: "Extension RPC: 127.0.0.1:\(WingsuitConfig.extensionServerPort)", action: nil, keyEquivalent: "")
        rpcItem.isEnabled = false
        menu.addItem(rpcItem)

        menu.addItem(.separator())

        let quitItem = NSMenuItem(title: "Quit Wingsuit", action: #selector(quitApp), keyEquivalent: "q")
        quitItem.target = self
        menu.addItem(quitItem)

        statusItem.menu = menu
    }

    @objc private func selectMode(_ sender: NSMenuItem) {
        guard let modeId = sender.representedObject as? String else { return }
        _ = try? modeManager.activateMode(id: modeId)
    }

    @objc private func togglePillAction() {
        onTogglePill()
    }

    @objc private func toggleScreenshareAction() {
        onToggleScreenshareVisibility()
    }

    @objc private func openModesDirectory() {
        try? FileManager.default.createDirectory(at: WingsuitConfig.modesDirectory, withIntermediateDirectories: true)
        NSWorkspace.shared.open(WingsuitConfig.modesDirectory)
    }

    @objc private func openProvidersSettings() {
        onOpenSettings(.providers)
    }

    @objc private func openModeEditorSettings() {
        onOpenSettings(.modes)
    }

    @objc private func openMCPSettings() {
        onOpenSettings(.mcp)
    }

    @objc private func requestAccessibility() {
        _ = SemanticMapEngine.isAccessibilityTrusted(prompt: true)
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
            NSWorkspace.shared.open(url)
        }
        rebuildMenu()
    }

    @objc private func requestScreenRecording() {
        _ = ScreenStream.requestScreenCapturePermission()
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture") {
            NSWorkspace.shared.open(url)
        }
        rebuildMenu()
    }

    @objc private func requestMicrophone() {
        AVCaptureDevice.requestAccess(for: .audio) { [weak self] _ in
            Task { @MainActor in
                self?.rebuildMenu()
            }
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
