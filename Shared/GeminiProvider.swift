import Foundation

struct GeminiProvider: UsageProvider {
    static let id = "gemini"

    var id: String { Self.id }
    var displayNameKey: String { "provider.gemini" }
    var dashboardURL: URL { URL(string: "https://antigravity.google/")! }
    var credentialNameKey: String { "menu.credentialName.gemini" }
    var authNeededKey: String { "menu.authNeeded.gemini" }
    var usingAppKey: String { "menu.credentialUsingApp.gemini" }
    var usesManualCredential: Bool { false }

    func loadManualCredential() -> String? { nil }
    func saveManualCredential(_ raw: String) throws {}
    func clearManualCredential() {}

    func fetchSnapshot() async throws -> UsageSnapshot {
        let data = try await AgyCLI.fetchUsageData()
        let decoded: AgyUsagePrintResponse
        do {
            decoded = try JSONDecoder().decode(AgyUsagePrintResponse.self, from: data)
        } catch {
            usageLogger.error("agy usage decode failed: \(String(describing: error), privacy: .public)")
            throw UsageAPIError.decodeFailed
        }

        if let status = decoded.status?.uppercased(), status != "SUCCESS" {
            throw AgyCLI.classifyFailure(
                exitCode: 1,
                stdout: decoded.response ?? "",
                stderr: decoded.error ?? status
            )
        }
        guard decoded.command?.data?.groups != nil else {
            throw UsageAPIError.decodeFailed
        }
        return Self.mapUsage(decoded, fetchedAt: Date())
    }

    // MARK: - Mapping

    static func mapUsage(
        _ response: AgyUsagePrintResponse,
        fetchedAt: Date
    ) -> UsageSnapshot {
        let groups = response.command?.data?.groups ?? []

        var fiveHour: AgyUsageBucket?
        var weekly: AgyUsageBucket?
        var argon: AgyUsageBucket?

        for group in groups {
            let groupName = (group.name ?? "").lowercased()
            let isArgonGroup = groupName.contains("argon")
            let isGeminiGroup = groupName.contains("gemini") && !isArgonGroup

            for bucket in group.buckets ?? [] {
                let bucketID = (bucket.id ?? "").lowercased()
                let window = (bucket.window ?? "").lowercased()

                if isArgonGroup || bucketID.contains("argon") {
                    if argon == nil { argon = bucket }
                    continue
                }

                if isGeminiGroup || bucketID.hasPrefix("gemini-") {
                    if window == "5h" || bucketID.contains("5h") {
                        if fiveHour == nil { fiveHour = bucket }
                    } else if window == "weekly" || bucketID.contains("weekly") {
                        if weekly == nil { weekly = bucket }
                    }
                }
            }
        }

        var meters: [UsageMeter] = []
        if let fiveHour, let percent = percentUsed(from: fiveHour) {
            meters.append(UsageMeter(
                id: "gemini-5h",
                titleKey: "meter.fiveHour",
                subtitleKey: "meter.fiveHour.subtitle",
                percentUsed: percent,
                accent: .primary
            ))
        }
        if let weekly, let percent = percentUsed(from: weekly) {
            meters.append(UsageMeter(
                id: "gemini-weekly",
                titleKey: "meter.sevenDay",
                subtitleKey: "meter.geminiWeekly.subtitle",
                percentUsed: percent,
                accent: .secondary
            ))
        }
        if let argon, let percent = percentUsed(from: argon) {
            meters.append(UsageMeter(
                id: "gemini-argon-weekly",
                titleKey: "meter.geminiArgonWeekly",
                subtitleKey: nil,
                percentUsed: percent,
                accent: .secondary
            ))
        }

        // 見出しの「リセット日・残り日数」は日単位なので、週次枠のリセットを優先する。
        var resetAt = weekly?.resetTime?.date
            ?? argon?.resetTime?.date
            ?? fiveHour?.resetTime?.date

        // 将来グループ名やバケット ID が変わって Gemini 枠を識別できなかった場合のフォールバック。
        if meters.isEmpty {
            let fallbackBuckets = groups.flatMap { $0.buckets ?? [] }
            for (index, bucket) in fallbackBuckets.prefix(3).enumerated() {
                guard let percent = percentUsed(from: bucket) else { continue }
                let window = (bucket.window ?? "").lowercased()
                let titleKey: String
                switch window {
                case "5h": titleKey = "meter.fiveHour"
                case "weekly": titleKey = "meter.sevenDay"
                default: titleKey = index == 0 ? "meter.window.primary" : "meter.window.secondary"
                }
                meters.append(UsageMeter(
                    id: bucket.id ?? "gemini-bucket-\(index)",
                    titleKey: titleKey,
                    subtitleKey: nil,
                    percentUsed: percent,
                    accent: index == 0 ? .primary : .secondary
                ))
            }
            if resetAt == nil {
                let weeklyReset = fallbackBuckets
                    .filter { ($0.window ?? "").lowercased() == "weekly" }
                    .compactMap { $0.resetTime?.date }
                    .min()
                resetAt = weeklyReset ?? fallbackBuckets.compactMap { $0.resetTime?.date }.min()
            }
        }

        return UsageSnapshot(
            providerID: Self.id,
            accountLabel: nil,
            plan: PlanInfo(
                name: "Antigravity",
                priceText: nil,
                resetAt: resetAt
            ),
            meters: meters,
            spend: nil,
            fetchedAt: fetchedAt,
            errorMessage: nil
        )
    }

    static func percentUsed(from bucket: AgyUsageBucket) -> Double? {
        guard let remaining = bucket.remainingFraction?.value, remaining.isFinite else {
            return nil
        }
        let clamped = min(max(remaining, 0.0), 1.0)
        let used = (1.0 - clamped) * 100.0
        return used < 1e-6 ? 0.0 : min(max(used, 0.0), 100.0)
    }
}

// MARK: - Wire types

struct AgyUsagePrintResponse: Codable, Equatable {
    var status: String?
    var response: String?
    var error: String?
    var command: AgyUsageCommand?
}

struct AgyUsageCommand: Codable, Equatable {
    var name: String?
    var data: AgyUsageData?
}

struct AgyUsageData: Codable, Equatable {
    var description: String?
    var groups: [AgyUsageGroup]?
}

struct AgyUsageGroup: Codable, Equatable {
    var name: String?
    var description: String?
    var buckets: [AgyUsageBucket]?
}

struct AgyUsageBucket: Codable, Equatable {
    var id: String?
    var name: String?
    var description: String?
    var window: String?
    var remainingFraction: JSONNumber?
    var resetTime: JSONTimestamp?

    enum CodingKeys: String, CodingKey {
        case id
        case name
        case description
        case window
        case remainingFraction = "remaining_fraction"
        case resetTime = "reset_time"
    }
}
