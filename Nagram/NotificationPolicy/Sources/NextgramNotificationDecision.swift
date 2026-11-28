import Foundation
import NagramSettings
import TelegramCore

/// Classification only. Never revives muted, read, imported or otherwise ineligible messages.
public func nextgramNotificationMode(message: EngineMessage, accountPeerId: EnginePeer.Id) -> NextgramNotificationMode {
    var categories: [String] = []
    if message.media.contains(where: { media in
        guard let action = media as? TelegramMediaAction else { return false }
        if case .pinnedMessageUpdated = action.action { return true }
        return false
    }) { categories.append("pin") }
    if message.attributes.contains(where: { attribute in
        guard let info = attribute as? NotificationInfoMessageAttribute else { return false }
        return info.flags.contains(.personal)
    }) { categories.append("mention") }
    if message.attributes.contains(where: { attribute in
        guard let reply = attribute as? ReplyMessageAttribute, let original = message.associatedMessages[reply.messageId] else { return false }
        return original.author?.id == accountPeerId
    }) { categories.append("reply") }
    let modes = categories.map { NextgramNotificationPolicy.mode(for: $0) }
    if modes.contains(.off) { return .off }
    return modes.contains(.silent) ? .silent : .default
}

public extension NextgramNotificationFilter {
    func allows(
        message: EngineMessage,
        accountPeerId: EnginePeer.Id,
        accountPeer: () -> EnginePeer?,
        isContact: (EnginePeer.Id) -> Bool,
        resolveMessage: (EngineMessage.Id) -> EngineMessage?
    ) -> Bool {
        func isReplyToAccount() -> Bool {
            if let reply = message.attributes.first(where: { $0 is ReplyMessageAttribute }) as? ReplyMessageAttribute,
               let original = message.associatedMessages[reply.messageId].map(EngineMessage.init) ?? resolveMessage(reply.messageId),
               let author = original.author {
                return author.id == accountPeerId
            }
            // For cross-chat replies Telegram can provide the original sender in reply_from.
            return message.attributes.contains { ($0 as? QuotedReplyMessageAttribute)?.peerId == accountPeerId }
        }

        func mentionsAccount() -> Bool {
            if message._asMessage().personal && !message.media.contains(where: { $0 is TelegramMediaAction }) {
                // A personal flag proves a match if both rules are selected. In a rich message
                // with no reply header it identifies a mention carried in the page itself.
                if self.replies || (message.richText != nil && !message.attributes.contains(where: {
                    $0 is ReplyMessageAttribute || $0 is QuotedReplyMessageAttribute || $0 is ReplyStoryAttribute
                })) {
                    return true
                }
            }
            // Telegram also sets the personal flag for replies. Check the actual mention target.
            guard let entities = message.attributes.first(where: { $0 is TextEntitiesMessageAttribute }) as? TextEntitiesMessageAttribute else {
                return false
            }
            lazy var ownPeer = accountPeer()
            let body = message.text as NSString
            return entities.entities.contains { entity in
                switch entity.type {
                case let .TextMention(peerId):
                    return peerId == accountPeerId
                case .Mention:
                    guard entity.range.lowerBound >= 0, entity.range.upperBound <= body.length, !entity.range.isEmpty,
                          let peer = ownPeer else { return false }
                    let name = body.substring(with: NSRange(entity.range)).lowercased()
                    if let address = peer.addressName, name == "@" + address.lowercased() { return true }
                    return peer.usernames.contains { $0.isActive && name == "@" + $0.username.lowercased() }
                default:
                    return false
                }
            }
        }

        func messageBody() -> String {
            guard let richText = message.richText else { return message.text }
            let page = richText.fullInstantPage ?? richText.instantPage
            let richBody = page.customEmojiTextRuns.map(\.text).joined()
            return message.text.isEmpty ? richBody : message.text + "\n" + richBody
        }

        return self.allows(
            chatId: message.id.peerId.toInt64(), text: messageBody(),
            isReply: isReplyToAccount(), isMention: mentionsAccount(),
            isContact: message.author.map { isContact($0.id) } ?? false
        )
    }
}
