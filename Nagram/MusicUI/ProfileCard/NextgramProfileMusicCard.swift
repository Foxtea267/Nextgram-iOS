import UIKit

final class NextgramProfileMusicCard: UIButton {
    static let height: CGFloat = 92
    private static let note = UIImage(systemName: "music.note")
    // Distances from the trailing edge and vertical center. The outer notes intentionally bleed off the card.
    private static let pattern: [(CGFloat, CGFloat, CGFloat, CGFloat)] = [
        (5.5, -20, 20, 0.35), (5.5, 20, 20, 0.35),
        (36, -42, 22, 0.375), (36, 0, 25, 0.425), (36, 42, 22, 0.375),
        (70, -22, 23, 0.35), (70, 22, 23, 0.35),
        (99, -46, 21, 0.275), (99, 0, 22, 0.325), (99, 46, 21, 0.275),
        (128, -23, 20, 0.225), (128, 23, 20, 0.225)
    ]

    private let cover = UIImageView()
    private let placeholder = UIImageView(image: NextgramProfileMusicCard.note)
    private let track = UILabel()
    private let performer = UILabel()
    private var surface = UIColor.secondarySystemBackground
    private var foreground = UIColor.label
    private var gradient: CGGradient?
    private var patternTint = UIColor.label
    private var patternImage: UIImage?
    var openMusic: (() -> Void)?
    var useOriginalStyle: (() -> Void)?
    var originalStyleTitle = "" {
        didSet {
            guard self.originalStyleTitle != oldValue else { return }
            self.menu = UIMenu(children: [UIAction(title: self.originalStyleTitle) { [weak self] _ in self?.useOriginalStyle?() }])
        }
    }

    override init(frame: CGRect) {
        super.init(frame: frame)
        self.isOpaque = false
        self.layer.cornerRadius = 20
        self.layer.cornerCurve = .continuous
        self.clipsToBounds = true
        self.contentMode = .redraw
        self.cover.contentMode = .scaleAspectFill
        self.cover.layer.cornerRadius = 8
        self.cover.clipsToBounds = true
        self.placeholder.contentMode = .scaleAspectFit
        self.track.font = .systemFont(ofSize: 16, weight: .bold)
        self.performer.font = .systemFont(ofSize: 14)
        self.performer.alpha = 0.6
        for view in [self.cover, self.placeholder, self.track, self.performer] {
            view.isUserInteractionEnabled = false
            self.addSubview(view)
        }
        self.isAccessibilityElement = true
        self.addTarget(self, action: #selector(self.pressed), for: .touchUpInside)
        self.updateColors()
    }

    required init?(coder: NSCoder) {
        preconditionFailure()
    }

    @objc private func pressed() {
        self.openMusic?()
    }

    override var isHighlighted: Bool {
        didSet {
            guard self.isHighlighted != oldValue else { return }
            let scale: CGFloat = self.isHighlighted && !UIAccessibility.isReduceMotionEnabled ? 0.965 : 1
            UIView.animate(withDuration: self.isHighlighted ? 0.12 : 0.18, delay: 0, options: [.beginFromCurrentState, .allowUserInteraction, .curveEaseOut]) {
                self.transform = CGAffineTransform(scaleX: scale, y: scale)
            }
        }
    }

    func update(title: String, artist: String, surface: UIColor, foreground: UIColor) {
        self.track.text = title
        self.performer.text = artist
        self.accessibilityLabel = "\(title), \(artist)"
        guard self.surface != surface || self.foreground != foreground else { return }
        self.surface = surface
        self.foreground = foreground
        self.updateColors()
    }

    func setArtwork(_ image: UIImage?, baseColor: UIColor?) {
        self.cover.image = image
        self.placeholder.isHidden = image != nil
        self.gradient = nil
        if let baseColor {
            var hue: CGFloat = 0, saturation: CGFloat = 0, brightness: CGFloat = 0
            baseColor.getHue(&hue, saturation: &saturation, brightness: &brightness, alpha: nil)
            let value = max(0.18, min(0.45, brightness * 0.8))
            let inner = UIColor(hue: hue, saturation: saturation, brightness: value, alpha: 1)
            let outer = UIColor(hue: hue, saturation: saturation, brightness: value * 1.5, alpha: 1)
            self.gradient = CGGradient(colorsSpace: CGColorSpace(name: CGColorSpace.sRGB), colors: [inner.cgColor, outer.cgColor] as CFArray, locations: [0, 1])
            self.patternTint = UIColor(hue: hue, saturation: saturation * 0.65, brightness: min(1, value * 2.2), alpha: 1)
        }
        self.updateColors()
    }

    func setPattern(_ image: UIImage?) {
        self.patternImage = image
        self.setNeedsDisplay()
    }

    private func updateColors() {
        let color: UIColor = self.gradient == nil ? self.foreground : .white
        self.track.textColor = color
        self.performer.textColor = color
        self.cover.backgroundColor = self.foreground.withAlphaComponent(0.08)
        self.placeholder.tintColor = self.foreground.withAlphaComponent(0.5)
        self.setNeedsDisplay()
    }

    override func draw(_ rect: CGRect) {
        guard let context = UIGraphicsGetCurrentContext() else { return }
        let rtl = self.effectiveUserInterfaceLayoutDirection == .rightToLeft
        let center = CGPoint(x: rtl ? 0 : self.bounds.width, y: self.bounds.midY)
        if let gradient = self.gradient {
            context.drawRadialGradient(gradient, startCenter: center, startRadius: 0, endCenter: center, endRadius: self.bounds.width * 2, options: [.drawsAfterEndLocation])
        } else {
            self.surface.setFill()
            context.fill(self.bounds)
        }
        let tint = self.gradient == nil ? self.foreground : self.patternTint
        guard let motif = (self.patternImage ?? Self.note)?.withTintColor(tint, renderingMode: .alwaysOriginal) else { return }
        for (inset, offset, side, alpha) in Self.pattern {
            let x = center.x + (rtl ? inset : -inset)
            motif.draw(in: CGRect(x: x - side / 2, y: center.y + offset - side / 2, width: side, height: side), blendMode: .normal, alpha: alpha * (self.gradient == nil ? 0.4 : 1))
        }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let width = self.bounds.width
        let rtl = self.effectiveUserInterfaceLayoutDirection == .rightToLeft
        self.cover.frame = CGRect(x: rtl ? width - 80 : 12, y: self.bounds.midY - 34, width: 68, height: 68)
        self.placeholder.frame = self.cover.frame.insetBy(dx: 21, dy: 21)
        let x: CGFloat = rtl ? 12 : 92
        let textWidth = max(0, width - 104)
        let titleHeight = ceil(self.track.font.lineHeight)
        let artistHeight = ceil(self.performer.font.lineHeight)
        let y = floor((self.bounds.height - titleHeight - artistHeight - 2) / 2)
        self.track.frame = CGRect(x: x, y: y, width: textWidth, height: titleHeight)
        self.performer.frame = CGRect(x: x, y: y + titleHeight + 2, width: textWidth, height: artistHeight)
    }
}
