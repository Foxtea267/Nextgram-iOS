import AccountContext
import Display
import ItemListUI
import NagramSettings
import NagramSettingsSignal
import NagramStrings
import SwiftSignalKit
import TelegramCore
import TelegramPresentationData
import UIKit

enum NextgramNotificationFilterRule: String, CaseIterable {
    case replies = "Replies"
    case mentions = "Mentions"
    case contacts = "Contacts"
    case chats = "Chats"
    case keywords = "Keywords"

    var titleKey: String { "Nagram.NotificationFilter.\(self.rawValue)" }

    var setting: WritableKeyPath<NextgramNotificationFilter, Bool> {
        switch self {
        case .replies: return \.replies
        case .mentions: return \.mentions
        case .contacts: return \.contacts
        case .chats: return \.customChats
        case .keywords: return \.customKeywords
        }
    }
}

private struct FilterEntry: ItemListNodeEntry {
    enum Id: Hashable {
        case enabled, hint, chooseChats, addKeyword
        case rule(NextgramNotificationFilterRule)
        case keyword(String)
    }

    let stableId: Id
    let index: Int
    let section: ItemListSectionId
    let title: String
    var checked = false
    var label = ""

    static func < (lhs: Self, rhs: Self) -> Bool { lhs.index < rhs.index }

    var tag: ItemListItemTag? {
        guard case let .rule(rule) = self.stableId else { return nil }
        return NagramSettingsFocusTag(rule.rawValue)
    }

    func item(presentationData: ItemListPresentationData, arguments: Any) -> ListViewItem {
        let activate = arguments as! (Id, Bool) -> Void
        switch self.stableId {
        case .enabled:
            return ItemListSwitchItem(presentationData: presentationData, systemStyle: .glass, title: self.title,
                value: self.checked, sectionId: self.section, style: .blocks, updated: { activate(self.stableId, $0) })
        case .hint:
            return ItemListTextItem(presentationData: presentationData, text: .plain(self.title), sectionId: self.section)
        case .rule:
            return ItemListCheckboxItem(presentationData: presentationData, systemStyle: .glass, title: self.title,
                style: .left, checked: self.checked, zeroSeparatorInsets: false, sectionId: self.section,
                action: { activate(self.stableId, !self.checked) }, tag: self.tag)
        case .chooseChats, .addKeyword, .keyword:
            return ItemListDisclosureItem(presentationData: presentationData, systemStyle: .glass, title: self.title,
                label: self.label, sectionId: self.section, style: .blocks, action: { activate(self.stableId, false) })
        }
    }
}

private func editNotificationKeyword(context: AccountContext, keyword: String?, accountId: Int64) {
    let strings = context.sharedContext.currentPresentationData.with { $0.strings }
    let language = strings.baseLanguageCode
    let title = ngI18n(keyword == nil ? "Nagram.NotificationFilter.AddKeyword" : "Nagram.NotificationFilter.EditKeyword", language)
    let editor = UIAlertController(title: title, message: nil, preferredStyle: .alert)
    editor.addTextField { field in
        field.placeholder = ngI18n("Nagram.NotificationFilter.KeywordPlaceholder", language)
        field.text = keyword
        field.autocapitalizationType = .none
        field.autocorrectionType = .no
    }
    editor.addAction(UIAlertAction(title: strings.Common_Cancel, style: .cancel))
    if let keyword {
        editor.addAction(UIAlertAction(title: strings.Common_Delete, style: .destructive) { _ in
            NextgramNotificationFilter.update(accountId: accountId) { $0.keywords.removeAll { $0 == keyword } }
        })
    }
    editor.addAction(UIAlertAction(title: strings.Common_Done, style: .default) { [weak editor] _ in
        guard let value = editor?.textFields?.first?.text?.trimmingCharacters(in: .whitespacesAndNewlines), !value.isEmpty else { return }
        NextgramNotificationFilter.update(accountId: accountId) { filter in
            if let keyword, let index = filter.keywords.firstIndex(of: keyword) {
                filter.keywords[index] = value
            } else {
                filter.keywords.append(value)
            }
        }
    })
    context.sharedContext.applicationBindings.presentNativeController(editor)
}

func nextgramNotificationFilterController(context: AccountContext, focusOnRow: String? = nil) -> ViewController {
    let accountId = context.account.peerId.toInt64()
    var chooseChats: (() -> Void)?
    let activate: (FilterEntry.Id, Bool) -> Void = { id, checked in
        switch id {
        case .enabled:
            NextgramNotificationFilter.update(accountId: accountId) { $0.isEnabled = checked }
        case let .rule(rule):
            NextgramNotificationFilter.update(accountId: accountId) { $0[keyPath: rule.setting] = checked }
        case .chooseChats:
            chooseChats?()
        case .addKeyword:
            editNotificationKeyword(context: context, keyword: nil, accountId: accountId)
        case let .keyword(keyword):
            editNotificationKeyword(context: context, keyword: keyword, accountId: accountId)
        case .hint:
            break
        }
    }
    let changes = nagramStringSignal(NextgramNotificationFilter.key(accountId: accountId), defaultValue: "")
    let state = combineLatest(queue: .mainQueue(), context.sharedContext.presentationData, changes)
    |> map { data, _ -> (ItemListControllerState, (ItemListNodeState, Any)) in
        let filter = NextgramNotificationFilter.load(accountId: accountId)
        let presentation = ItemListPresentationData(data)
        let language = data.strings.baseLanguageCode
        let title = ngI18n("Nagram.NotificationFilter", language)
        var entries: [FilterEntry] = [
            FilterEntry(stableId: .enabled, index: 0, section: 0, title: title, checked: filter.isEnabled),
            FilterEntry(stableId: .hint, index: 1, section: 0, title: ngI18n("Nagram.NotificationFilter.Hint", language))
        ]
        for rule in NextgramNotificationFilterRule.allCases {
            entries.append(FilterEntry(stableId: .rule(rule), index: entries.count, section: 1,
                title: ngI18n(rule.titleKey, language), checked: filter[keyPath: rule.setting]))
        }
        if filter.customChats {
            entries.append(FilterEntry(stableId: .chooseChats, index: entries.count, section: 2,
                title: ngI18n("Nagram.NotificationFilter.ChooseChats", language), label: String(filter.chatIds.count)))
        }
        if filter.customKeywords {
            entries.append(FilterEntry(stableId: .addKeyword, index: entries.count, section: 3,
                title: ngI18n("Nagram.NotificationFilter.AddKeyword", language)))
            for keyword in filter.keywords {
                entries.append(FilterEntry(stableId: .keyword(keyword), index: entries.count, section: 3, title: keyword))
            }
        }
        return (ItemListControllerState(presentationData: presentation, title: .text(title), leftNavigationButton: nil,
            rightNavigationButton: nil, backNavigationButton: ItemListBackButton(title: data.strings.Common_Back)),
            (ItemListNodeState(presentationData: presentation, entries: entries, style: .blocks,
                initialScrollToItem: nagramFocusScrollToItem(entries: entries, focusOnRow: focusOnRow), animateChanges: false), activate))
    }
    let selectionDisposable = MetaDisposable()
    let controller = ItemListController(context: context, state: state |> afterDisposed { selectionDisposable.dispose() })
    chooseChats = { [weak controller] in
        let strings = context.sharedContext.currentPresentationData.with { $0.strings }
        let selected = NextgramNotificationFilter.load(accountId: accountId).chatIds
        let picker = context.sharedContext.makeContactMultiselectionController(ContactMultiselectionControllerParams(
            context: context, mode: .chatSelection(.init(title: ngI18n("Nagram.NotificationFilter.ChooseChats", strings.baseLanguageCode),
                searchPlaceholder: strings.Common_Search, selectedChats: Set(selected.map { EnginePeer.Id($0) }),
                additionalCategories: nil, chatListFilters: nil)), alwaysEnabled: true))
        picker.navigationPresentation = .modal
        selectionDisposable.set((picker.result |> take(1) |> deliverOnMainQueue).start(next: { [weak picker] result in
            guard case let .result(selectedPeers, _) = result else { return }
            let chatIds = selectedPeers.compactMap { peer -> Int64? in
                guard case let .peer(id) = peer else { return nil }
                return id.toInt64()
            }
            NextgramNotificationFilter.update(accountId: accountId) { $0.chatIds = Set(chatIds) }
            picker?.dismiss()
        }))
        controller?.push(picker)
    }
    nagramHighlightFocusedRow(controller: controller, focusOnRow: focusOnRow)
    return controller
}
