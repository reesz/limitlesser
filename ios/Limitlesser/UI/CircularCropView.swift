import SwiftUI
import UIKit

/// Contact-style "Move and Scale" cropper: drag and pinch the photo under a
/// fixed circular stencil (everything outside shaded); Choose crops exactly
/// the circle's square bounds.
struct CircularCropView: View {
    let image: UIImage // orientation must be .up (use normalizedUp())
    let onCrop: (UIImage) -> Void
    @Environment(\.dismiss) private var dismiss

    @State private var zoom: CGFloat = 1
    @State private var committedZoom: CGFloat = 1
    @State private var offset: CGSize = .zero
    @State private var committedOffset: CGSize = .zero

    private static let diameter: CGFloat = 300
    private static let maxZoom: CGFloat = 6

    /// Base scale that aspect-fills the image into the stencil square.
    private var fillScale: CGFloat {
        max(Self.diameter / image.size.width, Self.diameter / image.size.height)
    }

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()

            Image(uiImage: image)
                .resizable()
                .frame(
                    width: image.size.width * fillScale,
                    height: image.size.height * fillScale
                )
                .scaleEffect(zoom)
                .offset(offset)

            stencil
        }
        .contentShape(Rectangle())
        .gesture(dragGesture.simultaneously(with: magnifyGesture))
        .overlay(alignment: .top) {
            Text("Move and Scale")
                .font(.headline)
                .foregroundStyle(.white)
                .padding(.top, 18)
        }
        .overlay(alignment: .bottom) {
            HStack {
                Button("Cancel") { dismiss() }
                Spacer()
                Button("Choose") {
                    onCrop(croppedImage())
                    dismiss()
                }
                .fontWeight(.semibold)
            }
            .foregroundStyle(.white)
            .padding(.horizontal, 28)
            .padding(.bottom, 18)
        }
        .statusBarHidden()
    }

    /// Shade everything outside the circle; thin ring marks the cut line.
    private var stencil: some View {
        ZStack {
            Rectangle()
                .fill(.black.opacity(0.55))
                .overlay(
                    Circle()
                        .frame(width: Self.diameter, height: Self.diameter)
                        .blendMode(.destinationOut)
                )
                .compositingGroup()
            Circle()
                .stroke(.white.opacity(0.7), lineWidth: 1)
                .frame(width: Self.diameter, height: Self.diameter)
        }
        .ignoresSafeArea()
        .allowsHitTesting(false)
    }

    private var dragGesture: some Gesture {
        DragGesture()
            .onChanged { value in
                offset = CGSize(
                    width: committedOffset.width + value.translation.width,
                    height: committedOffset.height + value.translation.height
                )
            }
            .onEnded { _ in
                withAnimation(.snappy) { clamp() }
                committedOffset = offset
            }
    }

    private var magnifyGesture: some Gesture {
        MagnificationGesture()
            .onChanged { value in
                zoom = committedZoom * value
            }
            .onEnded { _ in
                withAnimation(.snappy) { clamp() }
                committedZoom = zoom
                committedOffset = offset
            }
    }

    /// Keep the stencil fully covered: zoom at least fill, offsets inside the
    /// slack the current zoom leaves.
    private func clamp() {
        zoom = min(max(zoom, 1), Self.maxZoom)
        let shownWidth = image.size.width * fillScale * zoom
        let shownHeight = image.size.height * fillScale * zoom
        let maxX = max(0, (shownWidth - Self.diameter) / 2)
        let maxY = max(0, (shownHeight - Self.diameter) / 2)
        offset = CGSize(
            width: min(max(offset.width, -maxX), maxX),
            height: min(max(offset.height, -maxY), maxY)
        )
    }

    /// Map the stencil square back into image coordinates and render it.
    private func croppedImage() -> UIImage {
        let pointsPerImagePoint = fillScale * zoom
        let cropSide = Self.diameter / pointsPerImagePoint
        let centerX = image.size.width / 2 - offset.width / pointsPerImagePoint
        let centerY = image.size.height / 2 - offset.height / pointsPerImagePoint
        let crop = CGRect(
            x: centerX - cropSide / 2,
            y: centerY - cropSide / 2,
            width: cropSide,
            height: cropSide
        )
        let outputSide: CGFloat = 256
        let outputScale = outputSide / cropSide
        let format = UIGraphicsImageRendererFormat()
        format.opaque = true
        format.scale = 1
        return UIGraphicsImageRenderer(
            size: CGSize(width: outputSide, height: outputSide), format: format
        ).image { _ in
            image.draw(in: CGRect(
                x: -crop.minX * outputScale,
                y: -crop.minY * outputScale,
                width: image.size.width * outputScale,
                height: image.size.height * outputScale
            ))
        }
    }
}

extension UIImage {
    /// Bake EXIF orientation into the pixels so crop math runs in .up space.
    func normalizedUp() -> UIImage {
        if imageOrientation == .up {
            return self
        }
        return UIGraphicsImageRenderer(size: size).image { _ in
            draw(in: CGRect(origin: .zero, size: size))
        }
    }
}
