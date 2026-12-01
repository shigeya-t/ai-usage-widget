import Foundation

protocol UsageProvider: Sendable {
    var id: String { get }
    var displayNameKey: String { get }
    var dashboardURL: URL { get }
    var credentialNameKey: String { get }
    var authNeededKey: String { get }
    var usingAppKey: String { get }
    /// メニューの認証欄に手動の資格情報入力（SecureField）を出すか。
    var usesManualCredential: Bool { get }
    func fetchSnapshot() async throws -> UsageSnapshot
    func loadManualCredential() -> String?
    func saveManualCredential(_ raw: String) throws
    func clearManualCredential()
}

extension UsageProvider {
    var usesManualCredential: Bool { true }
}

enum UsageProviderRegistry {
    static let all: [any UsageProvider] = [
        CursorProvider(),
        ClaudeProvider(),
        ChatGPTProvider(),
        GeminiProvider()
    ]

    static func provider(id: String) -> (any UsageProvider)? {
        all.first { $0.id == id }
    }

    static var defaultProviderID: String { CursorProvider.id }
}
