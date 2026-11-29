import AppKit

/// Header view displayed at the top of the status menu.
/// Display precedence: explicit status/error message > detected track format > playback state placeholder.
@MainActor
final class MenuInfoView: NSView {
    private static let contentWidth: CGFloat = 164
    private static let fitWidth: CGFloat = 162
    private static let headingMidY: CGFloat = 67
    private static let formatMidY: CGFloat = 31.5

    private let heading = NSTextField(labelWithString: String(localized: "Reading output device…"))
    private let format = NSTextField(labelWithString: String(localized: "Waiting…"))
    private var lastPlayback: MusicPlayback?
    private var lastDeviceName: String?
    private var lastMessage: String?

    init() {
        super.init(frame: NSRect(x: 0, y: 0, width: 180, height: 88))
        heading.frame = NSRect(x: 8, y: 59, width: Self.contentWidth, height: 16)
        heading.font = .systemFont(ofSize: 11, weight: .semibold)
        heading.textColor = .secondaryLabelColor
        heading.alignment = .center
        heading.lineBreakMode = .byTruncatingTail
        heading.maximumNumberOfLines = 1

        format.frame = NSRect(x: 8, y: 14, width: Self.contentWidth, height: 35)
        format.font = .systemFont(ofSize: 28, weight: .medium)
        format.alignment = .center
        format.lineBreakMode = .byTruncatingTail
        format.maximumNumberOfLines = 1

        for label in [heading, format] { addSubview(label) }
    }

    required init?(coder: NSCoder) { fatalError("MenuInfoView is created programmatically") }

    func update(_ playback: MusicPlayback, deviceName: String?, message: String?) {
        guard lastPlayback != playback || lastDeviceName != deviceName || lastMessage != message else {
            return
        }
        lastPlayback = playback
        lastDeviceName = deviceName
        lastMessage = message
        MusicDiagnostics.log("MENU_RENDER", "state=\(playback.state); device=\(deviceName ?? "unknown"); format=\(MusicDiagnostics.describe(playback.format)); message=\(message ?? "none")")

        let deviceText = deviceName ?? String(localized: "Device name unavailable")
        let headingFont = fittedFont(for: deviceText, maxSize: 11, minSize: 8.5, weight: .semibold)
        heading.font = headingFont
        heading.stringValue = deviceText
        center(heading, aroundMidY: Self.headingMidY, font: headingFont)

        let paragraph = NSMutableParagraphStyle()
        paragraph.alignment = .center
        paragraph.lineBreakMode = .byTruncatingTail

        if let message {
            let statusFont = fittedFont(for: message, maxSize: 28, minSize: 13, weight: .medium)
            format.attributedStringValue = NSAttributedString(
                string: message,
                attributes: [.font: statusFont,
                             .foregroundColor: NSColor.secondaryLabelColor,
                             .paragraphStyle: paragraph])
            center(format, aroundMidY: Self.formatMidY, font: statusFont)
        } else if let value = playback.format {
            let (attributed, rateFont) = fittedFormatText(for: value, paragraph: paragraph)
            format.attributedStringValue = attributed
            center(format, aroundMidY: Self.formatMidY, font: rateFont)
        } else {
            let placeholder: String = switch playback.state {
            case .unknown: String(localized: "Waiting…")
            case .playing: String(localized: "Detecting…")
            case .paused: String(localized: "Paused")
            case .stopped: String(localized: "Ready")
            }
            let statusFont = fittedFont(for: placeholder, maxSize: 28, minSize: 13, weight: .medium)
            format.attributedStringValue = NSAttributedString(
                string: placeholder,
                attributes: [.font: statusFont,
                             .foregroundColor: NSColor.secondaryLabelColor,
                             .paragraphStyle: paragraph])
            center(format, aroundMidY: Self.formatMidY, font: statusFont)
        }
        needsDisplay = true
    }

    /// Scales single-line text down in 0.5pt steps to fit within the menu width without truncation.
    private func fittedFont(for text: String, maxSize: CGFloat, minSize: CGFloat, weight: NSFont.Weight) -> NSFont {
        let baseFont = NSFont.systemFont(ofSize: maxSize, weight: weight)
        let measured = (text as NSString).size(withAttributes: [.font: baseFont]).width
        guard measured > Self.fitWidth, measured > 0 else { return baseFont }
        var size = max(minSize, floor((maxSize * (Self.fitWidth / measured)) * 2) / 2)
        var font = NSFont.systemFont(ofSize: size, weight: weight)
        while size > minSize, (text as NSString).size(withAttributes: [.font: font]).width > Self.fitWidth {
            size = max(minSize, size - 0.5)
            font = NSFont.systemFont(ofSize: size, weight: weight)
        }
        return font
    }

    /// Scales sample rate and bit depth fonts proportionally so wide labels fit on one line.
    private func fittedFormatText(for value: LosslessFormat,
                                  paragraph: NSParagraphStyle) -> (NSAttributedString, NSFont) {
        let rateText = value.rateLabel
        let depthText = "  " + String(localized: "\(value.bitDepth)-bit", comment: "Source audio bit depth, such as 24-bit.")
        let maxRateSize: CGFloat = 28
        let minRateSize: CGFloat = 16
        let depthRatio: CGFloat = 13.0 / 28.0

        func build(rateSize: CGFloat) -> (NSAttributedString, NSFont) {
            let rateFont = NSFont.systemFont(ofSize: rateSize, weight: .medium)
            let depthFont = NSFont.systemFont(ofSize: max(9, rateSize * depthRatio), weight: .medium)
            let text = NSMutableAttributedString(string: rateText,
                                                 attributes: [.font: rateFont,
                                                              .foregroundColor: NSColor.labelColor])
            text.append(NSAttributedString(string: depthText,
                                           attributes: [.font: depthFont,
                                                        .foregroundColor: NSColor.secondaryLabelColor]))
            text.addAttribute(.paragraphStyle, value: paragraph, range: NSRange(location: 0, length: text.length))
            return (text, rateFont)
        }

        let (baseText, baseFont) = build(rateSize: maxRateSize)
        let measured = baseText.size().width
        guard measured > Self.fitWidth, measured > 0 else { return (baseText, baseFont) }

        var size = max(minRateSize, floor((maxRateSize * (Self.fitWidth / measured)) * 2) / 2)
        var result = build(rateSize: size)
        while size > minRateSize, result.0.size().width > Self.fitWidth {
            size = max(minRateSize, size - 0.5)
            result = build(rateSize: size)
        }
        return result
    }

    /// Keeps single-line labels vertically centered around a fixed midpoint regardless of scaled font size.
    private func center(_ label: NSTextField, aroundMidY midY: CGFloat, font: NSFont) {
        let height = ceil(font.ascender - font.descender + font.leading) + 2
        label.frame = NSRect(x: 8, y: round(midY - height / 2), width: Self.contentWidth, height: height)
    }
}
