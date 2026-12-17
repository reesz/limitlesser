import SwiftUI

public struct AppIconGrid: View {
    let selection: AppIcon
    let pending: AppIcon?
    let select: (AppIcon) -> Void

    @ScaledMetric(relativeTo: .caption) private var minimumWidth: CGFloat = 74

    public init(selection: AppIcon, pending: AppIcon? = nil, select: @escaping (AppIcon) -> Void) {
        self.selection = selection
        self.pending = pending
        self.select = select
    }

    public var body: some View {
        LazyVGrid(columns: [GridItem(.adaptive(minimum: minimumWidth), spacing: 12)], spacing: 20) {
            ForEach(AppIcon.allCases, id: \.self) { icon in
                Button {
                    select(icon)
                } label: {
                    VStack(spacing: 8) {
                        #if os(macOS)
                        MenuBarMark(icon)
                            .frame(width: 38, height: 38)
                            .foregroundStyle(icon == selection ? Color.accentColor : .primary)
                        #else
                        AppIconPreview(icon)
                            .frame(maxWidth: 76)
                            .padding(4)
                            .overlay {
                                if icon == selection {
                                    RoundedRectangle(cornerRadius: 21)
                                        .strokeBorder(.tint, lineWidth: 2)
                                }
                            }
                            .overlay(alignment: .bottomTrailing) {
                                if icon == pending {
                                    ProgressView()
                                        .controlSize(.small)
                                        .padding(5)
                                        .background(.regularMaterial, in: Circle())
                                } else if icon == selection {
                                    Image(systemName: "checkmark.circle.fill")
                                        .font(.system(size: 19, weight: .semibold))
                                        .symbolRenderingMode(.palette)
                                        .foregroundStyle(.white, Color.accentColor)
                                        .background(.white, in: Circle())
                                        .accessibilityHidden(true)
                                }
                            }
                        #endif
                        HStack(spacing: 3) {
                            #if os(macOS)
                            if icon == selection {
                                Image(systemName: "checkmark")
                                    .foregroundStyle(.tint)
                                    .accessibilityHidden(true)
                            }
                            #endif
                            Text(verbatim: icon.rawValue)
                        }
                        .font(.caption)
                        .fontWeight(icon == selection ? .semibold : .regular)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(icon == selection ? .isSelected : [])
            }
        }
        .disabled(pending != nil)
    }
}
