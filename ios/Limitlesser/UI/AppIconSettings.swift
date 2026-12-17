import LimitlesserIcons
import SwiftUI
import UIKit

struct AppIconSettingsLink: View {
    @Environment(\.scenePhase) private var scenePhase
    @State private var selection = AppIcon(alternateName: UIApplication.shared.alternateIconName)

    var body: some View {
        NavigationLink {
            AppIconSettings(selection: $selection)
        } label: {
            HStack {
                Text("App icon")
                Spacer()
                AppIconPreview(selection)
                    .frame(width: 28, height: 28)
                Text(verbatim: selection.rawValue)
                    .foregroundStyle(.secondary)
            }
        }
        .onChange(of: scenePhase, initial: true) {
            if scenePhase == .active {
                selection = AppIcon(alternateName: UIApplication.shared.alternateIconName)
            }
        }
    }
}

private struct AppIconSettings: View {
    @Binding var selection: AppIcon
    @State private var pending: AppIcon?
    @State private var failure: String?

    var body: some View {
        ScrollView {
            VStack(spacing: 28) {
                VStack(spacing: 14) {
                    AppIconPreview(selection)
                        .frame(width: 120, height: 120)
                        .shadow(color: .black.opacity(0.14), radius: 10, y: 5)
                    Text(verbatim: selection.rawValue)
                        .font(.title2.bold())
                }
                .padding(.vertical, 16)
                .accessibilityHidden(true)

                AppIconGrid(selection: selection, pending: pending, select: choose)
                    .disabled(!UIApplication.shared.supportsAlternateIcons)
                if !UIApplication.shared.supportsAlternateIcons {
                    Text("This device doesn’t support alternate app icons.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            }
            .frame(maxWidth: 400)
            .padding(20)
        }
        .navigationTitle("App icon")
        .navigationBarTitleDisplayMode(.inline)
        .alert("Couldn’t change app icon", isPresented: Binding(
            get: { failure != nil },
            set: {
                if !$0 {
                    failure = nil
                }
            }
        )) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(verbatim: failure ?? "")
        }
    }

    private func choose(_ icon: AppIcon) {
        guard icon != selection, pending == nil else { return }
        pending = icon
        Task {
            defer {
                selection = AppIcon(alternateName: UIApplication.shared.alternateIconName)
                pending = nil
            }
            do {
                try await UIApplication.shared.setAlternateIconName(icon.alternateName)
            } catch {
                failure = error.localizedDescription
            }
        }
    }
}
