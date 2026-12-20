import Foundation
import os

public enum BudgetExceededAction: String, Codable, Sendable, CaseIterable, Identifiable {
    case blockAndNotify = "block_and_notify"
    case fallbackToLocal = "fallback_to_local"

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .blockAndNotify: return "Block & Notify"
        case .fallbackToLocal: return "Fall Back to Local Model"
        }
    }
}

public struct ProviderUsageBudget: Codable, Sendable, Equatable {
    public var enabled: Bool
    public var dailyLimitUSD: Double?
    public var monthlyLimitUSD: Double?
    public var maxLiveSessionMinutes: Int?
    public var inputRatePerMillionUSD: Double?
    public var outputRatePerMillionUSD: Double?
    public var livePerMinuteUSD: Double?
    public var onExceeded: BudgetExceededAction

    enum CodingKeys: String, CodingKey {
        case enabled
        case dailyLimitUSD = "daily_limit_usd"
        case monthlyLimitUSD = "monthly_limit_usd"
        case maxLiveSessionMinutes = "max_live_session_minutes"
        case inputRatePerMillionUSD = "input_rate_per_million_usd"
        case outputRatePerMillionUSD = "output_rate_per_million_usd"
        case livePerMinuteUSD = "live_per_minute_usd"
        case onExceeded = "on_exceeded"
    }

    public init(
        enabled: Bool = false,
        dailyLimitUSD: Double? = nil,
        monthlyLimitUSD: Double? = nil,
        maxLiveSessionMinutes: Int? = nil,
        inputRatePerMillionUSD: Double? = nil,
        outputRatePerMillionUSD: Double? = nil,
        livePerMinuteUSD: Double? = nil,
        onExceeded: BudgetExceededAction = .blockAndNotify
    ) {
        self.enabled = enabled
        self.dailyLimitUSD = dailyLimitUSD
        self.monthlyLimitUSD = monthlyLimitUSD
        self.maxLiveSessionMinutes = maxLiveSessionMinutes
        self.inputRatePerMillionUSD = inputRatePerMillionUSD
        self.outputRatePerMillionUSD = outputRatePerMillionUSD
        self.livePerMinuteUSD = livePerMinuteUSD
        self.onExceeded = onExceeded
    }
}

public struct ProviderUsageSnapshot: Sendable, Equatable {
    public let todayUSD: Double
    public let monthUSD: Double
    public let todayTokens: Int
    public let monthTokens: Int
    public let todayLiveMinutes: Double
    public let monthLiveMinutes: Double
    public let todayRequests: Int

    public static let empty = ProviderUsageSnapshot(
        todayUSD: 0,
        monthUSD: 0,
        todayTokens: 0,
        monthTokens: 0,
        todayLiveMinutes: 0,
        monthLiveMinutes: 0,
        todayRequests: 0
    )
}

public enum BudgetCheckResult: Sendable, Equatable {
    case allowed
    case exceeded(reason: String, action: BudgetExceededAction, todayUSD: Double, monthUSD: Double)
}

public struct ProviderBudgetExceededError: LocalizedError, Sendable {
    public let providerName: String
    public let reason: String
    public let action: BudgetExceededAction

    public init(providerName: String, reason: String, action: BudgetExceededAction) {
        self.providerName = providerName
        self.reason = reason
        self.action = action
    }

    public var errorDescription: String? {
        reason
    }
}

/// Persistent thread-safe local usage & spend ledger per provider (`~/.config/wingsuit/usage.json`).
public final class UsageBudgetTracker: @unchecked Sendable {
    private struct BucketUsage: Codable, Sendable, Equatable {
        var spendUSD: Double = 0
        var inputTokens: Int = 0
        var outputTokens: Int = 0
        var liveSeconds: Double = 0
        var requestCount: Int = 0
    }

    private struct LedgerData: Codable, Sendable {
        var daily: [String: [String: BucketUsage]] = [:]
        var monthly: [String: [String: BucketUsage]] = [:]
    }

    public let fileURL: URL
    private let lock = OSAllocatedUnfairLock<LedgerData>(initialState: LedgerData())

    public init(fileURL: URL = WingsuitConfig.configRootDirectory.appendingPathComponent("usage.json")) {
        self.fileURL = fileURL
        if let data = try? Data(contentsOf: fileURL),
           let decoded = try? JSONDecoder().decode(LedgerData.self, from: data) {
            lock.withLock { $0 = decoded }
        }
    }

    public func checkBudget(
        for profile: ProviderProfile,
        currentSessionSeconds: Double = 0,
        now: Date = Date()
    ) -> BudgetCheckResult {
        guard let budget = profile.usageBudget, budget.enabled else {
            return .allowed
        }

        let snap = snapshot(for: profile.id, now: now)
        if let maxMin = budget.maxLiveSessionMinutes, maxMin > 0,
           currentSessionSeconds >= Double(maxMin) * 60.0 {
            return .exceeded(
                reason: "\(profile.name) reached max Live session limit (\(maxMin) min).",
                action: budget.onExceeded,
                todayUSD: snap.todayUSD,
                monthUSD: snap.monthUSD
            )
        }
        if let dailyLimit = budget.dailyLimitUSD, dailyLimit > 0, snap.todayUSD >= dailyLimit {
            let reason = String(format: "%@ daily budget reached ($%.2f / $%.2f).", profile.name, snap.todayUSD, dailyLimit)
            return .exceeded(reason: reason, action: budget.onExceeded, todayUSD: snap.todayUSD, monthUSD: snap.monthUSD)
        }
        if let monthlyLimit = budget.monthlyLimitUSD, monthlyLimit > 0, snap.monthUSD >= monthlyLimit {
            let reason = String(format: "%@ monthly budget reached ($%.2f / $%.2f).", profile.name, snap.monthUSD, monthlyLimit)
            return .exceeded(reason: reason, action: budget.onExceeded, todayUSD: snap.todayUSD, monthUSD: snap.monthUSD)
        }
        return .allowed
    }

    public func snapshot(for providerId: String, now: Date = Date()) -> ProviderUsageSnapshot {
        let dayKey = Self.dayKey(from: now)
        let monthKey = Self.monthKey(from: now)
        return lock.withLock { data in
            let dayBucket = data.daily[providerId]?[dayKey] ?? BucketUsage()
            let monthBucket = data.monthly[providerId]?[monthKey] ?? BucketUsage()
            return ProviderUsageSnapshot(
                todayUSD: dayBucket.spendUSD,
                monthUSD: monthBucket.spendUSD,
                todayTokens: dayBucket.inputTokens + dayBucket.outputTokens,
                monthTokens: monthBucket.inputTokens + monthBucket.outputTokens,
                todayLiveMinutes: dayBucket.liveSeconds / 60.0,
                monthLiveMinutes: monthBucket.liveSeconds / 60.0,
                todayRequests: dayBucket.requestCount
            )
        }
    }

    @discardableResult
    public func recordTokenUsage(
        provider: ProviderProfile,
        modelId: String,
        inputTokens: Int,
        outputTokens: Int,
        explicitCostUSD: Double? = nil,
        now: Date = Date()
    ) -> Double {
        let cost = Self.estimateCostUSD(
            providerKind: provider.kind,
            modelId: modelId,
            inputTokens: max(0, inputTokens),
            outputTokens: max(0, outputTokens),
            explicitCostUSD: explicitCostUSD,
            budget: provider.usageBudget
        )
        let dayKey = Self.dayKey(from: now)
        let monthKey = Self.monthKey(from: now)

        lock.withLock { data in
            var dMap = data.daily[provider.id] ?? [:]
            var dBucket = dMap[dayKey] ?? BucketUsage()
            dBucket.spendUSD += cost
            dBucket.inputTokens += max(0, inputTokens)
            dBucket.outputTokens += max(0, outputTokens)
            dBucket.requestCount += 1
            dMap[dayKey] = dBucket
            data.daily[provider.id] = dMap

            var mMap = data.monthly[provider.id] ?? [:]
            var mBucket = mMap[monthKey] ?? BucketUsage()
            mBucket.spendUSD += cost
            mBucket.inputTokens += max(0, inputTokens)
            mBucket.outputTokens += max(0, outputTokens)
            mBucket.requestCount += 1
            mMap[monthKey] = mBucket
            data.monthly[provider.id] = mMap
        }
        persist()
        return cost
    }

    @discardableResult
    public func recordLiveStreaming(
        provider: ProviderProfile,
        modelId: String,
        seconds: Double,
        additionalTokensUSD: Double = 0,
        now: Date = Date()
    ) -> Double {
        guard seconds > 0 || additionalTokensUSD > 0 else { return 0 }
        let liveCost = Self.estimateLiveCostUSD(
            providerKind: provider.kind,
            modelId: modelId,
            seconds: max(0, seconds),
            budget: provider.usageBudget
        ) + max(0, additionalTokensUSD)

        let dayKey = Self.dayKey(from: now)
        let monthKey = Self.monthKey(from: now)
        lock.withLock { data in
            var dMap = data.daily[provider.id] ?? [:]
            var dBucket = dMap[dayKey] ?? BucketUsage()
            dBucket.spendUSD += liveCost
            dBucket.liveSeconds += max(0, seconds)
            dMap[dayKey] = dBucket
            data.daily[provider.id] = dMap

            var mMap = data.monthly[provider.id] ?? [:]
            var mBucket = mMap[monthKey] ?? BucketUsage()
            mBucket.spendUSD += liveCost
            mBucket.liveSeconds += max(0, seconds)
            mMap[monthKey] = mBucket
            data.monthly[provider.id] = mMap
        }
        persist()
        return liveCost
    }

    public func resetUsage(for providerId: String) {
        lock.withLock { data in
            data.daily.removeValue(forKey: providerId)
            data.monthly.removeValue(forKey: providerId)
        }
        persist()
    }

    public static func estimateCostUSD(
        providerKind: ProviderKind,
        modelId: String,
        inputTokens: Int,
        outputTokens: Int,
        explicitCostUSD: Double? = nil,
        budget: ProviderUsageBudget? = nil
    ) -> Double {
        if let explicitCostUSD, explicitCostUSD >= 0 {
            return explicitCostUSD
        }
        if [.appleIntelligence, .mlxLocal, .ollama, .lmStudio].contains(providerKind) {
            return 0.0
        }
        let defaultRates = defaultTokenRatesPerMillion(modelId: modelId, providerKind: providerKind)
        let inRate = budget?.inputRatePerMillionUSD ?? defaultRates.input
        let outRate = budget?.outputRatePerMillionUSD ?? defaultRates.output
        return (Double(inputTokens) * inRate + Double(outputTokens) * outRate) / 1_000_000.0
    }

    public static func estimateLiveCostUSD(
        providerKind: ProviderKind,
        modelId: String,
        seconds: Double,
        budget: ProviderUsageBudget? = nil
    ) -> Double {
        if [.appleIntelligence, .mlxLocal, .ollama, .lmStudio].contains(providerKind) {
            return 0.0
        }
        let perMin = budget?.livePerMinuteUSD ?? defaultLiveRatePerMinute(modelId: modelId)
        return (max(0, seconds) / 60.0) * perMin
    }

    private static func defaultTokenRatesPerMillion(modelId: String, providerKind: ProviderKind) -> (input: Double, output: Double) {
        let lower = modelId.lowercased()
        if lower.contains("gemini") {
            if lower.contains("flash") || lower.contains("live") { return (0.30, 2.50) }
            if lower.contains("pro") { return (1.25, 10.00) }
            return (0.50, 3.00)
        }
        if lower.contains("claude") {
            if lower.contains("opus") { return (15.00, 75.00) }
            if lower.contains("haiku") { return (0.80, 4.00) }
            return (3.00, 15.00)
        }
        if lower.contains("gpt") || lower.hasPrefix("o3") || lower.hasPrefix("o4") {
            if lower.contains("mini") || lower.contains("nano") || lower.contains("luna") { return (0.15, 0.60) }
            return (2.00, 8.00)
        }
        if providerKind == .groq {
            return (0.20, 0.40)
        }
        return (1.00, 3.00)
    }

    private static func defaultLiveRatePerMinute(modelId: String) -> Double {
        let lower = modelId.lowercased()
        if lower.contains("realtime") || lower.contains("gpt-4o-realtime") {
            return 0.06
        }
        // Gemini Live audio + 1 FPS frame estimate
        return 0.025
    }

    private static func dayKey(from date: Date) -> String {
        let fmt = DateFormatter()
        fmt.locale = Locale(identifier: "en_US_POSIX")
        fmt.dateFormat = "yyyy-MM-dd"
        return fmt.string(from: date)
    }

    private static func monthKey(from date: Date) -> String {
        let fmt = DateFormatter()
        fmt.locale = Locale(identifier: "en_US_POSIX")
        fmt.dateFormat = "yyyy-MM"
        return fmt.string(from: date)
    }

    private func persist() {
        let snapshot = lock.withLock { $0 }
        let dir = fileURL.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        if let data = try? encoder.encode(snapshot) {
            try? data.write(to: fileURL, options: .atomic)
        }
    }
}
