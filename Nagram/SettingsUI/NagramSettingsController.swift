import AccountContext
import Display
import FaceScanScreen
import Foundation
import ItemListUI
import LegacyMediaPickerUI
import NagramMessageHistory
import NagramSensitiveMedia
import NagramSessionBackupUI
import NagramSettings
import NagramSettingsSignal
import NagramStrings
import PresentationDataUtils
import SwiftSignalKit
import TelegramCore
import TelegramPresentationData
import TelegramUIPreferences
import UIKit
import UndoUI

// MARK: NEXTGRAM — 增强设置页 UI。
// 首页提供全局搜索和板块入口；进入板块后再按 section header 分层，避免顶部导航随功能增长而拥挤。
// 数据驱动:nagramGroups() 描述「板块 → 分组(header/footer/行)」,加开关只改这张表。
// 行类型 NagramRow:toggle(开关)/ choice(disclosure + ActionSheet 弹选,下载加速)/ slider(行内百分比滑杆,贴纸尺寸)。
// 刷新机制:本地 updatePromise + bump()。toggle/choice 改值后调 bump() 触发列表重建(在 setter 返回之后,
// 不在 UserDefaults.didChange 同步回调内,故无 Swift 独占访问重入崩溃);slider 拖动时本节点自显示,不 bump。
// 文案全部走 ngI18n(key, lang) 本地化(zh-hans/en/zh-hant/ja)。
private extension NextgramSettingsCategory {
    var icon: UIImage? {
        switch self {
        case .chat: return PresentationResourcesSettings.messages
        case .input: return PresentationResourcesSettings.upload
        case .translation: return PresentationResourcesSettings.language
        case .privacy: return PresentationResourcesSettings.security
        case .media: return PresentationResourcesSettings.photos
        case .appearance: return PresentationResourcesSettings.appearance
        case .notifications: return PresentationResourcesSettings.notifications
        case .network: return PresentationResourcesSettings.proxy
        case .tools: return PresentationResourcesSettings.settings
        case .showcase: return PresentationResourcesSettings.stories
        }
    }

    var homeSection: Int32 {
        switch self {
        case .chat, .input, .translation: return 1
        case .privacy, .media, .appearance, .notifications: return 2
        case .network, .tools: return 3
        case .showcase: return 4
        }
    }

    var groupTabs: [String] {
        switch self {
        case .chat:
            return ["Nagram.Settings.Tab.MessageActions", "Nagram.Settings.Tab.ChatList", "Nagram.Settings.Tab.Folders"]
        case .media:
            return ["Nagram.Settings.Tab.Playback", "Nagram.Section.Camera", "Nagram.Section.Stickers"]
        default:
            return []
        }
    }
}

private final class NagramSettingsRowTag: ItemListItemTag {
    let index: Int

    init(index: Int) {
        self.index = index
    }

    func isEqual(to other: ItemListItemTag) -> Bool {
        if let other = other as? NagramSettingsRowTag {
            return self.index == other.index
        }
        return false
    }
}

// MARK: NEXTGRAM — Hide the parent Settings title while keeping the back arrow.
private final class NagramSettingsItemListController: ItemListController {
    private weak var backButtonSourceItem: UINavigationItem?
    private var previousBackBarButtonItem: UIBarButtonItem?

    deinit {
        if let backButtonSourceItem = self.backButtonSourceItem {
            backButtonSourceItem.backBarButtonItem = self.previousBackBarButtonItem
        }
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)

        guard self.backButtonSourceItem == nil,
              let navigationController = self.navigationController,
              let index = navigationController.viewControllers.firstIndex(where: { $0 === self }),
              index > 0 else {
            return
        }
        let backButtonSourceItem = navigationController.viewControllers[index - 1].navigationItem
        self.backButtonSourceItem = backButtonSourceItem
        self.previousBackBarButtonItem = backButtonSourceItem.backBarButtonItem
        backButtonSourceItem.backBarButtonItem = UIBarButtonItem(title: "", style: .plain, target: nil, action: nil)
    }
}

// 行类型:开关 / 单选(disclosure + ActionSheet) / 行内滑杆。
private enum NagramRow {
    case toggle(titleKey: String, get: () -> Bool, set: (Bool) -> Void, isVisible: () -> Bool = { true })
    case toggleWithEnabled(titleKey: String, get: () -> Bool, set: (Bool) -> Void, enabled: () -> Bool, enableInteractiveChanges: Bool)
    case choice(titleKey: String, prefix: String, options: [String], current: () -> String, set: (String) -> Void, isVisible: () -> Bool = { true })
    case input(titleKey: String, placeholderKey: String, get: () -> String, set: (String) -> Void, isSecret: Bool, isVisible: () -> Bool)
    case startupFolder(titleKey: String)
    case slider(titleKey: String?, minValue: Int32, maxValue: Int32, get: () -> Int32, set: (Int32) -> Void, isVisible: () -> Bool)
    case navigation(titleKey: String, action: () -> Void)
    case coreMLModel
    case coreMLCategories
}

private struct NagramDeepLinkRequest {
    let section: String?
    let row: String?
}

private struct NagramDeepLinkTarget {
    let tab: NextgramSettingsCategory
    let rowIndex: Int?
}

private func normalizedNagramDeepLinkToken(_ value: String) -> String {
    return String(value.lowercased().filter { $0.isLetter || $0.isNumber })
}

private func nagramRowTitleKey(_ row: NagramRow) -> String {
    switch row {
    case let .toggle(titleKey, _, _, _):
        return titleKey
    case let .toggleWithEnabled(titleKey, _, _, _, _):
        return titleKey
    case let .choice(titleKey, _, _, _, _, _):
        return titleKey
    case let .input(titleKey, _, _, _, _, _):
        return titleKey
    case let .startupFolder(titleKey):
        return titleKey
    case let .slider(titleKey, _, _, _, _, _):
        return titleKey ?? "Nagram.StickerSize"
    case let .navigation(titleKey, _):
        return titleKey
    case .coreMLModel:
        return "Nagram.MaskSensitiveMedia.Model.Import"
    case .coreMLCategories:
        return "Nagram.MaskSensitiveMedia.Model.Categories"
    }
}

private func nagramRowIsVisible(_ row: NagramRow) -> Bool {
    switch row {
    case let .toggle(_, _, _, isVisible), let .choice(_, _, _, _, _, isVisible), let .input(_, _, _, _, _, isVisible), let .slider(_, _, _, _, _, isVisible):
        return isVisible()
    case .coreMLModel:
        return NagramSettings.shared.maskSensitiveMedia && NagramSettings.shared.sensitiveMediaBackend == .coreML
    case .coreMLCategories:
        return NagramSettings.shared.maskSensitiveMedia && NagramSettings.shared.sensitiveMediaBackend == .coreML && nagramCoreMLSensitiveMediaModelAvailable && !nagramCoreMLModelLoadFailed
    default:
        return true
    }
}

private func nagramRowDeepLinkAliases(titleKey: String) -> [String] {
    switch titleKey {
    case "Nagram.HideTabBar":
        return ["MainTabsStyle", "TabStyle"]
    case "Nagram.BottomBarLayout":
        return ["MainTabsStyle", "TabStyle", "HideTabBar", "HideCallsTab", "HideCallTab", "HideContactsTab", "HideContactTab", "HideChatsTab", "HideChatListTab", "HideSettingsTab", "ShowSearchTab", "SearchTab", "WideTabBar"]
    case "Nagram.HideTabBarCalls":
        return ["HideCallsTab", "HideCallTab"]
    case "Nagram.HideTabBarContacts":
        return ["HideContactsTab", "HideContactTab"]
    case "Nagram.HideTabBarChatList":
        return ["HideChatsTab", "HideChatListTab"]
    case "Nagram.HideTabBarSettings":
        return ["HideSettingsTab"]
    case "Nagram.ShowTabBarSearch":
        return ["ShowSearchTab", "SearchTab"]
    case "Nagram.HideStories":
        return ["DisableStories"]
    case "Nagram.DisableGalleryCamera":
        return ["DisableInAppCamera", "inappCamera"]
    case "Nagram.DisableGalleryCameraPreview":
        return ["DisableCameraPreview"]
    case "Nagram.TranslationProvider":
        return ["TranslateProvider", "TranslationProvider"]
    case "Nagram.TranslationKeepFormatting":
        return ["KeepFormatting"]
    case "Nagram.TranslationLLMSettings":
        return ["LLM", "LLMSettings", "OpenAI", "Anthropic", "LLMEndpoint", "OpenAIEndpoint", "ChatCompletionsEndpoint"]
    case "Nagram.TranslationLLMEndpoint":
        return ["LLMEndpoint", "OpenAIEndpoint", "ChatCompletionsEndpoint"]
    case "Nagram.TranslationLLMModel":
        return ["LLMModel", "OpenAIModel"]
    case "Nagram.TranslationLLMAPIKey":
        return ["LLMApiKey", "OpenAIApiKey"]
    case "Nagram.STTProvider":
        return ["STT", "SpeechToText", "TranscriptionProvider"]
    case "Nagram.STTSettings":
        return ["STTSettings", "TranscriptionSettings", "STTAPI", "CustomSTT"]
    case "Nagram.DownloadSpeedBoost":
        return ["enhancedFileLoader", "downloadSpeedBoost"]
    case "Nagram.UploadSpeedBoost":
        return ["uploadSpeedBoost"]
    case "Nagram.SecondsInMessages":
        return ["showSeconds", "ShowSeconds"]
    case "Nagram.ShowForwardedMessageDate":
        return ["showForwardDate", "dateOfForwardedMsg"]
    case "Nagram.HideReactions":
        return ["disableReactionsWhenSelecting", "HideReactions"]
    case "Nagram.HideChannelBottomButton":
        return ["HideChannelBottomButton"]
    case "Nagram.HideSponsoredMessages":
        return ["HideSponsoredMessages", "DisableSponsoredMessages"]
    case "Nagram.StayAtLatestMessageAfterRefresh":
        return ["StayAtLatestMessageAfterRefresh", "KeepLatestMessageAfterRefresh", "ChatRefreshPosition"]
    case "Nagram.ChatListMessagePreviewStyle":
        return ["ChatListLines", "CompactMessagePreview", "MessagePreviewStyle"]
    case "Nagram.ChatListRowSize":
        return ["ChatListCompact", "Nagram.ChatListCompact", "CompactChatList", "CompactChatListLayout"]
    case "Nagram.ShowAppBadge":
        return ["App Badge", "Dynamic Island", "灵动岛", "動態島", "ダイナミックアイランド"]
    case "Nagram.HideContactsLimitedAccessBanner":
        return ["ContactsLimitedAccess", "LimitedContactsAccess", "ContactsPermissionBanner", "ContactsAccess"]
    case "Nagram.MaskSensitiveMedia":
        return ["NSFW", "SensitiveContentAnalysis"]
    case "Nagram.MaskSensitiveMedia.Backend":
        return ["Core ML", "SensitiveContentAnalysis"]
    case "Nagram.PanguOnReceiving":
        return ["PanguOnReceiving", "PanguOnRecv", "PanguReceiving"]
    case "Nagram.PanguOnSending":
        return ["PanguOnSending", "PanguSending"]
    case "Nagram.PanguOnEditing":
        return ["PanguOnEditing", "PanguEditing"]
    case "Nagram.MessageMenu":
        return ["MessageMenu", "DisableActionBarButton"]
    case "Nagram.RegexFilters":
        return ["RegexFilters", "Filters", "MessageFilters"]
    case "Nagram.RegexFilters.GlobalEnabled":
        return ["RegexFiltersEnabled", "EnableRegexFilters", "MessageFiltersEnabled"]
    case "Nagram.RegexFilters.FilterOutgoing":
        return ["RegexFiltersFilterOutgoing", "FilterSelf", "FilterOutgoing", "FilterOwnMessages"]
    case "Nagram.StickerSize":
        return ["stickerSize"]
    case "Nagram.StickerTimestamp":
        return ["StickerTimestamp", "StickerTime"]
    case "Nagram.HideChannelForwardButton":
        return ["HideChannelForwardButton", "WideChannelPosts", "UnlockChannelMessageWidth"]
    case "Nagram.RecentStickerLimit":
        return ["RecentStickerLimit", "RecentStickersCount"]
    case "Nagram.DisableSendAsButton":
        return ["hideSendAsChannel", "DisableSendAsButton"]
    case "Nagram.TextStyleToolbar":
        return ["TextStyleToolbar", "FormattingToolbar", "RichTextToolbar"]
    case "Nagram.SendWithReturnKey":
        return ["SendWithReturnKey", "ReturnKeySend"]
    case "Nagram.HideRecordingButton":
        return ["HideRecordingButton", "HideRecordButton"]
    case "Nagram.RecentChats":
        return ["RecentChats", "recent_dialogs", "ShowRecentChatsInSidebar"]
    case "Nagram.ChatListSwipeAction":
        return ["ChatListSwipeAction"]
    case "Nagram.OpenArchiveOnPull":
        return ["OpenArchiveOnPull", "PullArchive", "PullDownArchive"]
    case "Nagram.ShowArchiveInFolders":
        return ["ShowArchiveInFolders", "ArchiveInFolders", "ShowArchiveInTabs"]
    case "Nagram.ChatListStartupFolder":
        return ["DefaultFolder", "StartupFolder", "RememberLastFolder"]
    case "Nagram.ChatListFolderTabDisplayMode":
        return ["TabMenu", "TabTitleType"]
    case "Nagram.ChatListFolderTabsCompact":
        return ["CompactFolderTabs"]
    case "Nagram.DisableScrollToNextChannel":
        return ["DisableScrollToNextChannel"]
    case "Nagram.DisableScrollToNextTopic":
        return ["DisableScrollToNextTopic"]
    case "Nagram.VideoPIPSwipeUp":
        return ["VideoPIPSwipeUp", "VideoPIPSwipeDirection"]
    case "Nagram.ShowProfileId":
        return ["ShowProfileId", "ShowId", "ShowIdAndDc"]
    case "Nagram.ShowDC":
        return ["ShowDC", "ShowDataCenter", "ShowIdAndDc"]
    case "Nagram.ControlHighlight":
        return ["ControlHighlight", "GlassHighlight", "LiquidGlassHighlight"]
    case "Nagram.IgnoreChatThemesAndWallpapers":
        return ["IgnoreChatThemes", "IgnoreChatWallpapers", "ChatTheme", "ChatWallpaper", "CustomChatTheme", "CustomChatWallpaper"]
    case "Nagram.GlassTransparency":
        return ["GlassTransparency", "LiquidGlassTransparency", "GlassOpacity", "LiquidGlassOpacity", "LiquidGlass", "GlassTint"]
    case "Nagram.GlassTransparency.OverlayOpacity":
        return ["GlassOverlayOpacity", "LiquidGlassOverlayOpacity", "GlassTransparencyPercent", "LiquidGlassTransparencyPercent", "GlassTintStrength", "LiquidGlassTintStrength"]
    case "Nagram.ShowRegDate":
        return ["ShowRegDate", "RegistrationDate"]
    case "Nagram.HidePhoneInSettings":
        return ["HidePhone", "hidePhoneInSettings"]
    case "Nagram.ConfirmCalls":
        return ["AskBeforeCalling", "ConfirmCalls"]
    case "Nagram.DisableFiltering":
        return ["DisableFiltering"]
    case "Nagram.SkipSensitiveContentWarning":
        return ["AutoShowMaskedContent", "Spoiler", "剧透", "自動顯示受限媒體", "自动显示受限媒体", "AutoShowRestrictedMedia", "Skip18PlusConfirmation", "SkipAgeRestrictionAlert"]
    case "Nagram.ForceCopy":
        return ["ForceCopy", "ForceCopyEnabled"]
    default:
        return []
    }
}

private func nagramChatListStartupFolderLabel(accountPeerId: Int64, strings: PresentationStrings, lang: String) -> String {
    switch NagramSettings.shared.chatListStartupFolderModeValue {
    case .telegramDefault:
        return ngI18n("Nagram.ChatListStartupFolder.telegram", lang)
    case .last:
        return ngI18n("Nagram.ChatListStartupFolder.last", lang)
    case .specific:
        guard let folderId = NagramSettings.shared.chatListStartupSpecificFolderId(accountPeerId: accountPeerId) else {
            return ngI18n("Nagram.ChatListStartupFolder.notSet", lang)
        }
        if folderId == NagramSettings.chatListAllChatsFolderId {
            return strings.ChatList_Tabs_AllChats
        }
        return "\(ngI18n("Nagram.ChatListStartupFolder.specific", lang)) #\(folderId)"
    }
}

private func nagramRowDeepLinkTokens(_ row: NagramRow) -> [String] {
    let titleKey = nagramRowTitleKey(row)
    var values = [titleKey]
    if titleKey.hasPrefix("Nagram.") {
        values.append(String(titleKey.dropFirst("Nagram.".count)))
    }
    values.append(contentsOf: nagramRowDeepLinkAliases(titleKey: titleKey))
    return values.map(normalizedNagramDeepLinkToken)
}

private func nagramRowDeepLinkKey(_ row: NagramRow) -> String {
    let titleKey = nagramRowTitleKey(row)
    if titleKey.hasPrefix("Nagram.") {
        return String(titleKey.dropFirst("Nagram.".count))
    }
    return titleKey
}

private func nagramSettingsDeepLink(tab: NextgramSettingsCategory, row: NagramRow) -> String {
    var components = URLComponents()
    components.scheme = "https"
    components.host = "t.me"
    components.path = "/nasettings/\(tab.rawValue)"
    components.queryItems = [
        URLQueryItem(name: "p", value: "ios"),
        URLQueryItem(name: "r", value: nagramRowDeepLinkKey(row))
    ]
    return components.url?.absoluteString ?? "https://t.me/nasettings/\(tab.rawValue)?p=ios&r=\(nagramRowDeepLinkKey(row))"
}

private func nagramTabForDeepLinkSection(_ section: String?) -> NextgramSettingsCategory? {
    guard let section else {
        return nil
    }
    let token = normalizedNagramDeepLinkToken(section)
    if let category = NextgramSettingsCategory(rawValue: token) {
        return category
    }
    switch token {
    case "general", "g", "interface", "profile":
        return .appearance
    case "chats", "c", "message", "messages", "gesture":
        return .chat
    case "camera", "stickers", "emoji", "experimental", "e":
        return .media
    case "other", "o", "account", "a", "about":
        return .tools
    case "calls":
        return .network
    default:
        return nil
    }
}

private func parseNagramDeepLinkRequest(_ deepLinkPath: String?) -> NagramDeepLinkRequest? {
    guard var raw = deepLinkPath?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else {
        return nil
    }
    if raw.lowercased().hasPrefix("nagram") {
        raw = String(raw.dropFirst("nagram".count))
        if raw.hasPrefix("/") {
            raw = String(raw.dropFirst())
        }
    }

    let urlString: String
    if raw.isEmpty {
        urlString = "nagram://settings"
    } else if raw.hasPrefix("?") {
        urlString = "nagram://settings\(raw)"
    } else {
        urlString = "nagram://settings/\(raw)"
    }

    guard let components = URLComponents(string: urlString) else {
        return nil
    }

    let pathComponents = components.path.split(separator: "/").map(String.init)
    let section = pathComponents.first
    var row: String?
    for item in components.queryItems ?? [] {
        switch item.name.lowercased() {
        case "r", "row":
            if let value = item.value, !value.isEmpty {
                row = value
            }
        default:
            break
        }
    }
    return NagramDeepLinkRequest(section: section, row: row)
}

private func nagramDeepLinkTarget(deepLinkPath: String?, groups: [NagramGroup]) -> NagramDeepLinkTarget {
    let request = parseNagramDeepLinkRequest(deepLinkPath)
    var selectedTab = nagramTabForDeepLinkSection(request?.section) ?? .appearance
    var rowIndex: Int?

    let rowCandidates = [request?.row, request?.section].compactMap { value -> String? in
        guard let value, nagramTabForDeepLinkSection(value) == nil else {
            return nil
        }
        return normalizedNagramDeepLinkToken(value)
    }

    if !rowCandidates.isEmpty {
        var globalRowIndex = 0
        scan: for group in groups {
            for row in group.rows {
                let tokens = nagramRowDeepLinkTokens(row)
                if rowCandidates.contains(where: { tokens.contains($0) }) {
                    selectedTab = group.tab
                    rowIndex = globalRowIndex
                    break scan
                }
                globalRowIndex += 1
            }
        }
    }

    return NagramDeepLinkTarget(tab: selectedTab, rowIndex: rowIndex)
}

private func nagramSensitiveMediaFooterKey() -> String {
    guard NagramSettings.shared.maskSensitiveMedia else { return "Nagram.MaskSensitiveMedia.Footer" }
    switch NagramSettings.shared.sensitiveMediaBackend {
    case .apple:
        guard #available(iOS 17.0, *) else { return "Nagram.MaskSensitiveMedia.Backend.RequiresIOS17" }
        guard Bundle.main.object(forInfoDictionaryKey: "NagramSensitiveContentAnalysisEnabled") as? Bool == true else {
            return "Nagram.MaskSensitiveMedia.MissingCapability"
        }
        if !nagramSensitiveMediaAnalysisAvailable { return "Nagram.MaskSensitiveMedia.Unavailable" }
    case .coreML:
        if nagramCoreMLModelLoadFailed { return "Nagram.MaskSensitiveMedia.Model.LoadFailed" }
        if !nagramCoreMLSensitiveMediaModelAvailable { return "Nagram.MaskSensitiveMedia.Backend.ModelUnavailable" }
        if !nagramCoreMLHasMaskingCategories { return "Nagram.MaskSensitiveMedia.Model.NoCategories" }
    }
    return "Nagram.MaskSensitiveMedia.Footer"
}

private struct NagramGroup {
    let tab: NextgramSettingsCategory
    let headerKey: String?
    let footerKey: String?
    let rows: [NagramRow]
    var page: Int = 0
}

private func nagramGroups(
    hideCalls: @escaping () -> Bool,
    setHideCalls: @escaping (Bool) -> Void,
    sensitiveContentConfiguration: @escaping () -> ContentSettingsConfiguration?,
    setSensitiveContentEnabled: @escaping (Bool) -> Void,
    latencyTestAction: @escaping () -> Void,
    setLocalNotificationFallbackEnabled: @escaping (Bool) -> Void,
    notificationDiagnosticsAction: @escaping () -> Void,
    notificationFilterAction: @escaping () -> Void,
    setMaskSensitiveMedia: @escaping (Bool) -> Void,
    sensitiveMediaScopeAction: @escaping () -> Void,
    chatSwipeButtonsAction: @escaping () -> Void,
    contactOriginalNameAction: @escaping () -> Void,
    profileTabsAction: @escaping () -> Void,
    bottomBarLayoutAction: @escaping () -> Void,
    fontsAction: @escaping () -> Void,
    nameDisplayOrder: @escaping () -> PresentationPersonNameOrder = { .firstLast },
    setNameDisplayOrder: @escaping (PresentationPersonNameOrder) -> Void = { _ in },
    appIconsAction: @escaping () -> Void,
    antiRecallRulesAction: @escaping () -> Void,
    exportDeletedMessagesAction: @escaping () -> Void,
    importDeletedMessagesAction: @escaping () -> Void,
    messageMenuAction: @escaping () -> Void,
    regexFiltersAction: @escaping () -> Void,
    memberNotificationsAction: @escaping () -> Void,
    inlineBotRulesAction: @escaping () -> Void,
    llmTranslationSettingsAction: @escaping () -> Void,
    summarySettingsAction: @escaping () -> Void,
    sttSettingsAction: @escaping () -> Void,
    lyricsSourcesAction: @escaping () -> Void,
    channelFeedSettingsAction: @escaping () -> Void,
    groupProfileSettingsAction: @escaping () -> Void,
    sessionBackupAction: @escaping () -> Void,
    pluginsAction: @escaping () -> Void,
    badgeStyleAction: @escaping () -> Void,
    settingsBackupAction: @escaping () -> Void,
    showcaseAction: @escaping () -> Void
) -> [NagramGroup] {
    let sensitiveContentEnabled: () -> Bool = {
        return sensitiveContentConfiguration()?.sensitiveContentEnabled ?? false
    }
    let sensitiveContentCanAdjust: () -> Bool = {
        return sensitiveContentConfiguration()?.canAdjustSensitiveContent ?? false
    }
    return [
        NagramGroup(tab: .chat, headerKey: nil, footerKey: nil, rows: [
            .toggle(titleKey: "Nagram.ChatListQuickFilters", get: { NagramSettings.shared.chatListQuickFiltersEnabled }, set: { NagramSettings.shared.chatListQuickFiltersEnabled = $0 }),
            .navigation(titleKey: "Nagram.ChannelFeed.Settings", action: channelFeedSettingsAction),
            .toggle(titleKey: "Nagram.ChatSearchHideDuplicateRecents", get: { NagramSettings.shared.chatSearchHideRecentListWhenTopPeersVisible }, set: { NagramSettings.shared.chatSearchHideRecentListWhenTopPeersVisible = $0 }),
            .toggle(titleKey: "Nagram.ChatListUnreadFirst", get: { NagramSettings.shared.chatListUnreadFirst }, set: { value in
                NagramSettings.shared.chatListUnreadFirst = value
                if value {
                    NagramSettings.shared.chatListOldestFirst = false
                }
            }),
            .toggle(titleKey: "Nagram.ChatListOldestFirst", get: { NagramSettings.shared.chatListOldestFirst }, set: { value in
                NagramSettings.shared.chatListOldestFirst = value
                if value {
                    NagramSettings.shared.chatListUnreadFirst = false
                }
            }),
            .toggle(titleKey: "Nagram.HideSavedAndArchivedMessagesInList", get: { NagramSettings.shared.hideSavedAndArchivedMessagesInList }, set: { NagramSettings.shared.hideSavedAndArchivedMessagesInList = $0 }),
            .toggle(titleKey: "Nagram.DisableCommunityChatGrouping", get: { NagramSettings.shared.disableCommunityChatGrouping }, set: { NagramSettings.shared.disableCommunityChatGrouping = $0 }),
            .choice(titleKey: "Nagram.CommunityAvatarTapAction", prefix: "Nagram.CommunityAvatarTapAction", options: NagramCommunityAvatarTapAction.allCases.map { $0.rawValue }, current: { NagramSettings.shared.communityAvatarTapActionValue.rawValue }, set: { NagramSettings.shared.communityAvatarTapAction = $0 }),
            .choice(titleKey: "Nagram.ChatListMessagePreviewStyle", prefix: "Nagram.ChatListMessagePreviewStyle", options: ["three", "two"], current: { NagramSettings.shared.chatListMessagePreviewStyleMode.rawValue }, set: { value in
                guard NagramSettings.shared.chatListRowSize.allowsThreeLinePreview else { return }
                NagramSettings.shared.chatListMessagePreviewStyle = value
            }),
            .choice(titleKey: "Nagram.ChatListRowSize", prefix: "Nagram.ChatListRowSize", options: NagramChatListRowSize.allCases.map(\.rawValue), current: { NagramSettings.shared.chatListRowSize.rawValue }, set: { value in
                guard let size = NagramChatListRowSize(rawValue: value) else { return }
                NagramSettings.shared.chatListRowSize = size
            }),
            .choice(titleKey: "Nagram.ChatListSwipeAction", prefix: "Nagram.ChatListSwipeAction", options: ["both", "switch", "quick", "none"], current: { NagramSettings.shared.chatListSwipeActionMode.rawValue }, set: { NagramSettings.shared.chatListSwipeAction = $0 }),
            .navigation(titleKey: "Nagram.ChatSwipeButtons", action: chatSwipeButtonsAction),
            .toggle(titleKey: "Nagram.HideChatListSeparators", get: { NagramSettings.shared.hideChatListSeparators }, set: { NagramSettings.shared.hideChatListSeparators = $0 }),
            .choice(titleKey: "Nagram.ChatSidebarStyle", prefix: "Nagram.ChatSidebarStyle", options: NagramChatSidebarStyle.allCases.map { $0.rawValue }, current: { NagramSettings.shared.chatSidebarStyleValue.rawValue }, set: { NagramSettings.shared.chatSidebarStyle = $0 }),
        ], page: 1),
        NagramGroup(tab: .chat, headerKey: nil, footerKey: nil, rows: [
            .startupFolder(titleKey: "Nagram.ChatListStartupFolder"),
            .choice(titleKey: "Nagram.ChatListFolderTabDisplayMode", prefix: "Nagram.ChatListFolderTabDisplayMode", options: ["text", "icon", "both"], current: { NagramSettings.shared.chatListFolderTabDisplayModeValue.rawValue }, set: { NagramSettings.shared.chatListFolderTabDisplayMode = $0 }),
            .toggle(titleKey: "Nagram.ChatListFolderTabsCompact", get: { NagramSettings.shared.chatListFolderTabsCompact }, set: { NagramSettings.shared.chatListFolderTabsCompact = $0 }),
            .toggle(titleKey: "Nagram.HideFolderUnreadCount", get: { NagramSettings.shared.hideFolderUnreadCount }, set: { NagramSettings.shared.hideFolderUnreadCount = $0 }),
            .toggle(titleKey: "Nagram.HideAllChatsFolder", get: { NagramSettings.shared.hideAllChatsFolder }, set: { NagramSettings.shared.hideAllChatsFolder = $0 }),
            .toggle(titleKey: "Nagram.ShowFoldersInShareSheet", get: { NagramSettings.shared.showFoldersInShareSheet }, set: { NagramSettings.shared.showFoldersInShareSheet = $0 }),
            .toggle(titleKey: "Nagram.ChooseFolderAfterJoining", get: { NagramSettings.shared.chooseFolderAfterJoining }, set: { NagramSettings.shared.chooseFolderAfterJoining = $0 }),
            .toggle(titleKey: "Nagram.ShowArchiveInFolders", get: { NagramSettings.shared.showArchiveInFolders }, set: { NagramSettings.shared.showArchiveInFolders = $0 }),
            .toggle(titleKey: "Nagram.OpenArchiveOnPull", get: { NagramSettings.shared.openArchiveOnPull }, set: { NagramSettings.shared.openArchiveOnPull = $0 }),
        ], page: 2),
        NagramGroup(tab: .media, headerKey: "Nagram.Settings.Tab.Playback", footerKey: "Nagram.MusicPlayer.SystemNowPlayingHint", rows: [
            .toggle(titleKey: "Nagram.MusicPlaylistShowFileSize", get: { NagramSettings.shared.musicPlaylistShowFileSize }, set: { NagramSettings.shared.musicPlaylistShowFileSize = $0 }),
            .toggle(titleKey: "Nagram.MusicPlaylistShowDownloadStatus", get: { NagramSettings.shared.musicPlaylistShowDownloadStatus }, set: { NagramSettings.shared.musicPlaylistShowDownloadStatus = $0 }),
            .choice(titleKey: "Nagram.MusicPlayer.SystemNowPlaying", prefix: "Nagram.MusicPlayer.SystemNowPlaying", options: ["always", "background", "never"], current: { NagramSettings.shared.musicSystemNowPlaying }, set: { NagramSettings.shared.musicSystemNowPlaying = $0 }),
            .toggle(titleKey: "Nagram.MusicPlayerModernUI", get: { NagramSettings.shared.musicPlayerModernUI }, set: { NagramSettings.shared.musicPlayerModernUI = $0 }),
            .toggle(titleKey: "Nagram.VideoPIPSwipeUp", get: { NagramSettings.shared.videoPIPSwipeDirection == "up" }, set: { NagramSettings.shared.videoPIPSwipeDirection = $0 ? "up" : "none" }),
            .choice(titleKey: "Nagram.DefaultVideoQuality", prefix: "Nagram.DefaultVideoQuality", options: ["auto", "highest", "lowest"],
                current: { NagramSettings.shared.defaultVideoQuality }, set: { NagramSettings.shared.defaultVideoQuality = $0 }),
        ]),
        NagramGroup(tab: .media, headerKey: "Nagram.ImageEnhancement", footerKey: nil, rows: [
            .toggle(titleKey: "Nagram.EnhanceChatPhotos", get: { NagramSettings.shared.enhanceChatPhotos }, set: { NagramSettings.shared.enhanceChatPhotos = $0 }),
            .toggle(titleKey: "Nagram.EnhanceStoryPhotos", get: { NagramSettings.shared.enhanceStoryPhotos }, set: { NagramSettings.shared.enhanceStoryPhotos = $0 }),
        ]),
        NagramGroup(tab: .media, headerKey: "Nagram.MusicPlayer.StyleSettings", footerKey: "Nagram.MusicPlayer.OnlineLyricsPrivacy", rows: [
            .choice(titleKey: "Nagram.MusicPlayer.CoverLayout", prefix: "Nagram.MusicPlayer.CoverLayout", options: NagramMusicPlayerCoverLayout.allCases.map { $0.rawValue }, current: { NagramSettings.shared.musicPlayerCoverLayoutValue.rawValue }, set: { NagramSettings.shared.musicPlayerCoverLayout = $0 }),
            .toggle(titleKey: "Nagram.MusicPlayer.OnlineArtwork", get: { NagramSettings.shared.musicPlayerOnlineArtwork },
                set: { NagramSettings.shared.musicPlayerOnlineArtwork = $0 }, isVisible: { NagramSettings.shared.musicPlayerModernUI }),
            .choice(titleKey: "Nagram.MusicPlayer.ArtworkEnhancement", prefix: "Nagram.MusicPlayer.ArtworkEnhancement", options: NagramMusicPlayerArtworkEnhancement.allCases.map(\.rawValue),
                current: { NagramSettings.shared.musicPlayerArtworkEnhancementValue.rawValue }, set: { NagramSettings.shared.musicPlayerArtworkEnhancement = $0 },
                isVisible: { NagramSettings.shared.musicPlayerModernUI }),
            .toggle(titleKey: "Nagram.MusicPlayer.SmartArtworkCrop", get: { NagramSettings.shared.musicPlayerSmartArtworkCrop },
                set: { NagramSettings.shared.musicPlayerSmartArtworkCrop = $0 },
                isVisible: { NagramSettings.shared.musicPlayerModernUI && NagramSettings.shared.musicPlayerCoverLayoutValue == .fullscreen }),
            .choice(titleKey: "Nagram.MusicPlayer.FullscreenBlurHeight", prefix: "Nagram.MusicPlayer.FullscreenBlurHeight", options: NagramMusicPlayerFullscreenBlurHeight.allCases.map(\.rawValue),
                current: { NagramSettings.shared.musicPlayerFullscreenBlurHeightValue.rawValue }, set: { NagramSettings.shared.musicPlayerFullscreenBlurHeight = $0 },
                isVisible: { NagramSettings.shared.musicPlayerModernUI && NagramSettings.shared.musicPlayerCoverLayoutValue == .fullscreen }),
            .slider(titleKey: "Nagram.MusicPlayer.FullscreenBlurPercent", minValue: 10, maxValue: 50,
                get: { NagramSettings.shared.musicPlayerFullscreenBlurPercentValue }, set: { NagramSettings.shared.musicPlayerFullscreenBlurPercent = $0 },
                isVisible: { NagramSettings.shared.musicPlayerModernUI && NagramSettings.shared.musicPlayerCoverLayoutValue == .fullscreen && NagramSettings.shared.musicPlayerFullscreenBlurHeightValue == .custom }),
            .choice(titleKey: "Nagram.MusicPlayer.Background", prefix: "Nagram.MusicPlayer.Background", options: NagramMusicPlayerBackground.allCases.map { $0.rawValue }, current: { NagramSettings.shared.musicPlayerBackgroundValue.rawValue }, set: { NagramSettings.shared.musicPlayerBackground = $0 }),
            .choice(titleKey: "Nagram.MusicPlayer.Colors", prefix: "Nagram.MusicPlayer.Colors", options: NagramMusicPlayerColors.allCases.map { $0.rawValue }, current: { NagramSettings.shared.musicPlayerColorsValue.rawValue }, set: { NagramSettings.shared.musicPlayerColors = $0 }),
            .input(titleKey: "Nagram.MusicPlayer.CustomColor", placeholderKey: "Nagram.MusicPlayer.CustomColor.Placeholder", get: { NagramSettings.shared.musicPlayerCustomColor }, set: {
                NagramSettings.shared.musicPlayerCustomColor = String($0.trimmingCharacters(in: .whitespacesAndNewlines).prefix(7))
            }, isSecret: false, isVisible: { NagramSettings.shared.musicPlayerColorsValue == .custom }),
            .slider(titleKey: "Nagram.MusicPlayer.CoverSize", minValue: 60, maxValue: 100, get: { NagramSettings.shared.musicPlayerCoverSizeValue }, set: { NagramSettings.shared.musicPlayerCoverSize = $0 }, isVisible: { NagramSettings.shared.musicPlayerModernUI }),
            .slider(titleKey: "Nagram.MusicPlayer.PausedCoverSize", minValue: 60, maxValue: 100, get: { NagramSettings.shared.musicPlayerPausedCoverSizeValue }, set: { NagramSettings.shared.musicPlayerPausedCoverSize = $0 }, isVisible: { NagramSettings.shared.musicPlayerModernUI && NagramSettings.shared.musicPlayerCoverLayoutValue == .card }),
            .slider(titleKey: "Nagram.MusicPlayer.CoverCornerRadius", minValue: 0, maxValue: 48, get: { NagramSettings.shared.musicPlayerCoverCornerRadiusValue }, set: { NagramSettings.shared.musicPlayerCoverCornerRadius = $0 }, isVisible: { NagramSettings.shared.musicPlayerModernUI }),
            .choice(titleKey: "Nagram.MusicPlayer.TitleAlignment", prefix: "Nagram.MusicPlayer.TitleAlignment", options: ["left", "center"], current: { NagramSettings.shared.musicPlayerTitleAlignmentValue }, set: { NagramSettings.shared.musicPlayerTitleAlignment = $0 }),
            .slider(titleKey: "Nagram.MusicPlayer.TitleFontSize", minValue: 20, maxValue: 32, get: { NagramSettings.shared.musicPlayerTitleFontSizeValue }, set: { NagramSettings.shared.musicPlayerTitleFontSize = $0 }, isVisible: { NagramSettings.shared.musicPlayerModernUI }),
            .slider(titleKey: "Nagram.MusicPlayer.ControlScale", minValue: 80, maxValue: 120, get: { NagramSettings.shared.musicPlayerControlScaleValue }, set: { NagramSettings.shared.musicPlayerControlScale = $0 }, isVisible: { NagramSettings.shared.musicPlayerModernUI }),
            .toggle(titleKey: "Nagram.MusicPlayer.DiscRotation", get: { NagramSettings.shared.musicPlayerDiscRotation }, set: { NagramSettings.shared.musicPlayerDiscRotation = $0 }, isVisible: { NagramSettings.shared.musicPlayerModernUI && NagramSettings.shared.musicPlayerCoverLayoutValue == .disc }),
            .toggle(titleKey: "Nagram.MusicPlayer.SwipeToSkip", get: { NagramSettings.shared.musicPlayerSwipeToSkip }, set: { NagramSettings.shared.musicPlayerSwipeToSkip = $0 }, isVisible: { NagramSettings.shared.musicPlayerModernUI }),
            .toggle(titleKey: "Nagram.MusicPlayer.ArtworkMotion", get: { NagramSettings.shared.musicPlayerArtworkMotion }, set: { NagramSettings.shared.musicPlayerArtworkMotion = $0 }, isVisible: { NagramSettings.shared.musicPlayerModernUI }),
            .toggle(titleKey: "Nagram.MusicPlayer.ArtworkMetadata", get: { NagramSettings.shared.musicPlayerArtworkMetadata }, set: { NagramSettings.shared.musicPlayerArtworkMetadata = $0 }, isVisible: { NagramSettings.shared.musicPlayerModernUI }),
            .toggle(titleKey: "Nagram.MusicPlayer.Lyrics", get: { NagramSettings.shared.musicPlayerLyricsEnabled }, set: { NagramSettings.shared.musicPlayerLyricsEnabled = $0 }, isVisible: { NagramSettings.shared.musicPlayerModernUI }),
            .toggle(titleKey: "Nagram.MusicPlayer.LyricsTranslation", get: { NagramSettings.shared.musicPlayerLyricsTranslation }, set: { NagramSettings.shared.musicPlayerLyricsTranslation = $0 }, isVisible: { NagramSettings.shared.musicPlayerModernUI && NagramSettings.shared.musicPlayerLyricsEnabled }),
            .toggle(titleKey: "Nagram.MusicPlayer.OnlineLyrics", get: { NagramSettings.shared.musicPlayerOnlineLyricsEnabled }, set: { NagramSettings.shared.musicPlayerOnlineLyricsEnabled = $0 }, isVisible: { NagramSettings.shared.musicPlayerModernUI && NagramSettings.shared.musicPlayerLyricsEnabled }),
            .navigation(titleKey: "Nagram.MusicPlayer.SourcePriority", action: lyricsSourcesAction),
            .toggle(titleKey: "Nagram.MusicPlayer.ShowVolume", get: { NagramSettings.shared.musicPlayerShowVolume }, set: { NagramSettings.shared.musicPlayerShowVolume = $0 }, isVisible: { NagramSettings.shared.musicPlayerModernUI }),
            .toggle(titleKey: "Nagram.MusicPlayer.ElasticProgress", get: { NagramSettings.shared.musicPlayerElasticProgress }, set: { NagramSettings.shared.musicPlayerElasticProgress = $0 }, isVisible: { NagramSettings.shared.musicPlayerModernUI }),
            .toggle(titleKey: "Nagram.MusicPlayer.ElasticVolume", get: { NagramSettings.shared.musicPlayerElasticVolume }, set: { NagramSettings.shared.musicPlayerElasticVolume = $0 }, isVisible: { NagramSettings.shared.musicPlayerModernUI }),
            .toggle(titleKey: "Nagram.MusicPlayer.TapToSeek", get: { NagramSettings.shared.musicPlayerTapToSeek }, set: { NagramSettings.shared.musicPlayerTapToSeek = $0 }, isVisible: { NagramSettings.shared.musicPlayerModernUI }),
            .toggle(titleKey: "Nagram.MusicPlayer.ShowRemainingTime", get: { NagramSettings.shared.musicPlayerShowRemainingTime }, set: { NagramSettings.shared.musicPlayerShowRemainingTime = $0 }, isVisible: { NagramSettings.shared.musicPlayerModernUI }),
            .toggle(titleKey: "Nagram.MusicPlayer.LyricsWordHighlight", get: { NagramSettings.shared.musicPlayerLyricsWordHighlight }, set: { NagramSettings.shared.musicPlayerLyricsWordHighlight = $0 }, isVisible: { NagramSettings.shared.musicPlayerModernUI && NagramSettings.shared.musicPlayerLyricsEnabled }),
            .toggle(titleKey: "Nagram.MusicPlayer.LyricsWordFloat", get: { NagramSettings.shared.musicPlayerLyricsWordFloat }, set: { NagramSettings.shared.musicPlayerLyricsWordFloat = $0 }, isVisible: { NagramSettings.shared.musicPlayerModernUI && NagramSettings.shared.musicPlayerLyricsEnabled }),
            .toggle(titleKey: "Nagram.MusicPlayer.LyricsGlow", get: { NagramSettings.shared.musicPlayerLyricsGlow }, set: { NagramSettings.shared.musicPlayerLyricsGlow = $0 }, isVisible: { NagramSettings.shared.musicPlayerModernUI && NagramSettings.shared.musicPlayerLyricsEnabled }),
            .toggle(titleKey: "Nagram.MusicPlayer.LyricsBlur", get: { NagramSettings.shared.musicPlayerLyricsBlur }, set: { NagramSettings.shared.musicPlayerLyricsBlur = $0 }, isVisible: { NagramSettings.shared.musicPlayerModernUI && NagramSettings.shared.musicPlayerLyricsEnabled }),
            .toggle(titleKey: "Nagram.MusicPlayer.LyricsLayeredBlur", get: { NagramSettings.shared.musicPlayerLyricsLayeredBlur }, set: { NagramSettings.shared.musicPlayerLyricsLayeredBlur = $0 }, isVisible: { NagramSettings.shared.musicPlayerModernUI && NagramSettings.shared.musicPlayerLyricsEnabled && NagramSettings.shared.musicPlayerLyricsBlur }),
            .toggle(titleKey: "Nagram.MusicPlayer.LyricsScale", get: { NagramSettings.shared.musicPlayerLyricsScale }, set: { NagramSettings.shared.musicPlayerLyricsScale = $0 }, isVisible: { NagramSettings.shared.musicPlayerModernUI && NagramSettings.shared.musicPlayerLyricsEnabled }),
            .toggle(titleKey: "Nagram.MusicPlayer.LyricsLinearScroll", get: { NagramSettings.shared.musicPlayerLyricsLinearScroll }, set: { NagramSettings.shared.musicPlayerLyricsLinearScroll = $0; if $0 { NagramSettings.shared.musicPlayerLyricsSpringScroll = false } }, isVisible: { NagramSettings.shared.musicPlayerModernUI && NagramSettings.shared.musicPlayerLyricsEnabled }),
            .toggle(titleKey: "Nagram.MusicPlayer.LyricsSpringScroll", get: { NagramSettings.shared.musicPlayerLyricsSpringScroll }, set: { NagramSettings.shared.musicPlayerLyricsSpringScroll = $0; if $0 { NagramSettings.shared.musicPlayerLyricsLinearScroll = false } }, isVisible: { NagramSettings.shared.musicPlayerModernUI && NagramSettings.shared.musicPlayerLyricsEnabled }),
            .toggle(titleKey: "Nagram.MusicPlayer.LyricsStagger", get: { NagramSettings.shared.musicPlayerLyricsStagger }, set: { NagramSettings.shared.musicPlayerLyricsStagger = $0 }, isVisible: { NagramSettings.shared.musicPlayerModernUI && NagramSettings.shared.musicPlayerLyricsEnabled && (NagramSettings.shared.musicPlayerLyricsLinearScroll || NagramSettings.shared.musicPlayerLyricsSpringScroll) }),
            .toggle(titleKey: "Nagram.MusicPlayer.LyricsInterlude", get: { NagramSettings.shared.musicPlayerLyricsInterlude }, set: { NagramSettings.shared.musicPlayerLyricsInterlude = $0 }, isVisible: { NagramSettings.shared.musicPlayerModernUI && NagramSettings.shared.musicPlayerLyricsEnabled }),
            .toggle(titleKey: "Nagram.MusicPlayer.LyricsEdgeFade", get: { NagramSettings.shared.musicPlayerLyricsEdgeFade }, set: { NagramSettings.shared.musicPlayerLyricsEdgeFade = $0 }, isVisible: { NagramSettings.shared.musicPlayerModernUI && NagramSettings.shared.musicPlayerLyricsEnabled }),
            .slider(titleKey: "Nagram.MusicPlayer.LyricsFontSize", minValue: 20, maxValue: 40, get: { NagramSettings.shared.musicPlayerLyricsFontSizeValue }, set: { NagramSettings.shared.musicPlayerLyricsFontSize = $0 }, isVisible: { NagramSettings.shared.musicPlayerModernUI && NagramSettings.shared.musicPlayerLyricsEnabled }),
            .slider(titleKey: "Nagram.MusicPlayer.BlurIntensity", minValue: 0, maxValue: 60, get: { NagramSettings.shared.musicPlayerBlurIntensityValue }, set: { NagramSettings.shared.musicPlayerBlurIntensity = $0 }, isVisible: { NagramSettings.shared.musicPlayerModernUI && NagramSettings.shared.musicPlayerBackgroundValue == .blur }),
            .navigation(titleKey: "Nagram.MusicPlayer.Reset", action: {}),
        ]),
        NagramGroup(tab: .appearance, headerKey: "Nagram.Section.Interface", footerKey: "Nagram.GlassTransparency.Footer", rows: [
            .navigation(titleKey: "Nagram.Settings.AppIcons", action: appIconsAction),
            .navigation(titleKey: "Nagram.BottomBarLayout", action: bottomBarLayoutAction),
            .navigation(titleKey: "Nagram.Fonts.Title", action: fontsAction),
            .choice(titleKey: "Nagram.NameDisplayOrder", prefix: "Nagram.NameDisplayOrder", options: ["firstLast", "lastFirst"], current: {
                return nameDisplayOrder() == .lastFirst ? "lastFirst" : "firstLast"
            }, set: { value in
                setNameDisplayOrder(value == "lastFirst" ? .lastFirst : .firstLast)
            }),
            .toggle(titleKey: "Nagram.HideTabBarPermissionWarnings", get: { NagramSettings.shared.hideTabBarPermissionWarnings }, set: { NagramSettings.shared.hideTabBarPermissionWarnings = $0 }),
            .toggle(titleKey: "Nagram.ShowAppBadge", get: { NagramSettings.shared.showAppBadge }, set: { NagramSettings.shared.showAppBadge = $0 }),
            .toggle(titleKey: "Nagram.HideContactsLimitedAccessBanner", get: { NagramSettings.shared.hideContactsLimitedAccessBanner }, set: { NagramSettings.shared.hideContactsLimitedAccessBanner = $0 }),
            .choice(titleKey: "Nagram.GlassTransparency", prefix: "Nagram.GlassTransparency", options: ["system", "custom"], current: { NagramSettings.shared.glassTransparencyModeValue.rawValue }, set: { NagramSettings.shared.glassTransparencyMode = $0 }),
            .slider(titleKey: "Nagram.GlassTransparency.OverlayOpacity", minValue: 0, maxValue: 100, get: { NagramSettings.shared.glassTransparencyPercent }, set: { NagramSettings.shared.glassTransparencyPercent = $0 }, isVisible: { NagramSettings.shared.glassTransparencyModeValue == .custom }),
            .toggle(titleKey: "Nagram.HideChatBackUnreadCount", get: { NagramSettings.shared.hideChatBackUnreadCount }, set: { NagramSettings.shared.hideChatBackUnreadCount = $0 }),
            .toggle(titleKey: "Nagram.ForceCenterChatTitle", get: { NagramSettings.shared.forceCenterChatTitle }, set: { NagramSettings.shared.forceCenterChatTitle = $0 }),
            .toggle(titleKey: "Nagram.HideChatTitleGlass", get: { NagramSettings.shared.hideChatTitleGlass }, set: { NagramSettings.shared.hideChatTitleGlass = $0 }),
            .toggle(titleKey: "Nagram.ChatHeaderBlur", get: { NagramSettings.shared.chatHeaderBlurEnabled }, set: { NagramSettings.shared.chatHeaderBlurEnabled = $0 }),
            .toggle(titleKey: "Nagram.ChatHeaderShade", get: { NagramSettings.shared.chatHeaderShadeEnabled }, set: { NagramSettings.shared.chatHeaderShadeEnabled = $0 }),
            .toggle(titleKey: "Nagram.GlobalHeaderBlur", get: { NagramSettings.shared.globalHeaderBlurEnabled }, set: { NagramSettings.shared.globalHeaderBlurEnabled = $0 }),
            .toggle(titleKey: "Nagram.GlobalHeaderShade", get: { NagramSettings.shared.globalHeaderShadeEnabled }, set: { NagramSettings.shared.globalHeaderShadeEnabled = $0 }),
            .slider(titleKey: "Nagram.ChatHeaderLightShade", minValue: 0, maxValue: 100, get: { NagramSettings.shared.chatHeaderLightShadeOpacity }, set: { NagramSettings.shared.chatHeaderLightShadeOpacity = $0 }, isVisible: { NagramSettings.shared.chatHeaderShadeEnabled || NagramSettings.shared.globalHeaderShadeEnabled }),
            .slider(titleKey: "Nagram.ChatHeaderDarkShade", minValue: 0, maxValue: 100, get: { NagramSettings.shared.chatHeaderDarkShadeOpacity }, set: { NagramSettings.shared.chatHeaderDarkShadeOpacity = $0 }, isVisible: { NagramSettings.shared.chatHeaderShadeEnabled || NagramSettings.shared.globalHeaderShadeEnabled }),
            .toggle(titleKey: "Nagram.ControlHighlight", get: { NagramSettings.shared.controlHighlightEnabled }, set: { NagramSettings.shared.controlHighlightEnabled = $0 }),
        ]),
        NagramGroup(tab: .appearance, headerKey: nil, footerKey: "Nagram.IgnoreChatThemesAndWallpapers.Footer", rows: [
            .toggle(titleKey: "Nagram.IgnoreChatThemesAndWallpapers", get: { NagramSettings.shared.ignoreChatThemesAndWallpapers }, set: { NagramSettings.shared.ignoreChatThemesAndWallpapers = $0 }),
        ]),
        NagramGroup(tab: .privacy, headerKey: "Nagram.Section.Stories", footerKey: nil, rows: [
            .toggle(titleKey: "Nagram.HideStories", get: { NagramSettings.shared.hideStories }, set: { NagramSettings.shared.hideStories = $0 }),
            .toggle(titleKey: "Nagram.Stories.Confirm", get: { NagramSettings.shared.confirmBeforeViewingStories }, set: { NagramSettings.shared.confirmBeforeViewingStories = $0 }),
            .toggle(titleKey: "Nagram.HideRepostToStory", get: { NagramSettings.shared.hideRepostToStory }, set: { NagramSettings.shared.hideRepostToStory = $0 }, isVisible: { !NagramSettings.shared.hideStories }),
            .toggle(titleKey: "Nagram.HideTopStories", get: { NagramSettings.shared.hideTopStories }, set: { NagramSettings.shared.hideTopStories = $0 }, isVisible: { !NagramSettings.shared.hideStories }),
            .toggle(titleKey: "Nagram.DisableStoryCameraSwipe", get: { NagramSettings.shared.disableStoryCameraSwipe }, set: { NagramSettings.shared.disableStoryCameraSwipe = $0 }, isVisible: { !NagramSettings.shared.hideStories }),
            .toggle(titleKey: "Nagram.DisableChatAvatarStories", get: { NagramSettings.shared.disableChatAvatarStories }, set: { NagramSettings.shared.disableChatAvatarStories = $0 }, isVisible: { !NagramSettings.shared.hideStories }),
        ]),
        NagramGroup(tab: .media, headerKey: "Nagram.Section.Camera", footerKey: "Nagram.Section.Camera.Footer", rows: [
            .toggle(titleKey: "Nagram.DisableGalleryCamera", get: { NagramSettings.shared.disableGalleryCamera }, set: { NagramSettings.shared.disableGalleryCamera = $0 }),
            .toggle(titleKey: "Nagram.DisableGalleryCameraPreview", get: { NagramSettings.shared.disableGalleryCameraPreview }, set: { NagramSettings.shared.disableGalleryCameraPreview = $0 }),
            .choice(titleKey: "Nagram.RoundVideoCamera", prefix: "Nagram.RoundVideoCamera", options: ["front", "back"], current: { NagramSettings.shared.roundVideoCameraValue.rawValue }, set: { NagramSettings.shared.roundVideoCamera = $0 }),
        ], page: 1),
        NagramGroup(tab: .network, headerKey: "Nagram.Section.Network", footerKey: nil, rows: [
            .navigation(titleKey: "Nagram.TelegramLatency", action: latencyTestAction),
            .choice(titleKey: "Nagram.DownloadSpeedBoost", prefix: "Nagram.DownloadSpeedBoost", options: ["none", "medium", "maximum"], current: { NagramSettings.shared.downloadSpeedBoost }, set: { NagramSettings.shared.downloadSpeedBoost = $0 }),
            .toggle(titleKey: "Nagram.UploadSpeedBoost", get: { NagramSettings.shared.uploadSpeedBoost }, set: { NagramSettings.shared.uploadSpeedBoost = $0 }),
        ]),
        // 消息
        NagramGroup(tab: .chat, headerKey: "Nagram.Section.MessageDisplay", footerKey: "Nagram.ChineseScriptMode.Footer", rows: [
            .toggle(titleKey: "Nagram.ChatAutoremoveBadge", get: { NagramSettings.shared.chatAutoremoveBadgeEnabled }, set: { NagramSettings.shared.chatAutoremoveBadgeEnabled = $0 }),
            .toggle(titleKey: "Nagram.ChatToolsEnabled", get: { NagramSettings.shared.chatToolsEnabled }, set: { NagramSettings.shared.chatToolsEnabled = $0 }),
            .toggle(titleKey: "Nagram.SecondsInMessages", get: { NagramSettings.shared.secondsInMessages }, set: { NagramSettings.shared.secondsInMessages = $0 }),
            .toggle(titleKey: "Nagram.ShowForwardedMessageDate", get: { NagramSettings.shared.showForwardedMessageDate }, set: { NagramSettings.shared.showForwardedMessageDate = $0 }),
            .toggle(titleKey: "Nagram.AutoRevealSpoilers", get: { NagramSettings.shared.autoRevealSpoilers }, set: { NagramSettings.shared.autoRevealSpoilers = $0 }),
            .toggle(titleKey: "Nagram.HideReactions", get: { NagramSettings.shared.hideReactions }, set: { NagramSettings.shared.hideReactions = $0 }),
            .toggle(titleKey: "Nagram.HideChannelBottomButton", get: { NagramSettings.shared.hideChannelBottomButton }, set: { NagramSettings.shared.hideChannelBottomButton = $0 }),
            .toggle(titleKey: "Nagram.HideSponsoredMessages", get: { NagramSettings.shared.hideSponsoredMessages }, set: { NagramSettings.shared.hideSponsoredMessages = $0 }),
            .toggle(titleKey: "Nagram.HidePrivateChatActivities", get: { NagramSettings.shared.hidePrivateChatActivities }, set: { NagramSettings.shared.hidePrivateChatActivities = $0 }),
            .choice(titleKey: "Nagram.ChineseScriptMode", prefix: "Nagram.ChineseScriptMode", options: NagramChineseScriptMode.allCases.map { $0.rawValue }, current: { NagramSettings.shared.chineseScriptModeValue.rawValue }, set: { NagramSettings.shared.chineseScriptMode = $0 }),
        ]),
        NagramGroup(tab: .privacy, headerKey: "Nagram.Section.MessagePreservation", footerKey: "Nagram.Section.MessagePreservation.Footer", rows: [
            .toggle(titleKey: "Nagram.AntiRecall", get: { NagramSettings.shared.antiRecallEnabled }, set: { NagramSettings.shared.antiRecallEnabled = $0 }),
            .navigation(titleKey: "Nagram.AntiRecallRules", action: antiRecallRulesAction),
            .choice(titleKey: "Nagram.DeletedMessageIndicatorStyle", prefix: "Nagram.DeletedMessageIndicatorStyle", options: ["text", "trash", "both", "hidden"], current: { NagramSettings.shared.deletedMessageIndicatorStyleValue.rawValue }, set: { NagramSettings.shared.deletedMessageIndicatorStyle = $0 }),
            .input(titleKey: "Nagram.DeletedMessageIndicatorText", placeholderKey: "Nagram.MessageDeletedRetained", get: { NagramSettings.shared.deletedMessageIndicatorText }, set: { NagramSettings.shared.deletedMessageIndicatorText = String($0.prefix(24)) }, isSecret: false, isVisible: {
                let style = NagramSettings.shared.deletedMessageIndicatorStyleValue
                return style == .text || style == .trashAndText
            }),
            .input(titleKey: "Nagram.DeletedMessageIndicatorColor", placeholderKey: "Nagram.DeletedMessageIndicatorColor.Placeholder", get: { NagramSettings.shared.deletedMessageIndicatorColor }, set: { NagramSettings.shared.deletedMessageIndicatorColor = $0 }, isSecret: false, isVisible: { true }),
            .toggle(titleKey: "Nagram.DeletedMessageSemiTransparent", get: { NagramSettings.shared.deletedMessageSemiTransparent }, set: { NagramSettings.shared.deletedMessageSemiTransparent = $0 }),
            .slider(titleKey: "Nagram.DeletedMessageOpacity", minValue: 20, maxValue: 100, get: { min(100, max(20, NagramSettings.shared.deletedMessageOpacity)) }, set: { NagramSettings.shared.deletedMessageOpacity = $0 }, isVisible: { NagramSettings.shared.deletedMessageSemiTransparent }),
            .toggle(titleKey: "Nagram.DeletedMessageOverlay", get: { NagramSettings.shared.deletedMessageOverlayEnabled }, set: { NagramSettings.shared.deletedMessageOverlayEnabled = $0 }),
            .input(titleKey: "Nagram.DeletedMessageOverlayColor", placeholderKey: "Nagram.DeletedMessageOverlayColor.Placeholder", get: { NagramSettings.shared.deletedMessageOverlayColor }, set: { NagramSettings.shared.deletedMessageOverlayColor = String($0.prefix(7)) }, isSecret: false, isVisible: { NagramSettings.shared.deletedMessageOverlayEnabled }),
            .slider(titleKey: "Nagram.DeletedMessageOverlayOpacity", minValue: 0, maxValue: 65, get: { min(65, max(0, NagramSettings.shared.deletedMessageOverlayOpacity)) }, set: { NagramSettings.shared.deletedMessageOverlayOpacity = $0 }, isVisible: { NagramSettings.shared.deletedMessageOverlayEnabled }),
            .toggle(titleKey: "Nagram.DeletedMessageDimAvatar", get: { NagramSettings.shared.deletedMessageDimAvatar }, set: { NagramSettings.shared.deletedMessageDimAvatar = $0 }),
            .toggle(titleKey: "Nagram.PreserveBotMessages", get: { NagramSettings.shared.preserveBotMessages }, set: { NagramSettings.shared.preserveBotMessages = $0 }, isVisible: { !NagramSettings.shared.excludeBotMessagesFromInterception }),
            .toggle(titleKey: "Nagram.ExcludeBotMessagesFromInterception", get: { NagramSettings.shared.excludeBotMessagesFromInterception }, set: { NagramSettings.shared.excludeBotMessagesFromInterception = $0 }),
            .toggle(titleKey: "Nagram.SaveMessageEditHistory", get: { NagramSettings.shared.saveMessageEditHistory }, set: { NagramSettings.shared.saveMessageEditHistory = $0 }),
            .navigation(titleKey: "Nagram.DeletedMessages.Export", action: exportDeletedMessagesAction),
            .navigation(titleKey: "Nagram.DeletedMessages.Import", action: importDeletedMessagesAction),
        ]),
        NagramGroup(tab: .chat, headerKey: "Nagram.Section.MessageList", footerKey: "Nagram.StayAtLatestMessageAfterRefresh.Footer", rows: [
            .toggle(titleKey: "Nagram.StayAtLatestMessageAfterRefresh", get: { NagramSettings.shared.stayAtLatestMessageAfterRefresh }, set: { NagramSettings.shared.stayAtLatestMessageAfterRefresh = $0 }),
        ]),
        NagramGroup(tab: .chat, headerKey: "Nagram.Section.Channels", footerKey: "Nagram.HideChannelForwardButton.Footer", rows: [
            .toggle(titleKey: "Nagram.HideChannelForwardButton", get: { NagramSettings.shared.wideChannelPosts }, set: { NagramSettings.shared.wideChannelPosts = $0 }),
        ]),
        NagramGroup(tab: .translation, headerKey: "Nagram.Section.Translation", footerKey: "Nagram.Section.Translation.Footer", rows: [
            .choice(titleKey: "Nagram.TranslationProvider", prefix: "Nagram.TranslationProvider", options: NagramTranslationProvider.allCases.map { $0.rawValue }, current: { NagramSettings.shared.translationProviderValue.rawValue }, set: { NagramSettings.shared.translationProvider = $0 }),
            .navigation(titleKey: "Nagram.TranslationLLMSettings", action: llmTranslationSettingsAction),
            .navigation(titleKey: "Nagram.Summary.Settings", action: summarySettingsAction),
            .toggle(titleKey: "Nagram.TranslationKeepFormatting", get: { NagramSettings.shared.translationKeepFormatting }, set: { NagramSettings.shared.translationKeepFormatting = $0 }),
            .toggle(titleKey: "Nagram.TranslateBeforeSend", get: { NagramSettings.shared.translateBeforeSend }, set: { NagramSettings.shared.translateBeforeSend = $0 }),
            .choice(titleKey: "Nagram.TranslateBeforeSendTargetLang", prefix: "Nagram.TranslateBeforeSendTargetLang", options: ["en", "ar", "zh", "fr", "de", "it", "ja", "ko", "pt-BR", "ru", "es", "uk"], current: { NagramSettings.shared.translateBeforeSendTargetLang }, set: { NagramSettings.shared.translateBeforeSendTargetLang = $0 }),
        ]),
        NagramGroup(tab: .translation, headerKey: "Nagram.Section.STT", footerKey: "Nagram.Section.STT.Footer", rows: [
            .choice(titleKey: "Nagram.STTProvider", prefix: "Nagram.STTProvider", options: ["default", "openAICompatible"], current: { NagramSettings.shared.sttProvider == "openAICompatible" ? "openAICompatible" : "default" }, set: { NagramSettings.shared.sttProvider = $0 }),
            .navigation(titleKey: "Nagram.STTSettings", action: sttSettingsAction),
        ]),
        NagramGroup(tab: .input, headerKey: "Nagram.Section.Pangu", footerKey: "Nagram.PanguInfo", rows: [
            .toggle(titleKey: "Nagram.PanguOnReceiving", get: { NagramSettings.shared.enablePanguOnReceiving }, set: { NagramSettings.shared.enablePanguOnReceiving = $0 }),
            .toggle(titleKey: "Nagram.PanguOnSending", get: { NagramSettings.shared.enablePanguOnSending }, set: { NagramSettings.shared.enablePanguOnSending = $0 }),
            .toggle(titleKey: "Nagram.PanguOnEditing", get: { NagramSettings.shared.enablePanguOnEditing }, set: { NagramSettings.shared.enablePanguOnEditing = $0 }),
        ]),
        NagramGroup(tab: .chat, headerKey: "Nagram.Section.MessageMenu", footerKey: nil, rows: [
            .navigation(titleKey: "Nagram.MessageMenu", action: messageMenuAction),
            .toggle(titleKey: "Nagram.HideQuickForwardButton", get: { NagramSettings.shared.hideQuickForwardButton }, set: { NagramSettings.shared.hideQuickForwardButton = $0 }),
            .toggle(titleKey: "Nagram.ConfirmUnpinMessages", get: { NagramSettings.shared.confirmUnpinMessages }, set: { NagramSettings.shared.confirmUnpinMessages = $0 }),
            .toggle(titleKey: "Nagram.PreselectMessageModerationActions", get: { NagramSettings.shared.preselectMessageModerationActions }, set: { NagramSettings.shared.preselectMessageModerationActions = $0 }),
        ]),
        NagramGroup(tab: .privacy, headerKey: "Nagram.Section.Filtering", footerKey: "Nagram.RegexFilters.Main.Footer", rows: [
            .toggle(titleKey: "Nagram.RegexFilters.GlobalEnabled", get: { NagramSettings.shared.regexFiltersEnabled }, set: { NagramSettings.shared.regexFiltersEnabled = $0 }),
            .toggle(titleKey: "Nagram.RegexFilters.FilterOutgoing", get: { NagramSettings.shared.regexFiltersFilterOutgoing }, set: { NagramSettings.shared.regexFiltersFilterOutgoing = $0 }),
            .navigation(titleKey: "Nagram.RegexFilters", action: regexFiltersAction),
        ]),
        // 贴纸尺寸:单独成段,header 即标题,行内滑杆中央显示当前 %。
        NagramGroup(tab: .media, headerKey: "Nagram.StickerSize", footerKey: nil, rows: [
            .slider(titleKey: nil, minValue: 50, maxValue: 200, get: { NagramSettings.shared.stickerSize }, set: { NagramSettings.shared.stickerSize = $0 }, isVisible: { true }),
        ], page: 2),
        NagramGroup(tab: .media, headerKey: "Nagram.Section.Stickers", footerKey: nil, rows: [
            .toggle(titleKey: "Nagram.StickerTimestamp", get: { NagramSettings.shared.stickerTimestamp }, set: { NagramSettings.shared.stickerTimestamp = $0 }),
            .toggle(titleKey: "Nagram.Emoji.OpenFirst", get: { NagramSettings.shared.openEmojiTabFirst }, set: { NagramSettings.shared.openEmojiTabFirst = $0 }),
            .toggle(titleKey: "Nagram.Emoji.SystemFirst", get: { NagramSettings.shared.systemEmojiBeforePacks }, set: { NagramSettings.shared.systemEmojiBeforePacks = $0 }),
            .choice(titleKey: "Nagram.RecentStickerLimit", prefix: "Nagram.RecentStickerLimit", options: NagramSettings.recentStickerLimitOptions.map { String($0) }, current: { String(NagramSettings.shared.recentStickerLimitValue) }, set: { value in
                if let limit = Int32(value) {
                    NagramSettings.shared.recentStickerLimit = limit
                }
            }),
        ], page: 2),
        NagramGroup(tab: .input, headerKey: "Nagram.Section.Sending", footerKey: nil, rows: [
            .choice(titleKey: "Nagram.DefaultMessageFormat", prefix: "Nagram.DefaultMessageFormat", options: NagramDefaultMessageFormat.allCases.map { $0.rawValue }, current: { NagramSettings.shared.defaultMessageFormatValue.rawValue }, set: { NagramSettings.shared.defaultMessageFormat = $0 }),
            .toggle(titleKey: "Nagram.DisableSendAsButton", get: { NagramSettings.shared.disableSendAsButton }, set: { NagramSettings.shared.disableSendAsButton = $0 }),
            .toggle(titleKey: "Nagram.SendWithReturnKey", get: { NagramSettings.shared.sendWithReturnKey }, set: { NagramSettings.shared.sendWithReturnKey = $0 }),
            .toggle(titleKey: "Nagram.TextStyleToolbar", get: { NagramSettings.shared.showTextStyleToolbar }, set: { NagramSettings.shared.showTextStyleToolbar = $0 }),
            .toggle(titleKey: "Nagram.HideRecordingButton", get: { NagramSettings.shared.hideRecordingButton }, set: { NagramSettings.shared.hideRecordingButton = $0 }),
            .toggle(titleKey: "Nagram.HideGroupCommandButton", get: { NagramSettings.shared.hideGroupCommandButton }, set: { NagramSettings.shared.hideGroupCommandButton = $0 }),
            .toggle(titleKey: "Nagram.HidePrivateChatGiftButton", get: { NagramSettings.shared.hidePrivateChatGiftButton }, set: { NagramSettings.shared.hidePrivateChatGiftButton = $0 }),
        ]),
        NagramGroup(tab: .chat, headerKey: "Nagram.Section.Gesture", footerKey: "Nagram.Section.Gesture.Footer", rows: [
            .toggle(titleKey: "Nagram.RecentChats", get: { NagramSettings.shared.recentChatsEnabled }, set: { NagramSettings.shared.recentChatsEnabled = $0 }),
            .toggle(titleKey: "Nagram.TapMessageRowToOpenContextMenu", get: { NagramSettings.shared.tapMessageRowToOpenContextMenu }, set: { NagramSettings.shared.tapMessageRowToOpenContextMenu = $0 }),
            .choice(titleKey: "Nagram.MessageDoubleTapAction", prefix: "Nagram.MessageDoubleTapAction", options: NagramMessageDoubleTapAction.allCases.map { $0.rawValue }, current: { NagramSettings.shared.messageDoubleTapActionValue.rawValue }, set: { NagramSettings.shared.messageDoubleTapAction = $0 }),
            .choice(titleKey: "Nagram.MessageDoubleTapActionWithoutEditPermission", prefix: "Nagram.MessageDoubleTapAction", options: [NagramSettings.messageDoubleTapSameAsUnified] + NagramMessageDoubleTapAction.allCases.filter { $0 != .edit }.map { $0.rawValue }, current: { NagramSettings.shared.messageDoubleTapActionWithoutEditPermissionValue }, set: { NagramSettings.shared.messageDoubleTapActionWithoutEditPermission = $0 }),
            .toggle(titleKey: "Nagram.DisableScrollToNextChannel", get: { NagramSettings.shared.disableScrollToNextChannel }, set: { NagramSettings.shared.disableScrollToNextChannel = $0 }),
            .toggle(titleKey: "Nagram.DisableScrollToNextTopic", get: { NagramSettings.shared.disableScrollToNextTopic }, set: { NagramSettings.shared.disableScrollToNextTopic = $0 }),
        ]),
        NagramGroup(tab: .appearance, headerKey: "Nagram.Settings.Section.Badge", footerKey: nil, rows: [
            .navigation(titleKey: "Nagram.BadgeStyle", action: badgeStyleAction),
            .choice(titleKey: "Nagram.LocationIndicator", prefix: "Nagram.LocationIndicator", options: ["always", "all", "home", "chat"], current: { NagramSettings.shared.locationIndicatorModeValue.rawValue }, set: { NagramSettings.shared.locationIndicatorMode = $0 }),
            .choice(titleKey: "Nagram.ScreenshotBadge", prefix: "Nagram.LocationIndicator", options: ["always", "all", "home", "chat"], current: { NagramLocationIndicatorMode(rawValue: NagramSettings.shared.screenshotBadgeMode)?.rawValue ?? "always" }, set: { NagramSettings.shared.screenshotBadgeMode = $0 }),
            .choice(titleKey: "Nagram.ScreenshotBadgeVerticalOffset", prefix: "Nagram.ScreenshotBadgeVerticalOffset", options: ["-8", "-4", "0", "4", "8"], current: { NagramSettings.shared.screenshotBadgeVerticalOffset }, set: { NagramSettings.shared.screenshotBadgeVerticalOffset = $0 }),
        ]),
        NagramGroup(tab: .tools, headerKey: "Nagram.Settings.Section.Accounts", footerKey: nil, rows: [
            .toggle(titleKey: "Nagram.UnlimitedAccounts", get: { NagramSettings.shared.unlimitedAccountsEnabled }, set: { NagramSettings.shared.unlimitedAccountsEnabled = $0 }),
        ]),
        NagramGroup(tab: .tools, headerKey: nil, footerKey: nil, rows: [
            .navigation(titleKey: "Nagram.Settings.Backup", action: settingsBackupAction),
            .navigation(titleKey: "Nagram.ExteraPlugins", action: pluginsAction),
        ]),
        NagramGroup(tab: .showcase, headerKey: nil, footerKey: nil, rows: [
            .navigation(titleKey: "Nagram.LocalPremium", action: showcaseAction),
            .navigation(titleKey: "Nagram.Showcase.Phone", action: showcaseAction),
            .navigation(titleKey: "Nagram.Showcase.Rating", action: showcaseAction),
            .navigation(titleKey: "Nagram.Showcase.Stars", action: showcaseAction),
            .navigation(titleKey: "Nagram.Showcase.Ton", action: showcaseAction),
        ]),
        NagramGroup(tab: .media, headerKey: "Nagram.Section.Experimental", footerKey: "Nagram.MediaMetadata.Footer", rows: [
            .toggle(titleKey: "Nagram.MediaMetadata", get: { NagramSettings.shared.mediaMetadataEnabled }, set: { NagramSettings.shared.mediaMetadataEnabled = $0 }),
        ]),
        NagramGroup(tab: .media, headerKey: "Nagram.Settings.Section.Links", footerKey: "Nagram.FixLinkPreviews.Footer", rows: [
            .toggle(titleKey: "Nagram.FixLinkPreviews", get: { NagramSettings.shared.fixLinkPreviews }, set: { NagramSettings.shared.fixLinkPreviews = $0 }),
        ]),
        NagramGroup(tab: .appearance, headerKey: "Nagram.Section.Profile", footerKey: nil, rows: [
            .toggle(titleKey: "Nextgram.ModernProfileMusicCard", get: { NagramSettings.shared.modernProfileMusicCard }, set: { NagramSettings.shared.modernProfileMusicCard = $0 }),
            .toggle(titleKey: "Nagram.ShowProfileId", get: { NagramSettings.shared.showProfileId }, set: { NagramSettings.shared.showProfileId = $0 }),
            .toggle(titleKey: "Nagram.ProfileOpensMutualGroups", get: { NagramSettings.shared.profileOpensMutualGroups }, set: { NagramSettings.shared.profileOpensMutualGroups = $0 }),
            .toggle(titleKey: "Nagram.ShowDC", get: { NagramSettings.shared.showDC }, set: { NagramSettings.shared.showDC = $0 }),
            .toggle(titleKey: "Nagram.ShowRegDate", get: { NagramSettings.shared.showRegDate }, set: { NagramSettings.shared.showRegDate = $0 }),
            .navigation(titleKey: "Nagram.GroupProfileSettings", action: groupProfileSettingsAction),
            .navigation(titleKey: "Nagram.ContactOriginalName.Settings", action: contactOriginalNameAction),
            .navigation(titleKey: "Nagram.ProfileTabs", action: profileTabsAction),
            .toggle(titleKey: "Nagram.HidePhoneInSettings", get: { NagramSettings.shared.hidePhoneInSettings }, set: { NagramSettings.shared.hidePhoneInSettings = $0 }),
        ]),
        NagramGroup(tab: .network, headerKey: "Nagram.Section.Calls", footerKey: nil, rows: [
            .toggle(titleKey: "Nagram.ConfirmCalls", get: { NagramSettings.shared.confirmCalls }, set: { NagramSettings.shared.confirmCalls = $0 }),
        ]),
        NagramGroup(tab: .tools, headerKey: "Nagram.Section.Sync", footerKey: "Nagram.ICloudSync.Footer", rows: [
            .toggle(titleKey: "Nagram.ICloudSync", get: { NagramSettings.shared.iCloudSyncEnabled }, set: { NagramSettings.shared.iCloudSyncEnabled = $0 }),
        ]),
        NagramGroup(tab: .privacy, headerKey: "Nagram.Section.ContactPrivacy", footerKey: "Nagram.PrivateNewContactDefaults.Footer", rows: [
            .toggle(titleKey: "Nagram.PrivateNewContactDefaults", get: { NagramSettings.shared.privateNewContactDefaults }, set: { NagramSettings.shared.privateNewContactDefaults = $0 }),
        ]),
        NagramGroup(tab: .notifications, headerKey: "Nagram.Section.Notifications", footerKey: "Nagram.LocalNotificationFallback.Footer", rows: [
            .navigation(titleKey: "Nagram.NotificationFilter", action: notificationFilterAction),
            .choice(titleKey: "Nagram.NotificationPolicy.Pin", prefix: "Nagram.NotificationPolicy.Mode", options: NextgramNotificationMode.allCases.map(\.rawValue), current: { NextgramNotificationPolicy.mode(for: "pin").rawValue }, set: { NextgramNotificationPolicy.setMode(NextgramNotificationMode(rawValue: $0) ?? .default, for: "pin") }),
            .choice(titleKey: "Nagram.NotificationPolicy.Mention", prefix: "Nagram.NotificationPolicy.Mode", options: NextgramNotificationMode.allCases.map(\.rawValue), current: { NextgramNotificationPolicy.mode(for: "mention").rawValue }, set: { NextgramNotificationPolicy.setMode(NextgramNotificationMode(rawValue: $0) ?? .default, for: "mention") }),
            .choice(titleKey: "Nagram.NotificationPolicy.Reply", prefix: "Nagram.NotificationPolicy.Mode", options: NextgramNotificationMode.allCases.map(\.rawValue), current: { NextgramNotificationPolicy.mode(for: "reply").rawValue }, set: { NextgramNotificationPolicy.setMode(NextgramNotificationMode(rawValue: $0) ?? .default, for: "reply") }),
            .toggle(titleKey: "Nagram.LocalNotificationFallback", get: { NagramSettings.shared.localNotificationFallbackEnabled }, set: setLocalNotificationFallbackEnabled),
            .navigation(titleKey: "Nagram.NotificationDiagnostics", action: notificationDiagnosticsAction),
            .navigation(titleKey: "Nagram.MemberNotifications.Manage", action: memberNotificationsAction),
        ]),
        NagramGroup(tab: .privacy, headerKey: "Nagram.Section.Privacy", footerKey: "Nagram.DisableFiltering.Footer", rows: [
            .toggle(titleKey: "Nagram.IgnoreContentRestrictions", get: { NagramSettings.shared.ignoreContentRestrictions }, set: { NagramSettings.shared.ignoreContentRestrictions = $0 }),
            .toggleWithEnabled(titleKey: "Nagram.DisableFiltering", get: sensitiveContentEnabled, set: setSensitiveContentEnabled, enabled: sensitiveContentCanAdjust, enableInteractiveChanges: false),
            .toggle(titleKey: "Nagram.SkipSensitiveContentWarning", get: { NagramSettings.shared.autoShowMaskedContent }, set: { NagramSettings.shared.autoShowMaskedContent = $0 }),
        ]),
        NagramGroup(tab: .privacy, headerKey: "Nagram.Section.GhostMode", footerKey: "Nagram.GhostMode.Footer", rows: [
            .toggle(titleKey: "Nagram.GhostMode", get: { NagramSettings.shared.ghostModeEnabled }, set: { NagramSettings.shared.ghostModeEnabled = $0 }),
            .toggle(titleKey: "Nagram.DisableReadReceipts", get: { NagramSettings.shared.disableReadReceipts }, set: { NagramSettings.shared.disableReadReceipts = $0 }),
            .toggle(titleKey: "Nagram.DisableStoryReadReceipts", get: { NagramSettings.shared.disableStoryReadReceipts }, set: { NagramSettings.shared.disableStoryReadReceipts = $0 }),
            .toggle(titleKey: "Nagram.DisableTypingStatus", get: { NagramSettings.shared.disableTypingStatus }, set: { NagramSettings.shared.disableTypingStatus = $0 }),
            .toggle(titleKey: "Nagram.DisableOnlineStatus", get: { NagramSettings.shared.disableOnlineStatus }, set: { NagramSettings.shared.disableOnlineStatus = $0 }),
        ]),
        NagramGroup(tab: .privacy, headerKey: "Nagram.Section.Experimental", footerKey: "Nagram.MaskSensitiveMedia.Footer", rows: [
            .toggle(titleKey: "Nagram.MaskSensitiveMedia", get: { NagramSettings.shared.maskSensitiveMedia }, set: setMaskSensitiveMedia),
            .choice(titleKey: "Nagram.MaskSensitiveMedia.Backend", prefix: "Nagram.MaskSensitiveMedia.Backend", options: NagramSensitiveMediaBackend.allCases.map(\.rawValue), current: { NagramSettings.shared.sensitiveMediaBackend.rawValue }, set: { value in
                if let backend = NagramSensitiveMediaBackend(rawValue: value) {
                    NagramSettings.shared.sensitiveMediaBackend = backend
                }
            }, isVisible: { NagramSettings.shared.maskSensitiveMedia }),
            .coreMLModel,
            .coreMLCategories,
            .navigation(titleKey: "Nagram.MaskSensitiveMedia.Scope", action: sensitiveMediaScopeAction),
        ]),
        NagramGroup(tab: .privacy, headerKey: nil, footerKey: "Nagram.ForceCopy.Footer", rows: [
            .toggle(titleKey: "Nagram.ForceCopy", get: { NagramSettings.shared.forceCopyEnabled }, set: { NagramSettings.shared.forceCopyEnabled = $0 }),
        ]),
        NagramGroup(tab: .input, headerKey: "Nagram.Section.AutoInlineBot", footerKey: "Nagram.AutoInlineBot.Footer", rows: [
            .toggle(titleKey: "Nagram.AutoInlineBot.Enabled", get: { NagramSettings.shared.autoInlineBotEnabled }, set: { NagramSettings.shared.autoInlineBotEnabled = $0 }),
            .navigation(titleKey: "Nagram.InlineBotRules", action: inlineBotRulesAction),
        ]),
        NagramGroup(tab: .tools, headerKey: "Nagram.Section.SessionBackup", footerKey: "Nagram.SessionBackup.Footer", rows: [
            .navigation(titleKey: "Nagram.SessionBackup", action: sessionBackupAction),
            .toggle(titleKey: "Nagram.SessionBackup.ICloud", get: { NagramSettings.shared.sessionBackupICloudSync }, set: { NagramSettings.shared.sessionBackupICloudSync = $0 }),
        ]),
    ].filter { group in
        // 没有 iCloud KVS entitlement 的构建里同步不可用，不显示该分组。
        return group.headerKey != "Nagram.Section.Sync" || NagramSettings.isICloudSyncAvailable
    }
}

public struct NagramSettingsSearchEntry {
    public let id: String
    public let title: String
    public let alternate: [String]
    public let breadcrumbs: [String]
    public let makeController: (AccountContext) -> ViewController
}

private struct NagramSubpageSearchRows {
    let rows: [(key: String, titleKey: String)]
    let makeController: (AccountContext, String) -> ViewController
}

private func nagramSubpageSearchRows(parentTitleKey: String) -> NagramSubpageSearchRows? {
    switch parentTitleKey {
    case "Nagram.MaskSensitiveMedia.Scope":
        let keys = NagramSensitiveMediaScope.allCases.map(\.rawValue) + NagramSensitiveMediaContentType.allCases.map(\.rawValue)
        return NagramSubpageSearchRows(rows: keys.map { (key: $0, titleKey: "Nagram.MaskSensitiveMedia.Scope.\($0)") }, makeController: { context, key in
            return nagramSensitiveMediaScopeController(context: context, focusOnRow: key)
        })
    case "Nagram.ChatSwipeButtons":
        return NagramSubpageSearchRows(rows: NagramChatSwipeButton.allCases.map { (key: $0.rawValue, titleKey: "Nagram.ChatSwipeButtons.\($0.rawValue)") }, makeController: { context, key in
            return nagramChatSwipeButtonsController(context: context, focusOnRow: key)
        })
    case "Nagram.NotificationFilter":
        return NagramSubpageSearchRows(rows: NextgramNotificationFilterRule.allCases.map { (key: $0.rawValue, titleKey: $0.titleKey) }, makeController: { context, key in
            nextgramNotificationFilterController(context: context, focusOnRow: key)
        })
    case "Nagram.MessageMenu":
        return NagramSubpageSearchRows(rows: NagramSettings.shared.messageMenuItemOrder.map { (key: $0.rawValue, titleKey: "Nagram.MessageMenu.Item.\($0.rawValue)") }, makeController: { context, key in
            nagramMessageMenuSettingsController(context: context, focusOnRow: key)
        })
    case "Nagram.GroupProfileSettings":
        return NagramSubpageSearchRows(rows: NagramGroupProfileSettingItem.allCases.map { (key: $0.rawValue, titleKey: "Nagram.GroupProfileSettings.Item.\($0.rawValue)") }, makeController: { context, key in
            nagramGroupProfileSettingsController(context: context, focusOnRow: key)
        })
    case "Nagram.STTSettings":
        let keys = ["STTBaseURL", "STTEndpoint", "STTAPIKey", "STTModel", "STTLanguage", "STTPrompt", "STTTest"]
        return NagramSubpageSearchRows(rows: keys.map { (key: $0, titleKey: "Nagram.\($0)") }, makeController: { context, key in
            nagramSTTSettingsController(context: context, focusOnRow: key)
        })
    case "Nagram.TranslationLLMSettings":
        var keys = ["TranslationLLMAPIFormat", "TranslationLLMBaseURL", "TranslationLLMEndpoint", "TranslationLLMAPIKey", "TranslationLLMModel", "TranslationLLMFetchModels", "TranslationLLMTestModel", "TranslationLLMPrompt", "TranslationLLMUseContext"]
        if NagramSettings.shared.translationLLMAPIFormatValue == .openai {
            keys.append("TranslationLLMTemperature")
        }
        return NagramSubpageSearchRows(rows: keys.map { (key: $0, titleKey: "Nagram.\($0)") }, makeController: { context, key in
            nagramLLMTranslationSettingsController(context: context, focusOnRow: key)
        })
    default:
        return nil
    }
}

private func nagramSearchAlternates(titleKey: String, title: String, key: String) -> [String] {
    let locales = [nagramFallbackLocale, "zh-hans", "zh-hant", "ja"]
    var values = [key]
    for locale in locales {
        let translated = ngI18n(titleKey, locale)
        if translated != title && !values.contains(translated) {
            values.append(translated)
        }
    }
    switch titleKey {
    case "Nagram.NotificationFilter":
        values += NextgramNotificationFilterRule.allCases.flatMap { rule in locales.map { ngI18n(rule.titleKey, $0) } }
    case "Nagram.MusicPlayerModernUI":
        values += ["音乐播放器", "音樂播放器", "Music Player"]
    case "Nagram.About":
        values += ["检查更新", "檢查更新", "Check for Updates", "Update"]
        values += locales.map { ngI18n("Nagram.Update.Title", $0) }
    default:
        break
    }
    return values
}

private func nagramMatchesSearch(_ terms: [(text: String, token: String)], values: [String]) -> Bool {
    let tokens = values.map(normalizedNagramDeepLinkToken)
    return terms.allSatisfy { term in
        values.contains { $0.localizedCaseInsensitiveContains(term.text) }
            || (!term.token.isEmpty && tokens.contains { $0.contains(term.token) })
    }
}

public func nagramSettingsSearchEntries(lang: String) -> [NagramSettingsSearchEntry] {
    let groups = nagramGroups(
        hideCalls: { false },
        setHideCalls: { _ in },
        sensitiveContentConfiguration: { nil },
        setSensitiveContentEnabled: { _ in },
        latencyTestAction: {},
        setLocalNotificationFallbackEnabled: { _ in },
        notificationDiagnosticsAction: {},
        notificationFilterAction: {},
        setMaskSensitiveMedia: { _ in },
        sensitiveMediaScopeAction: {},
        chatSwipeButtonsAction: {},
        contactOriginalNameAction: {},
        profileTabsAction: {},
        bottomBarLayoutAction: {},
        fontsAction: {},
        appIconsAction: {},
        antiRecallRulesAction: {},
        exportDeletedMessagesAction: {},
        importDeletedMessagesAction: {},
        messageMenuAction: {},
        regexFiltersAction: {},
        memberNotificationsAction: {},
        inlineBotRulesAction: {},
        llmTranslationSettingsAction: {},
        summarySettingsAction: {},
        sttSettingsAction: {},
        lyricsSourcesAction: {},
        channelFeedSettingsAction: {},
        groupProfileSettingsAction: {},
        sessionBackupAction: {},
        pluginsAction: {},
        badgeStyleAction: {},
        settingsBackupAction: {},
        showcaseAction: {}
    )

    let rootTitle = "Nextgram"
    var entries = [NagramSettingsSearchEntry(id: "nagram", title: rootTitle, alternate: ["Nagram"], breadcrumbs: [], makeController: { context in
        nagramSettingsController(context: context)
    })]
    let aboutTitle = ngI18n("Nagram.About", lang)
    entries.append(NagramSettingsSearchEntry(id: "nagram/about", title: aboutTitle,
        alternate: nagramSearchAlternates(titleKey: "Nagram.About", title: aboutTitle, key: "About"),
        breadcrumbs: [rootTitle], makeController: { context in
            nagramAboutController(context: context)
        }))
    for group in groups {
        let tabTitle = ngI18n(group.tab.titleKey, lang)
        let headerTitle = group.headerKey.map { ngI18n($0, lang) }
        for row in group.rows where nagramRowIsVisible(row) {
            let titleKey = nagramRowTitleKey(row)
            let key = nagramRowDeepLinkKey(row)
            let title = ngI18n(titleKey, lang)
            let path = "\(group.tab.rawValue)?r=\(key)"
            let id = "nagram/\(group.tab.rawValue)/\(key)"
            var breadcrumbs = [rootTitle, tabTitle]
            if let headerTitle, headerTitle != title {
                breadcrumbs.append(headerTitle)
            }
            entries.append(NagramSettingsSearchEntry(id: id, title: title, alternate: nagramSearchAlternates(titleKey: titleKey, title: title, key: key) + nagramRowDeepLinkAliases(titleKey: titleKey), breadcrumbs: breadcrumbs, makeController: { context in
                nagramSettingsController(context: context, deepLinkPath: path)
            }))
            if case .navigation = row, let subpage = nagramSubpageSearchRows(parentTitleKey: titleKey) {
                for subRow in subpage.rows {
                    let subTitle = ngI18n(subRow.titleKey, lang)
                    entries.append(NagramSettingsSearchEntry(id: "\(id)/\(subRow.key)", title: subTitle, alternate: nagramSearchAlternates(titleKey: subRow.titleKey, title: subTitle, key: subRow.key), breadcrumbs: [rootTitle, tabTitle, title], makeController: { context in
                        subpage.makeController(context, subRow.key)
                    }))
                }
            }
        }
    }
    return entries
}

private final class NagramSettingsArguments {
    let rowIcon: (Int) -> UIImage?
    let openCategory: (NextgramSettingsCategory) -> Void
    let toggle: (Int, Bool) -> Void
    let disclosureAction: (Int) -> Void
    let inputUpdated: (Int, String) -> Void
    let sliderUpdated: (Int, Int32) -> Void
    let copyDeepLink: (Int) -> Void

    init(rowIcon: @escaping (Int) -> UIImage?, openCategory: @escaping (NextgramSettingsCategory) -> Void, toggle: @escaping (Int, Bool) -> Void, disclosureAction: @escaping (Int) -> Void, inputUpdated: @escaping (Int, String) -> Void, sliderUpdated: @escaping (Int, Int32) -> Void, copyDeepLink: @escaping (Int) -> Void) {
        self.rowIcon = rowIcon
        self.openCategory = openCategory
        self.toggle = toggle
        self.disclosureAction = disclosureAction
        self.inputUpdated = inputUpdated
        self.sliderUpdated = sliderUpdated
        self.copyDeepLink = copyDeepLink
    }
}

private enum NagramSettingsEntry: ItemListNodeEntry {
    case header(stableId: Int32, section: Int32, text: String)
    case toggle(stableId: Int32, section: Int32, title: String, value: Bool, enabled: Bool, enableInteractiveChanges: Bool, index: Int)
    case disclosure(stableId: Int32, section: Int32, title: String, label: String, index: Int)
    case input(stableId: Int32, section: Int32, title: String, text: String, placeholder: String, isSecret: Bool, rightAligned: Bool, index: Int)
    case slider(stableId: Int32, section: Int32, title: String?, minValue: Int32, maxValue: Int32, value: Int32, index: Int)
    case footer(stableId: Int32, section: Int32, text: String)
    case category(stableId: Int32, tab: NextgramSettingsCategory, title: String)

    var section: ItemListSectionId {
        switch self {
        case let .header(_, section, _): return section
        case let .toggle(_, section, _, _, _, _, _): return section
        case let .disclosure(_, section, _, _, _): return section
        case let .input(_, section, _, _, _, _, _, _): return section
        case let .slider(_, section, _, _, _, _, _): return section
        case let .footer(_, section, _): return section
        case let .category(_, tab, _): return tab.homeSection
        }
    }

    var stableId: Int32 {
        switch self {
        case let .header(stableId, _, _): return stableId
        case let .toggle(stableId, _, _, _, _, _, _): return stableId
        case let .disclosure(stableId, _, _, _, _): return stableId
        case let .input(stableId, _, _, _, _, _, _, _): return stableId
        case let .slider(stableId, _, _, _, _, _, _): return stableId
        case let .footer(stableId, _, _): return stableId
        case let .category(stableId, _, _): return stableId
        }
    }

    static func ==(lhs: NagramSettingsEntry, rhs: NagramSettingsEntry) -> Bool {
        switch lhs {
        case let .header(lId, lSec, lText):
            if case let .header(rId, rSec, rText) = rhs { return lId == rId && lSec == rSec && lText == rText }
            return false
        case let .toggle(lId, lSec, lTitle, lValue, lEnabled, lEnableInteractiveChanges, lIndex):
            if case let .toggle(rId, rSec, rTitle, rValue, rEnabled, rEnableInteractiveChanges, rIndex) = rhs { return lId == rId && lSec == rSec && lTitle == rTitle && lValue == rValue && lEnabled == rEnabled && lEnableInteractiveChanges == rEnableInteractiveChanges && lIndex == rIndex }
            return false
        case let .disclosure(lId, lSec, lTitle, lLabel, lIndex):
            if case let .disclosure(rId, rSec, rTitle, rLabel, rIndex) = rhs { return lId == rId && lSec == rSec && lTitle == rTitle && lLabel == rLabel && lIndex == rIndex }
            return false
        case let .input(lId, lSec, lTitle, lText, lPlaceholder, lIsSecret, lRightAligned, lIndex):
            if case let .input(rId, rSec, rTitle, rText, rPlaceholder, rIsSecret, rRightAligned, rIndex) = rhs { return lId == rId && lSec == rSec && lTitle == rTitle && lText == rText && lPlaceholder == rPlaceholder && lIsSecret == rIsSecret && lRightAligned == rRightAligned && lIndex == rIndex }
            return false
        case let .slider(lId, lSec, lTitle, lMin, lMax, lValue, lIndex):
            if case let .slider(rId, rSec, rTitle, rMin, rMax, rValue, rIndex) = rhs { return lId == rId && lSec == rSec && lTitle == rTitle && lMin == rMin && lMax == rMax && lValue == rValue && lIndex == rIndex }
            return false
        case let .footer(lId, lSec, lText):
            if case let .footer(rId, rSec, rText) = rhs { return lId == rId && lSec == rSec && lText == rText }
            return false
        case let .category(lId, lTab, lTitle):
            if case let .category(rId, rTab, rTitle) = rhs { return lId == rId && lTab == rTab && lTitle == rTitle }
            return false
        }
    }

    static func <(lhs: NagramSettingsEntry, rhs: NagramSettingsEntry) -> Bool {
        return lhs.stableId < rhs.stableId
    }

    var tag: ItemListItemTag? {
        switch self {
        case let .toggle(_, _, _, _, _, _, index):
            return NagramSettingsRowTag(index: index)
        case let .disclosure(_, _, _, _, index):
            return NagramSettingsRowTag(index: index)
        case let .input(_, _, _, _, _, _, _, index):
            return NagramSettingsRowTag(index: index)
        case let .slider(_, _, _, _, _, _, index):
            return NagramSettingsRowTag(index: index)
        default:
            return nil
        }
    }

    func item(presentationData: ItemListPresentationData, arguments: Any) -> ListViewItem {
        let arguments = arguments as! NagramSettingsArguments
        switch self {
        case let .header(_, section, text):
            return ItemListSectionHeaderItem(presentationData: presentationData, text: text, sectionId: section)
        case let .category(_, tab, title):
            return ItemListDisclosureItem(presentationData: presentationData, systemStyle: .glass, icon: tab.icon,
                title: title, label: "", additionalDetailLabel: ngI18n(tab.descriptionKey, presentationData.strings.baseLanguageCode),
                sectionId: self.section, style: .blocks, action: {
                    arguments.openCategory(tab)
                })
        case let .toggle(_, section, title, value, enabled, enableInteractiveChanges, index):
            return ItemListSwitchItem(presentationData: presentationData, systemStyle: .glass, title: title, value: value, enableInteractiveChanges: enableInteractiveChanges, enabled: enabled, sectionId: section, style: .blocks, updated: { value in
                arguments.toggle(index, value)
            }, longTapAction: {
                arguments.copyDeepLink(index)
            }, tag: self.tag)
        case let .disclosure(_, section, title, label, index):
            return ItemListDisclosureItem(presentationData: presentationData, systemStyle: .glass, icon: arguments.rowIcon(index), title: title, label: label, sectionId: section, style: .blocks, action: {
                arguments.disclosureAction(index)
            }, longTapAction: {
                arguments.copyDeepLink(index)
            }, tag: self.tag)
        case let .input(_, section, title, text, placeholder, isSecret, rightAligned, index):
            return ItemListSingleLineInputItem(presentationData: presentationData, systemStyle: .glass, title: NSAttributedString(string: title, textColor: presentationData.theme.list.itemPrimaryTextColor), text: text, placeholder: placeholder, type: isSecret ? .password : .regular(capitalization: false, autocorrection: false), alignment: rightAligned ? .right : .default, spacing: rightAligned ? 8.0 : 0.0, clearType: .onFocus, tag: self.tag, preserveTextWhileEditing: index == -1, sectionId: section, textUpdated: { updatedText in
                arguments.inputUpdated(index, updatedText)
            }, action: {
            })
        case let .slider(_, section, title, minValue, maxValue, value, index):
            let valueText: (Int32) -> String = { value in
                if ["Nagram.MusicPlayer.LyricsFontSize", "Nagram.MusicPlayer.CoverCornerRadius", "Nagram.MusicPlayer.BlurIntensity", "Nagram.MusicPlayer.TitleFontSize"].contains(where: { title == ngI18n($0, presentationData.strings.baseLanguageCode) }) {
                    return String(value)
                }
                return "\(value)%"
            }
            return NagramSliderItem(theme: presentationData.theme, minValue: minValue, maxValue: maxValue, value: value, title: title, valueText: valueText, sectionId: section, updated: { newValue in
                arguments.sliderUpdated(index, newValue)
            }, longTapAction: {
                arguments.copyDeepLink(index)
            }, tag: self.tag)
        case let .footer(_, section, text):
            return ItemListTextItem(presentationData: presentationData, text: .plain(text), sectionId: section)
        }
    }
}

public func nagramSettingsController(context: AccountContext, deepLinkPath: String? = nil) -> ViewController {
    if let request = parseNagramDeepLinkRequest(deepLinkPath) {
        let row = normalizedNagramDeepLinkToken(request.row ?? request.section ?? "")
        if row == "about" || row == "updatetitle" {
            return nagramAboutController(context: context)
        }
    }
    var currentShowCallsTab = CallListSettings.defaultSettings.showTab
    var currentNameDisplayOrder = context.sharedContext.currentPresentationData.with { $0.nameDisplayOrder }
    var currentContentSettingsConfiguration: ContentSettingsConfiguration?
    let contentSettingsConfigurationPromise = Promise<ContentSettingsConfiguration?>()
    contentSettingsConfigurationPromise.set(.single(nil)
    |> then(contentSettingsConfiguration(network: context.account.network)
    |> map(Optional.init)))

    let updateSensitiveContentDisposable = MetaDisposable()
    let deletedMessagesArchiveDisposable = MetaDisposable()
    var presentControllerImpl: ((ViewController, ViewControllerPresentationArguments?) -> Void)?
    var presentAgeVerificationImpl: ((@escaping () -> Void) -> Void)?
    var pushControllerImpl: ((ViewController) -> Void)?
    var notificationSettingsUpdated: (() -> Void)?
    let presentArchiveAlert: (String, String) -> Void = { title, text in
        let presentationData = context.sharedContext.currentPresentationData.with { $0 }
        presentControllerImpl?(textAlertController(context: context, title: title, text: text, actions: [
            TextAlertAction(type: .defaultAction, title: presentationData.strings.Common_OK, action: {})
        ]), nil)
    }
    let exportDeletedMessages: () -> Void = {
        let presentationData = context.sharedContext.currentPresentationData.with { $0 }
        let lang = presentationData.strings.baseLanguageCode
        deletedMessagesArchiveDisposable.set((nagramExportDeletedMessages(postbox: context.account.postbox, accountPeerId: context.account.peerId)
        |> deliverOnMainQueue).start(next: { result in
            guard let result else {
                presentArchiveAlert(ngI18n("Nagram.DeletedMessages.Export", lang), ngI18n("Nagram.DeletedMessages.Export.Failed", lang))
                return
            }
            guard result.messageCount > 0 else {
                presentArchiveAlert(ngI18n("Nagram.DeletedMessages.Export", lang), ngI18n("Nagram.DeletedMessages.Export.Empty", lang))
                return
            }
            let filename = "Nextgram-DeletedMessages-\(Int64(Date().timeIntervalSince1970))-\(result.messageCount).json"
            let url = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true).appendingPathComponent(filename)
            do {
                try result.data.write(to: url, options: .atomic)
                presentControllerImpl?(legacyICloudFilePicker(theme: presentationData.theme, mode: .export, url: url, documentTypes: [], completion: { _ in
                    try? FileManager.default.removeItem(at: url)
                }), nil)
            } catch {
                presentArchiveAlert(ngI18n("Nagram.DeletedMessages.Export", lang), ngI18n("Nagram.DeletedMessages.Export.Failed", lang))
            }
        }))
    }
    let importDeletedMessages: () -> Void = {
        let presentationData = context.sharedContext.currentPresentationData.with { $0 }
        let lang = presentationData.strings.baseLanguageCode
        let picker = legacyICloudFilePicker(theme: presentationData.theme, mode: .import, documentTypes: ["public.json", "public.data"], completion: { urls in
            guard let url = urls.first else {
                return
            }
            let didAccess = url.startAccessingSecurityScopedResource()
            let data = try? Data(contentsOf: url)
            if didAccess {
                url.stopAccessingSecurityScopedResource()
            }
            guard let data else {
                presentArchiveAlert(ngI18n("Nagram.DeletedMessages.Import", lang), ngI18n("Nagram.DeletedMessages.Import.Invalid", lang))
                return
            }
            deletedMessagesArchiveDisposable.set((nagramImportDeletedMessages(postbox: context.account.postbox, accountPeerId: context.account.peerId, data: data)
            |> deliverOnMainQueue).start(next: { result in
                switch result {
                case let .success(importedCount, skippedCount):
                    let message = String(format: ngI18n("Nagram.DeletedMessages.Import.Success", lang), importedCount, skippedCount)
                    presentArchiveAlert(ngI18n("Nagram.DeletedMessages.Import", lang), message)
                case .invalidArchive:
                    presentArchiveAlert(ngI18n("Nagram.DeletedMessages.Import", lang), ngI18n("Nagram.DeletedMessages.Import.Invalid", lang))
                case .wrongAccount:
                    presentArchiveAlert(ngI18n("Nagram.DeletedMessages.Import", lang), ngI18n("Nagram.DeletedMessages.Import.WrongAccount", lang))
                }
            }))
        })
        presentControllerImpl?(picker, nil)
    }
    func presentAppleSensitiveMediaWarningIfNeeded() {
        guard NagramSettings.shared.maskSensitiveMedia, NagramSettings.shared.sensitiveMediaBackend == .apple,
              #available(iOS 17.0, *),
              Bundle.main.object(forInfoDictionaryKey: "NagramSensitiveContentAnalysisEnabled") as? Bool == true,
              !nagramSensitiveMediaAnalysisAvailable else { return }

        let strings = context.sharedContext.currentPresentationData.with { $0.strings }
        let lang = strings.baseLanguageCode
        let alert = textAlertController(context: context, title: ngI18n("Nagram.MaskSensitiveMedia.EnableWarningTitle", lang), text: ngI18n("Nagram.MaskSensitiveMedia.EnableWarningText", lang), actions: [
            TextAlertAction(type: .genericAction, title: strings.Common_NotNow, action: {}),
            TextAlertAction(type: .defaultAction, title: strings.AccessDenied_Settings, action: { context.sharedContext.applicationBindings.openSettings() })
        ])
        presentControllerImpl?(alert, nil)
    }
    let groups = nagramGroups(hideCalls: {
        return !currentShowCallsTab
    }, setHideCalls: { hidden in
        var bottomBarSettings = NagramSettings.shared.bottomBarSettings
        bottomBarSettings.setVisible(.calls, visible: !hidden)
        if bottomBarSettings.searchMode == .bar && !bottomBarSettings.visibleBottomItems.isEmpty {
            bottomBarSettings.setSearchMode(.button)
        }
        NagramSettings.shared.bottomBarSettings = bottomBarSettings
        currentShowCallsTab = bottomBarSettings.isVisible(.calls)
        let _ = updateCallListSettingsInteractively(accountManager: context.sharedContext.accountManager, {
            $0.withUpdatedShowTab(currentShowCallsTab)
        }).startStandalone()
    }, sensitiveContentConfiguration: {
        return currentContentSettingsConfiguration
    }, setSensitiveContentEnabled: { value in
        let update = {
            if var settings = currentContentSettingsConfiguration {
                settings.sensitiveContentEnabled = value
                currentContentSettingsConfiguration = settings
                contentSettingsConfigurationPromise.set(.single(settings))
            }
            updateSensitiveContentDisposable.set(updateRemoteContentSettingsConfiguration(postbox: context.account.postbox, network: context.account.network, sensitiveContentEnabled: value).start())
        }
        if value {
            if requireAgeVerification(context: context) {
                presentAgeVerificationImpl?(update)
            } else {
                let presentationData = context.sharedContext.currentPresentationData.with { $0 }
                let alertController = textAlertController(context: context, title: presentationData.strings.SensitiveContent_Enable_Title, text: presentationData.strings.SensitiveContent_Enable_Text, actions: [
                    TextAlertAction(type: .genericAction, title: presentationData.strings.Common_Cancel, action: {}),
                    TextAlertAction(type: .defaultAction, title: presentationData.strings.SensitiveContent_Enable_Confirm, action: {
                        update()
                    })
                ])
                presentControllerImpl?(alertController, nil)
            }
        } else {
            update()
        }
    }, latencyTestAction: {
        pushControllerImpl?(nextgramServerTestController(context: context))
    }, setLocalNotificationFallbackEnabled: { enabled in
        guard enabled else {
            NagramSettings.shared.localNotificationFallbackEnabled = false
            return
        }
        // MARK: NEXTGRAM — Ask for notification permission before starting background location.
        context.sharedContext.applicationBindings.registerForNotifications { allowed in
            Queue.mainQueue().async {
                NagramSettings.shared.localNotificationFallbackEnabled = allowed
                notificationSettingsUpdated?()
                if !allowed {
                    let lang = context.sharedContext.currentPresentationData.with { $0 }.strings.baseLanguageCode
                    presentArchiveAlert(ngI18n("Nagram.LocalNotificationFallback", lang), ngI18n("Nagram.NotificationDiagnostics.PermissionRequired", lang))
                }
            }
        }
    }, notificationDiagnosticsAction: {
        nagramPresentNotificationDiagnostics(context: context, present: { controller in
            presentControllerImpl?(controller, nil)
        })
    }, notificationFilterAction: {
        pushControllerImpl?(nextgramNotificationFilterController(context: context))
    }, setMaskSensitiveMedia: { enabled in
        guard NagramSettings.shared.maskSensitiveMedia != enabled else { return }
        NagramSettings.shared.maskSensitiveMedia = enabled
        if enabled { presentAppleSensitiveMediaWarningIfNeeded() }
    }, sensitiveMediaScopeAction: {
        pushControllerImpl?(nagramSensitiveMediaScopeController(context: context))
    }, chatSwipeButtonsAction: {
        pushControllerImpl?(nagramChatSwipeButtonsController(context: context))
    }, contactOriginalNameAction: {
        pushControllerImpl?(nagramContactOriginalNameSettingsController(context: context))
    }, profileTabsAction: {
        pushControllerImpl?(nagramProfileTabsController(context: context))
    }, bottomBarLayoutAction: {
        pushControllerImpl?(nagramBottomBarSettingsController(context: context))
    }, fontsAction: {
        context.sharedContext.applicationBindings.presentNativeController(UINavigationController(rootViewController: NextgramFontSettingsController(context: context)))
    }, nameDisplayOrder: {
        return currentNameDisplayOrder
    }, setNameDisplayOrder: { order in
        let _ = updateContactSettingsInteractively(accountManager: context.sharedContext.accountManager, { current in
            var updated = current
            updated.nameDisplayOrder = order
            return updated
        }).startStandalone()
    }, appIconsAction: {
        pushControllerImpl?(nextgramAppIconsController(context: context))
    }, antiRecallRulesAction: {
        pushControllerImpl?(nagramAntiRecallRulesController(context: context))
    }, exportDeletedMessagesAction: {
        exportDeletedMessages()
    }, importDeletedMessagesAction: {
        importDeletedMessages()
    }, messageMenuAction: {
        pushControllerImpl?(nagramMessageMenuSettingsController(context: context))
    }, regexFiltersAction: {
        pushControllerImpl?(nagramRegexFilterSettingsController(context: context))
    }, memberNotificationsAction: {
        pushControllerImpl?(nextgramMemberNotificationsController(context: context))
    }, inlineBotRulesAction: {
        pushControllerImpl?(nagramInlineBotRulesController(context: context))
    }, llmTranslationSettingsAction: {
        pushControllerImpl?(nagramLLMTranslationSettingsController(context: context))
    }, summarySettingsAction: {
        context.sharedContext.applicationBindings.presentNativeController(UINavigationController(rootViewController: NextgramSummarySettingsController(context: context)))
    }, sttSettingsAction: {
        pushControllerImpl?(nagramSTTSettingsController(context: context))
    }, lyricsSourcesAction: {
        pushControllerImpl?(nextgramLyricsSourcesController(context: context))
    }, channelFeedSettingsAction: {
        pushControllerImpl?(nextgramChannelFeedSettingsController(context: context))
    }, groupProfileSettingsAction: {
        pushControllerImpl?(nagramGroupProfileSettingsController(context: context))
    }, sessionBackupAction: {
        pushControllerImpl?(nagramSessionBackupController(context: context))
    }, pluginsAction: {
        pushControllerImpl?(nagramExteraPluginsController(context: context))
    }, badgeStyleAction: {
        pushControllerImpl?(nextgramBadgeSettingsController(context: context))
    }, settingsBackupAction: {
        pushControllerImpl?(nextgramSettingsBackupController(context: context))
    }, showcaseAction: {
        pushControllerImpl?(nextgramShowcaseController(context: context))
    })
    let flatRows = groups.flatMap { $0.rows }
    let rowCategories = groups.flatMap { group in group.rows.map { _ in group.tab } }
    let deepLinkTarget = nagramDeepLinkTarget(deepLinkPath: deepLinkPath, groups: groups)
    let isRoot = deepLinkPath == nil
    let autoOpenNavigationAction: (() -> Void)? = deepLinkTarget.rowIndex.flatMap { rowIndex -> (() -> Void)? in
        guard flatRows.indices.contains(rowIndex), case let .navigation(_, action) = flatRows[rowIndex] else {
            return nil
        }
        return action
    }

    let category = deepLinkTarget.tab
    if !isRoot && category == .showcase {
        let focus = deepLinkTarget.rowIndex.map { nagramRowTitleKey(flatRows[$0]) }
        return nextgramShowcaseController(context: context, focus: focus)
    }
    let section = normalizedNagramDeepLinkToken(parseNagramDeepLinkRequest(deepLinkPath)?.section ?? "")
    let legacyGroupTab = section == "camera" ? 1 : (section == "stickers" ? 2 : 0)
    let initialGroupTab = deepLinkTarget.rowIndex.flatMap { index in
        var offset = 0
        return groups.first(where: { group in
            defer { offset += group.rows.count }
            return (offset ..< offset + group.rows.count).contains(index)
        })?.page
    } ?? legacyGroupTab
    let groupTabPromise = ValuePromise<Int>(initialGroupTab, ignoreRepeated: true)
    let searchPromise = ValuePromise<String>("", ignoreRepeated: true)

    // 本地刷新计数:toggle/choice 改值后 bump() 触发重建。slider 不 bump(节点自显示)。
    let updatePromise = ValuePromise<Int32>(0, ignoreRepeated: false)
    var updateValue: Int32 = 0
    let bump: () -> Void = {
        updateValue += 1
        updatePromise.set(updateValue)
    }
    notificationSettingsUpdated = bump

    let modelHealthDisposable = MetaDisposable()
    weak var settingsController: ItemListController?
    var preparingCoreMLModel = false
    func prepareCoreMLModel(from url: URL?) {
        guard !preparingCoreMLModel, NagramSettings.shared.sensitiveMediaBackend == .coreML else { return }
        preparingCoreMLModel = true
        bump()
        Task { @MainActor in
            defer {
                preparingCoreMLModel = false
                bump()
            }
            do {
                let draft: NagramCoreMLModelDraft
                if let url {
                    draft = try await NagramCoreMLModelStore.prepareModel(from: url)
                } else {
                    draft = try await NagramCoreMLModelStore.prepareCurrentModel()
                }
                guard let controller = settingsController, controller.navigationController?.topViewController === controller,
                      NagramSettings.shared.sensitiveMediaBackend == .coreML else { return }
                pushControllerImpl?(nagramCoreMLCategoriesController(context: context, draft: draft))
            } catch {
                guard let controller = settingsController, controller.navigationController?.topViewController === controller else { return }
                controller.present(nagramCoreMLModelError(context: context, error: error), in: .window(.root))
            }
        }
    }

    func pickCoreMLModel() {
        guard !preparingCoreMLModel, NagramSettings.shared.sensitiveMediaBackend == .coreML else { return }
        let presentationData = context.sharedContext.currentPresentationData.with { $0 }
        let picker = legacyICloudFilePicker(theme: presentationData.theme, documentTypes: ["public.data", "com.apple.package", "public.folder"], completion: { urls in
            if let url = urls.first { prepareCoreMLModel(from: url) }
        })
        presentControllerImpl?(picker, nil)
    }

    let aboutRowIndex = -2
    let arguments = NagramSettingsArguments(rowIcon: { index in
        guard flatRows.indices.contains(index) else { return nil }
        return NextgramSettingsIcons.icon(for: nagramRowTitleKey(flatRows[index]))
    }, openCategory: { category in
        pushControllerImpl?(nagramSettingsController(context: context, deepLinkPath: category.rawValue))
    }, toggle: { index, value in
        switch flatRows[index] {
        case let .toggle(_, _, set, _), let .toggleWithEnabled(_, _, set, _, _):
            set(value)
            bump()
        default:
            break
        }
    }, disclosureAction: { index in
        if index == aboutRowIndex {
            pushControllerImpl?(nagramAboutController(context: context))
            return
        }
        guard flatRows.indices.contains(index) else {
            return
        }
        let row = flatRows[index]
        if isRoot {
            if case let .navigation(titleKey, action) = row, titleKey == "Nagram.TelegramLatency" {
                action()
                return
            }
            var target = URLComponents()
            target.path = rowCategories[index].rawValue
            target.queryItems = [URLQueryItem(name: "r", value: nagramRowDeepLinkKey(row))]
            pushControllerImpl?(nagramSettingsController(context: context, deepLinkPath: target.string))
            return
        }
        if case let .choice(titleKey, prefix, options, _, set, _) = row {
            // 参照 InstalledStickerPacksController.openSuggestOptions:disclosure 点击弹 ActionSheet 选档。
            let presentationData = context.sharedContext.currentPresentationData.with { $0 }
            let lang = presentationData.strings.baseLanguageCode
            let actionSheet = ActionSheetController(presentationData: presentationData)
            let dismissAction: () -> Void = { [weak actionSheet] in
                actionSheet?.dismissAnimated()
            }
            var items: [ActionSheetItem] = [ActionSheetTextItem(title: ngI18n(titleKey, lang))]
            let effectiveOptions = titleKey == "Nagram.ChatListMessagePreviewStyle" && !NagramSettings.shared.chatListRowSize.allowsThreeLinePreview ? ["two"] : options
            for option in effectiveOptions {
                items.append(ActionSheetButtonItem(title: ngI18n("\(prefix).\(option)", lang), color: .accent, action: {
                    dismissAction()
                    set(option)
                    bump()
                }))
            }
            actionSheet.setItemGroups([
                ActionSheetItemGroup(items: items),
                ActionSheetItemGroup(items: [ActionSheetButtonItem(title: presentationData.strings.Common_Cancel, action: { dismissAction() })])
            ])
            if titleKey == "Nagram.MaskSensitiveMedia.Backend", NagramSettings.shared.sensitiveMediaBackend != .apple {
                actionSheet.dismissed = { _ in
                    DispatchQueue.main.async { presentAppleSensitiveMediaWarningIfNeeded() }
                }
            }
            presentControllerImpl?(actionSheet, ViewControllerPresentationArguments(presentationAnimation: .modalSheet))
        } else if case .coreMLModel = row {
            pickCoreMLModel()
        } else if case .coreMLCategories = row {
            prepareCoreMLModel(from: nil)
        } else if case let .startupFolder(titleKey) = row {
            let presentationData = context.sharedContext.currentPresentationData.with { $0 }
            let lang = presentationData.strings.baseLanguageCode
            let accountPeerId = context.account.peerId.toInt64()
            let _ = (context.engine.peers.updatedChatListFilters()
            |> take(1)
            |> deliverOnMainQueue).startStandalone(next: { filters in
                let actionSheet = ActionSheetController(presentationData: presentationData)
                let dismissAction: () -> Void = { [weak actionSheet] in
                    actionSheet?.dismissAnimated()
                }
                let setMode: (NagramChatListStartupFolderMode, Int32?) -> Void = { mode, folderId in
                    NagramSettings.shared.chatListStartupFolderMode = mode.rawValue
                    if let folderId {
                        NagramSettings.shared.setChatListStartupSpecificFolderId(folderId, accountPeerId: accountPeerId)
                    }
                    bump()
                }
                var modeItems: [ActionSheetItem] = [
                    ActionSheetTextItem(title: ngI18n(titleKey, lang)),
                    ActionSheetButtonItem(title: ngI18n("Nagram.ChatListStartupFolder.telegram", lang), color: .accent, action: {
                        dismissAction()
                        setMode(.telegramDefault, nil)
                    }),
                    ActionSheetButtonItem(title: ngI18n("Nagram.ChatListStartupFolder.last", lang), color: .accent, action: {
                        dismissAction()
                        setMode(.last, nil)
                    })
                ]
                var folderItems: [ActionSheetItem] = [
                    ActionSheetButtonItem(title: presentationData.strings.ChatList_Tabs_AllChats, color: .accent, action: {
                        dismissAction()
                        setMode(.specific, NagramSettings.chatListAllChatsFolderId)
                    })
                ]
                for filter in filters {
                    if case let .filter(id, title, _, _) = filter {
                        folderItems.append(ActionSheetButtonItem(title: title.text, color: .accent, action: {
                            dismissAction()
                            setMode(.specific, id)
                        }))
                    }
                }
                modeItems.append(ActionSheetTextItem(title: ngI18n("Nagram.ChatListStartupFolder.specific", lang)))
                actionSheet.setItemGroups([
                    ActionSheetItemGroup(items: modeItems),
                    ActionSheetItemGroup(items: folderItems),
                    ActionSheetItemGroup(items: [ActionSheetButtonItem(title: presentationData.strings.Common_Cancel, action: { dismissAction() })])
                ])
                presentControllerImpl?(actionSheet, ViewControllerPresentationArguments(presentationAnimation: .modalSheet))
            })
        } else if case let .navigation(titleKey, action) = row {
            if titleKey == "Nagram.MusicPlayer.Reset" {
                let strings = context.sharedContext.currentPresentationData.with { $0.strings }
                let title = ngI18n(titleKey, strings.baseLanguageCode)
                presentControllerImpl?(textAlertController(context: context, title: title, text: "", actions: [
                    TextAlertAction(type: .genericAction, title: strings.Common_Cancel, action: {}),
                    TextAlertAction(type: .defaultAction, title: title, action: {
                        NagramSettings.shared.resetMusicPlayerSettings()
                        bump()
                    })
                ]), nil)
            } else {
                action()
            }
        }
    }, inputUpdated: { index, value in
        if index == -1 {
            // Apply list changes after UIKit finishes updating the search field.
            Queue.mainQueue().justDispatch {
                searchPromise.set(value)
            }
            return
        }
        guard flatRows.indices.contains(index) else {
            return
        }
        if case let .input(_, _, _, set, _, _) = flatRows[index] {
            set(value)
        }
    }, sliderUpdated: { index, value in
        // 只写值,不 bump:滑杆节点拖动时自更新中央「X%」,无需重建列表 → 避开重入崩溃。
        if case let .slider(_, _, _, _, set, _) = flatRows[index] {
            set(value)
        }
    }, copyDeepLink: { index in
        guard flatRows.indices.contains(index) else {
            return
        }
        let presentationData = context.sharedContext.currentPresentationData.with { $0 }
        UIPasteboard.general.string = nagramSettingsDeepLink(tab: rowCategories[index], row: flatRows[index])
        HapticFeedback().tap()
        presentControllerImpl?(UndoOverlayController(presentationData: presentationData, content: .linkCopied(title: nil, text: presentationData.strings.Conversation_LinkCopied), elevatedLayout: false, animateInAsReplacement: false, action: { _ in
            return false
        }), nil)
    })

    let signal = combineLatest(queue: .mainQueue(),
        context.sharedContext.presentationData,
        combineLatest(groupTabPromise.get(), searchPromise.get()),
        combineLatest(updatePromise.get(), nagramSettingsRestoredSignal(), nagramCoreMLModelChanges(), nagramChatListRowLayoutSignal()),
        contentSettingsConfigurationPromise.get(),
        context.sharedContext.accountManager.sharedData(keys: [ApplicationSpecificSharedDataKeys.callListSettings])
        |> map { sharedData -> Bool in
            return sharedData.entries[ApplicationSpecificSharedDataKeys.callListSettings]?.get(CallListSettings.self)?.showTab ?? CallListSettings.defaultSettings.showTab
        }
    )
    |> deliverOnMainQueue
    |> map { presentationData, selection, _, contentSettingsConfiguration, showCallsTab -> (ItemListControllerState, (ItemListNodeState, Any)) in
        let groupTab = selection.0
        let searchQuery = selection.1.trimmingCharacters(in: .whitespacesAndNewlines)
        currentShowCallsTab = showCallsTab
        currentNameDisplayOrder = presentationData.nameDisplayOrder
        currentContentSettingsConfiguration = contentSettingsConfiguration
        let lang = presentationData.strings.baseLanguageCode

        var entries: [NagramSettingsEntry] = []
        var initialScrollToItem: ListViewScrollToItem?
        var stableId: Int32 = 0
        var globalRowIndex = 0
        let appendRow: (NagramRow, Int, Int32, Int32) -> Void = { row, rowIndex, rowStableId, sectionId in
            switch row {
            case let .toggle(titleKey, get, _, isVisible):
                guard isVisible() else { return }
                entries.append(.toggle(stableId: rowStableId, section: sectionId, title: ngI18n(titleKey, lang), value: get(), enabled: true, enableInteractiveChanges: true, index: rowIndex))
            case let .toggleWithEnabled(titleKey, get, _, enabled, enableInteractiveChanges):
                entries.append(.toggle(stableId: rowStableId, section: sectionId, title: ngI18n(titleKey, lang), value: get(), enabled: enabled(), enableInteractiveChanges: enableInteractiveChanges, index: rowIndex))
            case let .choice(titleKey, prefix, _, current, _, isVisible):
                guard isVisible() else { return }
                let currentValue = current()
                entries.append(.disclosure(stableId: rowStableId, section: sectionId, title: ngI18n(titleKey, lang), label: ngI18n("\(prefix).\(currentValue)", lang), index: rowIndex))
            case let .input(titleKey, placeholderKey, get, _, isSecret, isVisible):
                if isVisible() {
                    entries.append(.input(stableId: rowStableId, section: sectionId, title: ngI18n(titleKey, lang), text: get(), placeholder: ngI18n(placeholderKey, lang), isSecret: isSecret, rightAligned: true, index: rowIndex))
                }
            case let .startupFolder(titleKey):
                entries.append(.disclosure(stableId: rowStableId, section: sectionId, title: ngI18n(titleKey, lang), label: nagramChatListStartupFolderLabel(accountPeerId: context.account.peerId.toInt64(), strings: presentationData.strings, lang: lang), index: rowIndex))
            case let .slider(titleKey, minValue, maxValue, get, _, isVisible):
                if isVisible() {
                    entries.append(.slider(stableId: rowStableId, section: sectionId, title: titleKey.map { ngI18n($0, lang) }, minValue: minValue, maxValue: maxValue, value: get(), index: rowIndex))
                }
            case let .navigation(titleKey, _):
                entries.append(.disclosure(stableId: rowStableId, section: sectionId, title: ngI18n(titleKey, lang), label: "", index: rowIndex))
            case .coreMLModel:
                guard nagramRowIsVisible(row) else { return }
                let label: String
                if preparingCoreMLModel {
                    label = ngI18n("Nagram.MaskSensitiveMedia.Model.Importing", lang)
                } else if let name = NagramCoreMLModelStore.importedModelName {
                    label = name
                } else {
                    label = nagramCoreMLSensitiveMediaModelAvailable ? ngI18n("Nagram.MaskSensitiveMedia.Model.BuiltIn", lang) : ""
                }
                entries.append(.disclosure(stableId: rowStableId, section: sectionId, title: ngI18n(nagramRowTitleKey(row), lang), label: label, index: rowIndex))
            case .coreMLCategories:
                guard nagramRowIsVisible(row) else { return }
                entries.append(.disclosure(stableId: rowStableId, section: sectionId, title: ngI18n(nagramRowTitleKey(row), lang), label: "", index: rowIndex))
            }
        }

        if isRoot {
            entries.append(.input(stableId: -100, section: 0, title: "", text: selection.1, placeholder: ngI18n("Nagram.Settings.Search", lang), isSecret: false, rightAligned: false, index: -1))
            if searchQuery.isEmpty {
                for (index, tab) in NextgramSettingsCategory.allCases.enumerated() {
                    entries.append(.category(stableId: -20 + Int32(index), tab: tab, title: ngI18n(tab.titleKey, lang)))
                }
            }
        }

        let searchTerms = searchQuery.split(whereSeparator: \.isWhitespace).map { (String($0), normalizedNagramDeepLinkToken(String($0))) }
        let isSearching = isRoot && !searchTerms.isEmpty
        for (groupIndex, group) in groups.enumerated() {
            let sectionId = Int32(groupIndex + (isRoot ? 5 : 0))
            let showsGroup = !isRoot && group.tab == category && group.page == groupTab
            let headerStableId = stableId
            stableId += 1
            let tabTitle = ngI18n(group.tab.titleKey, lang)
            let groupTitle = group.headerKey.map { ngI18n($0, lang) } ?? tabTitle
            var groupSearchValues = [tabTitle, groupTitle]
            if isSearching {
                groupSearchValues += nagramSearchAlternates(titleKey: group.tab.titleKey, title: tabTitle, key: group.tab.rawValue)
                if let headerKey = group.headerKey {
                    groupSearchValues += nagramSearchAlternates(titleKey: headerKey, title: groupTitle, key: headerKey)
                }
            }
            let groupMatchesSearch = isSearching && nagramMatchesSearch(searchTerms, values: groupSearchValues)
            var didAppendSearchHeader = false
            if showsGroup, let headerKey = group.headerKey {
                entries.append(.header(stableId: headerStableId, section: sectionId, text: ngI18n(headerKey, lang)))
            }

            for row in group.rows {
                let rowStableId = stableId
                stableId += 1
                let rowIndex = globalRowIndex
                globalRowIndex += 1
                guard nagramRowIsVisible(row) else { continue }
                let titleKey = nagramRowTitleKey(row)
                let title = titleKey.isEmpty ? groupTitle : ngI18n(titleKey, lang)
                let shouldAppend = showsGroup || (isSearching && (groupMatchesSearch || nagramMatchesSearch(searchTerms,
                    values: groupSearchValues + [title] + nagramSearchAlternates(titleKey: titleKey, title: title, key: nagramRowDeepLinkKey(row))
                        + nagramRowDeepLinkAliases(titleKey: titleKey))))
                if shouldAppend {
                    if isRoot && !didAppendSearchHeader {
                        let searchHeader = group.headerKey == nil ? tabTitle : "\(tabTitle) → \(groupTitle)"
                        entries.append(.header(stableId: headerStableId, section: sectionId, text: searchHeader))
                        didAppendSearchHeader = true
                    }
                    if groupTab == initialGroupTab && !isRoot && deepLinkTarget.rowIndex == rowIndex {
                        let isPlayerAppearance = titleKey == "Nagram.MusicPlayer.CoverLayout"
                        initialScrollToItem = ListViewScrollToItem(index: isPlayerAppearance ? entries.count - 1 : entries.count,
                            position: isPlayerAppearance ? .top(0.0) : .visible, animated: false, curve: .Default(duration: nil), directionHint: .Down)
                    }
                    if isRoot {
                        entries.append(.disclosure(stableId: rowStableId, section: sectionId, title: title, label: "", index: rowIndex))
                    } else {
                        appendRow(row, rowIndex, rowStableId, sectionId)
                    }
                }
            }

            let footerStableId = stableId
            stableId += 1
            if showsGroup, let footerKey = group.footerKey {
                var footerText = ngI18n(footerKey, lang)
                if footerKey == "Nagram.MaskSensitiveMedia.Footer" {
                    footerText = ngI18n(nagramSensitiveMediaFooterKey(), lang)
                    if NagramSettings.shared.maskSensitiveMedia, NagramSettings.shared.sensitiveMediaBackend == .coreML {
                        footerText += "\n" + ngI18n("Nagram.MaskSensitiveMedia.Model.Requirements", lang)
                    }
                }
                entries.append(.footer(stableId: footerStableId, section: sectionId, text: footerText))
            }
        }

        if isRoot {
            let about = ngI18n("Nagram.About", lang)
            if nagramMatchesSearch(searchTerms, values: [about] + nagramSearchAlternates(titleKey: "Nagram.About", title: about, key: "About")) {
                let version = Bundle.main.object(forInfoDictionaryKey: "NextgramVersion") as? String
                    ?? Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String
                    ?? ""
                entries.append(.disclosure(stableId: Int32.max - 1, section: searchQuery.isEmpty ? 5 : Int32(groups.count + 5),
                    title: about, label: version, index: aboutRowIndex))
            }
        }

        let emptyStateItem = isSearching && entries.count == 1
            ? ItemListTextEmptyStateItem(text: ngI18n("Nagram.Settings.Search.Empty", lang))
            : nil
        let title = isRoot ? ngI18n("Nagram.Settings.Title", lang) : ngI18n(deepLinkTarget.tab.titleKey, lang)
        let groupTabTitles = category.groupTabs.map { ngI18n($0, lang) }
        let titleStyle: ItemListControllerTitle = isRoot || groupTabTitles.isEmpty ? .text(title) : .textWithTabs(title, groupTabTitles, groupTab)
        let controllerState = ItemListControllerState(presentationData: ItemListPresentationData(presentationData), title: titleStyle, leftNavigationButton: nil, rightNavigationButton: nil, backNavigationButton: ItemListBackButton(title: presentationData.strings.Common_Back))
        let ensureVisibleItemTag = isRoot || groupTab != initialGroupTab ? nil : deepLinkTarget.rowIndex.map { NagramSettingsRowTag(index: $0) }
        let listState = ItemListNodeState(presentationData: ItemListPresentationData(presentationData), entries: entries, style: .blocks, ensureVisibleItemTag: ensureVisibleItemTag, emptyStateItem: emptyStateItem, initialScrollToItem: initialScrollToItem, animateChanges: false)

        return (controllerState, (listState, arguments))
    }
    |> afterDisposed {
        updateSensitiveContentDisposable.dispose()
        deletedMessagesArchiveDisposable.dispose()
        modelHealthDisposable.dispose()
    }

    let controller: ItemListController
    if isRoot {
        controller = NagramSettingsItemListController(context: context, state: signal)
    } else {
        controller = ItemListController(context: context, state: signal)
    }
    controller.navigationPresentation = .default
    controller.titleControlValueChanged = { groupTabPromise.set($0) }
    if !isRoot && category == .privacy {
        controller.didAppear = { _ in
            let shouldCheck = combineLatest(queue: .mainQueue(),
                context.sharedContext.applicationBindings.applicationInForeground |> distinctUntilChanged,
                nagramMaskSensitiveMediaSignal(),
                nagramSensitiveMediaBackendSignal()
            )
            |> map { foreground, enabled, backend in
                return foreground && enabled && backend == .coreML
            }
            |> distinctUntilChanged
            modelHealthDisposable.set(shouldCheck.start(next: { active in
                if active { nagramRefreshCoreMLModelHealth() }
            }))
        }
        controller.didDisappear = { _ in modelHealthDisposable.set(nil) }
    }
    settingsController = controller
    if let autoOpenNavigationAction {
        var didAutoOpenNavigation = false
        controller.afterLayout {
            guard !didAutoOpenNavigation else {
                return
            }
            didAutoOpenNavigation = true
            Queue.mainQueue().after(0.15, {
                autoOpenNavigationAction()
            })
        }
    } else if let rowIndex = deepLinkTarget.rowIndex {
        let targetTag = NagramSettingsRowTag(index: rowIndex)
        controller.afterLayout { [weak controller] in
            guard let controller else {
                return
            }
            var didHighlight = false
            for delay in [0.35, 0.75, 1.15] {
                Queue.mainQueue().after(delay, { [weak controller] in
                    guard !didHighlight, let itemNode = controller?.itemNode(forTag: targetTag) as? ItemListItemNode else {
                        return
                    }
                    didHighlight = true
                    itemNode.displayHighlight()
                })
            }
        }
    }
    presentControllerImpl = { [weak controller] c, presentationArguments in
        controller?.present(c, in: .window(.root), with: presentationArguments)
    }
    presentAgeVerificationImpl = { [weak controller] update in
        guard let controller else {
            return
        }
        presentAgeVerification(context: context, parentController: controller, completion: {
            update()
        })
    }
    pushControllerImpl = { [weak controller] c in
        (controller?.navigationController as? NavigationController)?.pushViewController(c, animated: true)
    }
    return controller
}
