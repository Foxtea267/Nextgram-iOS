import AccountContext
import AsyncDisplayKit
import Display
import EmojiTextAttachmentView
import NagramSettings
import NagramStrings
import PhotoResources
import SwiftSignalKit
import TelegramCore
import TelegramPresentationData
import UIKit

final class NextgramProfileMusicItem: PeerInfoScreenItem {
    let id: AnyHashable = "nextgram.profileMusic"
    let peer: EnginePeer
    let file: TelegramMediaFile
    let openMusic: () -> Void

    init(peer: EnginePeer, file: TelegramMediaFile, openMusic: @escaping () -> Void) {
        self.peer = peer
        self.file = file
        self.openMusic = openMusic
    }

    func node() -> PeerInfoScreenItemNode {
        return NextgramProfileMusicItemNode()
    }
}

private final class NextgramProfileMusicItemNode: PeerInfoScreenItemNode {
    private let card = NextgramProfileMusicCard()
    private let artwork = MetaDisposable()
    private let pattern = MetaDisposable()
    private var previousItem: NextgramProfileMusicItem?
    private var patternId: Int64?

    override func didLoad() {
        super.didLoad()
        self.view.addSubview(self.card)
    }

    deinit {
        self.artwork.dispose()
        self.pattern.dispose()
    }

    override func update(context: AccountContext, width: CGFloat, safeInsets: UIEdgeInsets, presentationData: PresentationData, item: PeerInfoScreenItem, topItem: PeerInfoScreenItem?, bottomItem: PeerInfoScreenItem?, hasCorners: Bool, transition: ContainedViewLayoutTransition) -> CGFloat {
        guard let item = item as? NextgramProfileMusicItem else { return 0 }
        let previous = self.previousItem
        self.previousItem = item
        let strings = presentationData.strings
        var title = item.file.fileName
        var artist: String?
        for case let .Audio(_, _, name, performer, _) in item.file.attributes {
            if let name, !name.isEmpty { title = name }
            artist = performer
            break
        }
        let theme = presentationData.theme.list
        self.card.update(title: title.flatMap { $0.isEmpty ? nil : $0 } ?? strings.MediaPlayer_UnknownTrack, artist: artist.flatMap { $0.isEmpty ? nil : $0 } ?? strings.MediaPlayer_UnknownArtist, surface: theme.itemBlocksBackgroundColor, foreground: theme.itemPrimaryTextColor)
        self.card.openMusic = item.openMusic
        self.card.originalStyleTitle = ngI18n("Nextgram.UseOriginalProfileMusicStrip", strings.baseLanguageCode)
        self.card.useOriginalStyle = { NagramSettings.shared.modernProfileMusicCard = false }

        if previous?.file !== item.file || previous?.peer.id != item.peer.id {
            let sameTrack = previous?.file.fileId == item.file.fileId && previous?.peer.id == item.peer.id
            if !sameTrack {
                self.card.setArtwork(nil, baseColor: nil)
            }
            let reference: FileMediaReference = PeerReference(item.peer._asPeer()).map { .savedMusic(peer: $0, media: item.file) } ?? .standalone(media: item.file)
            self.artwork.set((nextgramPlayerArtwork(engine: context.engine, fileReference: reference, albumArt: nil, thumbnail: true)
            |> deliverOnMainQueue).start(next: { [weak self] image in
                guard let self, let image else { return }
                self.card.setArtwork(image, baseColor: averageColor(from: image))
            }))
        }

        let patternId = item.peer.profileBackgroundEmojiId.flatMap { $0 == 0 ? nil : $0 } ?? 5271627010681108586
        if self.patternId != patternId {
            self.patternId = patternId
            self.card.setPattern(nil)
            let size = CGSize(width: 32, height: 32)
            let image = context.engine.stickers.resolveInlineStickers(fileIds: [patternId])
            |> mapToSignal { files -> Signal<UIImage?, NoError> in
                guard let file = files[patternId] else { return .single(nil) }
                return Signal { subscriber in
                    let fetch = animationCacheFetchFile(context: context, userLocation: .other, userContentType: .sticker, resource: .media(media: .standalone(media: file), resource: file.resource), type: AnimationCacheAnimationType(file: file), keyframeOnly: true, customColor: .white)
                    return context.animationRenderer.loadFirstFrameAsImage(cache: context.animationCache, itemId: file.resource.id.stringRepresentation, size: size, fetch: fetch, completion: { image in
                        if let image {
                            subscriber.putNext(UIImage(cgImage: image))
                            subscriber.putCompletion()
                        }
                    })
                }
            }
            self.pattern.set((image |> deliverOnMainQueue).start(next: { [weak self] image in
                self?.card.setPattern(image)
            }))
        }

        let size = CGSize(width: width, height: NextgramProfileMusicCard.height)
        // Bounds and center stay valid during the card's press transform.
        self.card.bounds = CGRect(origin: .zero, size: size)
        self.card.center = CGPoint(x: width / 2, y: size.height / 2)
        return size.height
    }
}
