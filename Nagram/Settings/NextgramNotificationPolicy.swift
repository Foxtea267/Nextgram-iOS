import Foundation

public enum NextgramNotificationMode: String, CaseIterable {
    case `default`, silent, off
}

public enum NextgramNotificationPolicy {
    fileprivate static let sharedDefaults: UserDefaults? = {
        guard !NagramDemoMode.isEnabled, let identifier = Bundle.main.bundleIdentifier else { return nil }
        let suffix = ".NotificationService"
        return UserDefaults(suiteName: "group." + (identifier.hasSuffix(suffix) ? String(identifier.dropLast(suffix.count)) : identifier))
    }()

    fileprivate static let defaults: UserDefaults = {
        let local = NagramDemoMode.userDefaults
        if Bundle.main.bundleIdentifier?.hasSuffix(".NotificationService") == true { return NextgramNotificationPolicy.sharedDefaults ?? local }
        for category in ["pin", "mention", "reply"] {
            let key = "nextgram.notificationPolicy." + category
            NextgramNotificationPolicy.sharedDefaults?.set(local.object(forKey: key), forKey: key)
        }
        return local
    }()

    public static func mode(for category: String) -> NextgramNotificationMode {
        return NextgramNotificationMode(rawValue: self.defaults.string(forKey: "nextgram.notificationPolicy." + category) ?? "") ?? .default
    }

    public static func setMode(_ mode: NextgramNotificationMode, for category: String) {
        guard ["pin", "mention", "reply"].contains(category) else { return }
        let key = "nextgram.notificationPolicy." + category
        self.defaults.set(mode.rawValue, forKey: key)
        self.sharedDefaults?.set(mode.rawValue, forKey: key)
    }
}

/// A device-local allowlist, scoped to the receiving Telegram account. Only the app writes it.
public struct NextgramNotificationFilter: Codable, Equatable {
    public static let suppressedPushKey = "nextgram.filteredMessage"

    public var isEnabled = false
    public var replies = false
    public var mentions = false
    public var contacts = false
    public var customChats = false
    public var customKeywords = false
    public var chatIds: Set<Int64> = []
    public var keywords: [String] = []

    public init() {}

    public static func key(accountId: Int64) -> String {
        return "nextgram.notificationFilter.\(accountId)"
    }

    public static func load(accountId: Int64) -> Self {
        guard let json = NextgramNotificationPolicy.defaults.string(forKey: self.key(accountId: accountId)),
              let filter = try? JSONDecoder().decode(Self.self, from: Data(json.utf8)) else {
            return Self()
        }
        return filter
    }

    private static let updateLock = NSLock()

    public static func update(accountId: Int64, _ change: (inout Self) -> Void) {
        self.updateLock.lock()
        defer { self.updateLock.unlock() }
        var filter = self.load(accountId: accountId)
        change(&filter)
        var seen: Set<String> = []
        filter.keywords = filter.keywords.compactMap { value in
            let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
            let folded = trimmed.folding(options: .caseInsensitive, locale: nil)
            return !trimmed.isEmpty && seen.insert(folded).inserted ? trimmed : nil
        }
        guard let data = try? JSONEncoder().encode(filter) else { return }
        let json = String(decoding: data, as: UTF8.self)
        let key = self.key(accountId: accountId)
        NextgramNotificationPolicy.sharedDefaults?.set(json, forKey: key)
        NextgramNotificationPolicy.defaults.set(json, forKey: key)
    }

    public func allows(chatId: Int64, text: @autoclosure () -> String, isReply: @autoclosure () -> Bool, isMention: @autoclosure () -> Bool, isContact: @autoclosure () -> Bool) -> Bool {
        if !self.isEnabled || (self.customChats && self.chatIds.contains(chatId)) { return true }
        if self.customKeywords && !self.keywords.isEmpty {
            let body = text()
            if self.keywords.contains(where: { !$0.isEmpty && body.range(of: $0, options: .caseInsensitive) != nil }) { return true }
        }
        return (self.replies && isReply()) || (self.mentions && isMention()) || (self.contacts && isContact())
    }
}
