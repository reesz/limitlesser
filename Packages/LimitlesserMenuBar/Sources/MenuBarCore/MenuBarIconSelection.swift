import Combine
import Foundation
import LimitlesserIcons

@MainActor
public final class MenuBarIconSelection: ObservableObject {
    private static let key = "menuBarIcon"
    private let defaults: UserDefaults

    @Published public var icon: AppIcon {
        didSet { defaults.set(icon.rawValue, forKey: Self.key) }
    }

    public init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        icon = AppIcon(alternateName: defaults.string(forKey: Self.key))
    }
}
