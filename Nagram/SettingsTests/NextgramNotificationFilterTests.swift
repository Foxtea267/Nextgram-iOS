import NagramSettings
import XCTest

final class NextgramNotificationFilterTests: XCTestCase {
    func testDisabledAndEmptyAllowlist() {
        var filter = NextgramNotificationFilter()
        XCTAssertTrue(filter.allows(chatId: 1, text: "", isReply: false, isMention: false, isContact: false))
        filter.isEnabled = true
        XCTAssertFalse(filter.allows(chatId: 1, text: "", isReply: true, isMention: true, isContact: true))
    }

    func testCategoriesMatchIndependently() {
        var filter = NextgramNotificationFilter()
        filter.isEnabled = true
        filter.replies = true
        XCTAssertTrue(filter.allows(chatId: 1, text: "", isReply: true, isMention: false, isContact: false))
        XCTAssertFalse(filter.allows(chatId: 1, text: "", isReply: false, isMention: true, isContact: false))
        filter.mentions = true
        filter.contacts = true
        filter.customChats = true
        filter.chatIds = [2]
        XCTAssertTrue(filter.allows(chatId: 1, text: "", isReply: false, isMention: true, isContact: false))
        XCTAssertTrue(filter.allows(chatId: 1, text: "", isReply: false, isMention: false, isContact: true))
        XCTAssertTrue(filter.allows(chatId: 2, text: "", isReply: false, isMention: false, isContact: false))
        XCTAssertFalse(filter.allows(chatId: 1, text: "", isReply: false, isMention: false, isContact: false))
    }

    func testAccountScopedKeywordsAndLiteralSubstringMatching() {
        let account = Int64.random(in: Int64.min ... -2)
        defer { NagramDemoMode.userDefaults.removeObject(forKey: NextgramNotificationFilter.key(accountId: account)) }
        NextgramNotificationFilter.update(accountId: account) {
            $0.isEnabled = true
            $0.customKeywords = true
            $0.keywords = ["  开会  ", "Road Map", "road map", "A+B", " "]
        }
        var filter = NextgramNotificationFilter.load(accountId: account)
        XCTAssertEqual(filter.keywords, ["开会", "Road Map", "A+B"])
        XCTAssertFalse(NextgramNotificationFilter.load(accountId: account + 1).isEnabled)
        for text in ["下午开会", "Revised ROAD MAP", "A+B"] {
            XCTAssertTrue(filter.allows(chatId: 1, text: text, isReply: false, isMention: false, isContact: false))
        }
        for text in ["", "AAAB", "road", "map"] {
            XCTAssertFalse(filter.allows(chatId: 1, text: text, isReply: false, isMention: false, isContact: false))
        }
        filter.customKeywords = false
        XCTAssertFalse(filter.allows(chatId: 1, text: "下午开会", isReply: false, isMention: false, isContact: false))
    }
}
