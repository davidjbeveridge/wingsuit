import AppKit
import SwiftUI
import WingsuitCore

@MainActor
public final class DiagnosticsViewModel: ObservableObject {
    @Published public var entries: [LogEntry] = []
    @Published public var selectedCategory: String = "all"
    @Published public var minLevel: LogSeverity = .info
    @Published public var statusMessage: String?
    @Published public var isLoading: Bool = false

    public static let categories = ["all", "app", "ui", "sensors", "arbitration", "actuators", "routing", "watchdog"]

    public init() {}

    public func refresh() {
        let cat = selectedCategory
        let levelRank = minLevel.rank
        isLoading = true
        Task { @MainActor [weak self] in
            let filtered = await Task.detached(priority: .utility) {
                let all = WingsuitDiagnostics.fetchRecentEntries(sinceSeconds: 3600, maxCount: 500)
                return all.filter { entry in
                    let matchesCategory = (cat == "all") || (entry.category == cat)
                    let matchesLevel = entry.level.rank >= levelRank
                    return matchesCategory && matchesLevel
                }.reversed() as [LogEntry]
            }.value
            self?.entries = filtered
            self?.isLoading = false
        }
    }

    public func copyLogStreamCommand() {
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(WingsuitLog.logStreamCommand, forType: .string)
        statusMessage = "Copied `log stream` command to clipboard."
    }

    public func openConsoleApp() {
        NSWorkspace.shared.open(URL(fileURLWithPath: "/System/Applications/Utilities/Console.app"))
    }

    public func exportLog() {
        statusMessage = "Exporting logs…"
        Task { @MainActor [weak self] in
            do {
                let url = try await Task.detached(priority: .utility) {
                    try WingsuitDiagnostics.exportLogsToFile()
                }.value
                self?.statusMessage = "Exported to \(url.path)"
                NSWorkspace.shared.activateFileViewerSelecting([url])
            } catch {
                self?.statusMessage = "Export failed: \(error.localizedDescription)"
            }
        }
    }
}

public struct DiagnosticsSettingsView: View {
    @ObservedObject public var viewModel: DiagnosticsViewModel

    private static let timeFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss.SSS"
        return f
    }()

    public init(viewModel: DiagnosticsViewModel) {
        self.viewModel = viewModel
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 10) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("macOS Unified Logging (`\(WingsuitLog.subsystem)`)")
                        .font(.headline)
                    Text(WingsuitLog.logStreamCommand)
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                }
                Spacer()
                Button("Copy CLI Command") {
                    viewModel.copyLogStreamCommand()
                }
                Button("Open Console.app") {
                    viewModel.openConsoleApp()
                }
                Button("Export Log…") {
                    viewModel.exportLog()
                }
                .buttonStyle(.borderedProminent)
            }

            HStack(spacing: 12) {
                Picker("Category", selection: $viewModel.selectedCategory) {
                    ForEach(DiagnosticsViewModel.categories, id: \.self) { cat in
                        Text(cat.capitalized).tag(cat)
                    }
                }
                .frame(width: 190)
                .onChange(of: viewModel.selectedCategory) { _, _ in viewModel.refresh() }

                Picker("Min Level", selection: $viewModel.minLevel) {
                    ForEach(LogSeverity.allCases) { lvl in
                        Text(lvl.rawValue.uppercased()).tag(lvl)
                    }
                }
                .frame(width: 170)
                .onChange(of: viewModel.minLevel) { _, _ in viewModel.refresh() }

                Spacer()

                if viewModel.isLoading {
                    ProgressView().controlSize(.small)
                }

                Button {
                    viewModel.refresh()
                } label: {
                    Label("Refresh", systemImage: "arrow.clockwise")
                }
            }

            if let msg = viewModel.statusMessage {
                Text(msg)
                    .font(.system(size: 11))
                    .foregroundStyle(.green)
            }

            Divider()

            if viewModel.entries.isEmpty {
                ContentUnavailableView(
                    viewModel.isLoading ? "Loading Unified Logs…" : "No Matching Log Entries",
                    systemImage: "doc.text.magnifyingglass",
                    description: Text("Unified log entries for subsystem `com.wingsuit.app` will appear here once emitted.")
                )
            } else {
                List(viewModel.entries) { entry in
                    HStack(alignment: .top, spacing: 10) {
                        Text(Self.timeFormatter.string(from: entry.timestamp))
                            .font(.system(size: 11, design: .monospaced))
                            .foregroundStyle(.secondary)
                            .frame(width: 82, alignment: .leading)

                        Text(entry.level.rawValue.uppercased())
                            .font(.system(size: 9, weight: .bold, design: .rounded))
                            .foregroundStyle(color(for: entry.level))
                            .frame(width: 52)
                            .padding(.vertical, 2)
                            .background(color(for: entry.level).opacity(0.15), in: Capsule())

                        Text(entry.category)
                            .font(.system(size: 11, weight: .semibold, design: .monospaced))
                            .foregroundStyle(.cyan)
                            .frame(width: 82, alignment: .leading)

                        Text(entry.message)
                            .font(.system(size: 11, design: .monospaced))
                            .textSelection(.enabled)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .padding(.vertical, 2)
                }
                .listStyle(.plain)
            }
        }
        .padding(18)
        .onAppear {
            if viewModel.entries.isEmpty && !viewModel.isLoading {
                viewModel.refresh()
            }
        }
    }

    private func color(for level: LogSeverity) -> Color {
        switch level {
        case .debug: return .gray
        case .info: return .blue
        case .notice: return .cyan
        case .error: return .orange
        case .fault: return .red
        }
    }
}
