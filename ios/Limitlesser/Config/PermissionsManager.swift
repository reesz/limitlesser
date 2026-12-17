import AVFAudio
import Foundation
import Observation
import Speech
import SwiftUI
#if canImport(UIKit)
    import UIKit
#endif

/// Central place to inspect and request every permission the app depends on.
@Observable @MainActor
final class PermissionsManager {
    enum Status: Equatable {
        case granted
        case denied
        case undetermined

        var label: LocalizedStringKey {
            switch self {
            case .granted: "Allowed"
            case .denied: "Denied"
            case .undetermined: "Not requested"
            }
        }
    }

    private(set) var microphone: Status = .undetermined
    private(set) var speechRecognition: Status = .undetermined

    func refresh() {
        microphone = switch AVAudioApplication.shared.recordPermission {
        case .granted: .granted
        case .denied: .denied
        default: .undetermined
        }
        speechRecognition = switch SFSpeechRecognizer.authorizationStatus() {
        case .authorized: .granted
        case .denied, .restricted: .denied
        default: .undetermined
        }
    }

    func requestMicrophone() async {
        _ = await AVAudioApplication.requestRecordPermission()
        refresh()
    }

    func requestSpeechRecognition() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            SFSpeechRecognizer.requestAuthorization { _ in
                continuation.resume()
            }
        }
        refresh()
    }

    func openSystemSettings() {
        #if canImport(UIKit)
            if let url = URL(string: UIApplication.openSettingsURLString) {
                UIApplication.shared.open(url)
            }
        #endif
    }
}
