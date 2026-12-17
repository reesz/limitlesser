import PhotosUI
import SwiftUI
import UIKit

/// Local-only profile pictures for registry speakers, keyed by speaker id.
/// Never uploaded — files live in Application Support/SpeakerAvatars on this
/// device; matching to speakers happens via the shared registry id.
@MainActor @Observable
final class SpeakerAvatarStore {
    private var cache: [String: UIImage] = [:]
    private var menuIconCache: [String: UIImage] = [:]
    /// Bumped on every change so dependent views refresh.
    private(set) var version = 0

    private var directory: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("SpeakerAvatars", isDirectory: true)
    }

    private func fileURL(for speakerID: String) -> URL {
        directory.appendingPathComponent("\(speakerID).jpg")
    }

    func image(for speakerID: String?) -> UIImage? {
        _ = version
        guard let speakerID else { return nil }
        if let cached = cache[speakerID] {
            return cached
        }
        guard let data = try? Data(contentsOf: fileURL(for: speakerID)),
              let image = UIImage(data: data) else { return nil }
        cache[speakerID] = image
        return image
    }

    func setImage(_ image: UIImage, for speakerID: String) {
        let squared = image.squareCropped(side: 256)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try? squared.jpegData(compressionQuality: 0.85)?.write(to: fileURL(for: speakerID))
        cache[speakerID] = squared
        menuIconCache = [:]
        version += 1
    }

    func setImage(data: Data, for speakerID: String) {
        guard let raw = UIImage(data: data) else { return }
        setImage(raw.normalizedUp(), for: speakerID)
    }

    func removeImage(for speakerID: String) {
        try? FileManager.default.removeItem(at: fileURL(for: speakerID))
        cache.removeValue(forKey: speakerID)
        menuIconCache = [:]
        version += 1
    }

    /// Avatar + color dot composited into one small image — system menus only
    /// render flat icons, so the Find My look is baked in.
    func menuIcon(for speakerID: String?, colorHex: String?) -> UIImage {
        _ = version
        let key = "\(speakerID ?? "-")|\(colorHex ?? "-")"
        if let cached = menuIconCache[key] {
            return cached
        }
        let side: CGFloat = 30
        let rect = CGRect(x: 0, y: 0, width: side, height: side)
        let avatar = image(for: speakerID)
        let dot = colorHex.flatMap { Color(hexString: $0) }.map { UIColor($0) }
        let rendered = UIGraphicsImageRenderer(size: rect.size).image { context in
            let cg = context.cgContext
            cg.saveGState()
            UIBezierPath(ovalIn: rect).addClip()
            if let avatar {
                avatar.draw(in: rect.aspectFillRect(for: avatar.size))
            } else {
                UIColor.systemGray3.setFill()
                cg.fill(rect)
                UIImage(systemName: "person.fill")?
                    .withTintColor(.white, renderingMode: .alwaysOriginal)
                    .draw(in: rect.insetBy(dx: 7, dy: 7))
            }
            cg.restoreGState()
            if let dot {
                dot.setFill()
                let dotSide = side * 0.42
                cg.fillEllipse(in: CGRect(x: 0, y: side - dotSide, width: dotSide, height: dotSide))
            }
        }
        let icon = rendered.withRenderingMode(.alwaysOriginal)
        menuIconCache[key] = icon
        return icon
    }
}

/// Find My-style avatar: circular photo (or silhouette placeholder) with the
/// speaker's label color as a badge dot at the bottom left.
struct SpeakerAvatarView: View {
    let image: UIImage?
    let dotColor: Color?
    var size: CGFloat = 46

    var body: some View {
        ZStack(alignment: .bottomLeading) {
            Group {
                if let image {
                    Image(uiImage: image)
                        .resizable()
                        .scaledToFill()
                } else {
                    Image(systemName: "person.crop.circle.fill")
                        .resizable()
                        .foregroundStyle(.white, Color(.systemGray3))
                }
            }
            .frame(width: size, height: size)
            .clipShape(Circle())

            if let dotColor {
                Circle()
                    .fill(dotColor)
                    .frame(width: size * 0.4, height: size * 0.4)
                    .overlay(Circle().stroke(Color(.systemBackground), lineWidth: 2))
                    .offset(x: -size * 0.03, y: size * 0.03)
            }
        }
    }
}

private extension UIImage {
    func squareCropped(side: CGFloat) -> UIImage {
        let target = CGRect(x: 0, y: 0, width: side, height: side)
        return UIGraphicsImageRenderer(size: target.size).image { _ in
            draw(in: target.aspectFillRect(for: size))
        }
    }
}

private extension CGRect {
    /// The rect an image of `imageSize` must be drawn in to aspect-fill self.
    func aspectFillRect(for imageSize: CGSize) -> CGRect {
        let scale = max(width / imageSize.width, height / imageSize.height)
        let scaled = CGSize(width: imageSize.width * scale, height: imageSize.height * scale)
        return CGRect(
            x: minX + (width - scaled.width) / 2,
            y: minY + (height - scaled.height) / 2,
            width: scaled.width,
            height: scaled.height
        )
    }
}
