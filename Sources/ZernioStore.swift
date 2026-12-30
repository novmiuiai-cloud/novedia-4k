import Foundation
import Security
import Combine

struct ZernioTikTokAccount: Identifiable, Codable, Hashable, Sendable {
    let id: String
    let username: String
    let displayName: String
    let profileId: String?
    let isActive: Bool

    var handleLabel: String {
        let clean = username.trimmingCharacters(in: .whitespacesAndNewlines)
        if !clean.isEmpty {
            return clean.hasPrefix("@") ? clean : "@\(clean)"
        }
        return displayName.isEmpty ? id : displayName
    }
}

struct ZernioScheduledPost: Identifiable, Hashable, Sendable {
    let id: String
    let caption: String
    let scheduledFor: Date
    let status: String
    let accountID: String?
}

enum ZernioTikTokPrivacy: String, CaseIterable, Identifiable, Sendable {
    case tiktokDraft = "TikTok Draft"
    case publicAll = "Public"
    case privateOnly = "Private"

    var id: String { rawValue }

    var subtitle: String {
        switch self {
        case .tiktokDraft: return "Sends to your TikTok Drafts inbox (safe for all accounts)"
        case .publicAll: return "Publish immediately to everyone (PUBLIC_TO_EVERYONE)"
        case .privateOnly: return "Only me (SELF_ONLY • non-Business accounts only)"
        }
    }
}

enum KeychainHelper {
    private static let service = "com.novmiui.novedia4k.zernio"

    static func save(_ value: String, account: String) {
        let data = Data(value.utf8)
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account
        ]
        SecItemDelete(query as CFDictionary)
        var attrs = query
        attrs[kSecValueData as String] = data
        attrs[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        SecItemAdd(attrs as CFDictionary, nil)
    }

    static func read(account: String) -> String {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]
        var result: AnyObject?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess,
              let data = result as? Data,
              let str = String(data: data, encoding: .utf8) else {
            return ""
        }
        return str
    }

    static func delete(account: String) {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account
        ]
        SecItemDelete(query as CFDictionary)
    }
}

@MainActor
final class ZernioStore: ObservableObject {
    private static let apiKeyAccount = "zernio_api_key"
    private static let accountsDefaultsKey = "novedia4k_zernio_tiktok_accounts"
    private static let selectedIDDefaultsKey = "novedia4k_zernio_selected_tiktok_id"

    @Published var apiKey: String = ""
    @Published var accounts: [ZernioTikTokAccount] = []
    @Published var selectedAccountID: String = ""
    @Published var scheduledPosts: [ZernioScheduledPost] = []
    @Published var isLoadingSchedule: Bool = false
    @Published var scheduleError: String? = nil

    init() {
        self.apiKey = KeychainHelper.read(account: Self.apiKeyAccount)
        if let raw = UserDefaults.standard.data(forKey: Self.accountsDefaultsKey),
           let decoded = try? JSONDecoder().decode([ZernioTikTokAccount].self, from: raw) {
            self.accounts = decoded
        }
        self.selectedAccountID = UserDefaults.standard.string(forKey: Self.selectedIDDefaultsKey) ?? ""
        ensureValidSelection()
    }

    var hasAPIKey: Bool {
        !apiKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var selectedAccount: ZernioTikTokAccount? {
        accounts.first(where: { $0.id == selectedAccountID }) ?? accounts.first
    }

    func saveAPIKey(_ rawKey: String) {
        let trimmed = rawKey.trimmingCharacters(in: .whitespacesAndNewlines)
        let keyChanged = (trimmed != apiKey)
        apiKey = trimmed
        if trimmed.isEmpty {
            KeychainHelper.delete(account: Self.apiKeyAccount)
            updateAccounts([])
            scheduledPosts = []
            scheduleError = nil
        } else {
            KeychainHelper.save(trimmed, account: Self.apiKeyAccount)
            if keyChanged {
                updateAccounts([])
                scheduledPosts = []
                scheduleError = nil
            }
        }
    }

    func clearAll() {
        apiKey = ""
        KeychainHelper.delete(account: Self.apiKeyAccount)
        updateAccounts([])
        scheduledPosts = []
        scheduleError = nil
    }

    func updateAccounts(_ list: [ZernioTikTokAccount]) {
        let singleList: [ZernioTikTokAccount] = list.isEmpty ? [] : [list[0]]
        accounts = singleList
        if let data = try? JSONEncoder().encode(singleList) {
            UserDefaults.standard.set(data, forKey: Self.accountsDefaultsKey)
        }
        ensureValidSelection()
    }

    func selectAccount(_ id: String) {
        selectedAccountID = id
        UserDefaults.standard.set(id, forKey: Self.selectedIDDefaultsKey)
    }

    func refreshSchedule() async {
        let currentKey = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !currentKey.isEmpty else {
            scheduledPosts = []
            scheduleError = nil
            return
        }

        isLoadingSchedule = true
        scheduleError = nil
        defer { isLoadingSchedule = false }

        var activeAccountID = selectedAccount?.id
        do {
            let fetchedAccounts = try await ZernioUploader.fetchTikTokAccounts(apiKey: currentKey)
            guard currentKey == self.apiKey.trimmingCharacters(in: .whitespacesAndNewlines) else { return }
            updateAccounts(fetchedAccounts)
            activeAccountID = selectedAccount?.id
        } catch {
            guard currentKey == self.apiKey.trimmingCharacters(in: .whitespacesAndNewlines) else { return }
            if selectedAccount == nil {
                scheduledPosts = []
                scheduleError = error.localizedDescription
                return
            }
        }

        do {
            let posts = try await ZernioUploader.fetchScheduledPosts(
                apiKey: currentKey,
                accountID: activeAccountID
            )
            guard currentKey == self.apiKey.trimmingCharacters(in: .whitespacesAndNewlines) else { return }
            scheduledPosts = posts
            scheduleError = nil
        } catch {
            guard currentKey == self.apiKey.trimmingCharacters(in: .whitespacesAndNewlines) else { return }
            scheduleError = error.localizedDescription
        }
    }

    private func ensureValidSelection() {
        if accounts.isEmpty {
            selectAccount("")
        } else if !accounts.contains(where: { $0.id == selectedAccountID }) {
            selectAccount(accounts[0].id)
        }
    }
}
