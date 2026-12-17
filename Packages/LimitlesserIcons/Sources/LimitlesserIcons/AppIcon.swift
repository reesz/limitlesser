import SwiftUI

private extension Bundle {
    // The signed Mac app embeds SwiftPM resources inside Contents/Resources.
    static let iconPreviews: Bundle = {
        #if os(macOS)
        if let url = Bundle.main.url(forResource: "LimitlesserIcons_LimitlesserIcons", withExtension: "bundle"),
           let bundle = Bundle(url: url) {
            return bundle
        }
        #endif
        return .module
    }()
}

public enum AppIcon: String, CaseIterable, Sendable {
    case spool = "Spool"
    case cadence = "Cadence"
    case exchange = "Exchange"
    case spark = "Spark"
    case muse = "Muse"
    case lucid = "Lucid"
    case tide = "Tide"

    public init(alternateName: String?) {
        self = alternateName.flatMap(Self.init(rawValue:)) ?? .spool
    }

    // UIKit represents the primary icon with nil, including when restoring it.
    public var alternateName: String? { self == .spool ? nil : rawValue }

    fileprivate func previewURL(dark: Bool) -> URL? {
        let name = rawValue + (dark ? "-Dark" : "-Default")
        return Bundle.iconPreviews.url(forResource: name, withExtension: "png")
    }

    #if os(macOS)
    fileprivate func mark() -> NSImage? {
        // The SVG view boxes fit the marks themselves. Let AppKit choose the
        // foreground color for the menu bar, including over light wallpapers.
        guard let url = Bundle.iconPreviews.url(forResource: rawValue, withExtension: "svg"),
              let image = NSImage(contentsOf: url) else { return nil }
        image.isTemplate = true
        image.accessibilityDescription = "Limitlesser"
        return image
    }

    public func menuBarImage() -> NSImage? {
        guard let image = mark() else { return nil }
        let size = image.size
        let scale = 18 / max(size.width, size.height)
        image.size = NSSize(width: size.width * scale, height: size.height * scale)
        return image
    }
    #endif
}

#if os(macOS)
public struct MenuBarMark: View {
    let icon: AppIcon

    public init(_ icon: AppIcon) {
        self.icon = icon
    }

    public var body: some View {
        if let image = icon.mark() {
            Image(nsImage: image)
                .renderingMode(.template)
                .resizable()
                .scaledToFit()
                .accessibilityHidden(true)
        }
    }
}
#endif

public struct AppIconPreview: View {
    @Environment(\.colorScheme) private var colorScheme
    let icon: AppIcon

    public init(_ icon: AppIcon) {
        self.icon = icon
    }

    private var artwork: Image? {
        guard let url = icon.previewURL(dark: colorScheme == .dark) else { return nil }
        #if os(macOS)
        return NSImage(contentsOf: url).map(Image.init(nsImage:))
        #else
        return UIImage(contentsOfFile: url.path).map(Image.init(uiImage:))
        #endif
    }

    public var body: some View {
        artwork?.resizable().scaledToFit().accessibilityHidden(true)
    }
}
