#if canImport(UIKit) && canImport(Speech)
import AVFoundation
import SessionKit
import UIKit

/// The log of the current walk, or of the last one (`WalkingLog`): in memory only, never
/// written anywhere; "Copy log" puts it on the clipboard.
@MainActor
final class WalkingDiagnostics: ObservableObject {
    static let shared = WalkingDiagnostics()

    @Published private(set) var log = WalkingLog()

    private static var now: Double { Double(DispatchTime.now().uptimeNanoseconds) / 1e9 }

    /// A new walk: the last one's log is dropped.
    func begin() {
        log = WalkingLog()
        let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "?"
        let build = Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "?"
        add("walk started · Moshammer \(version) (\(build)) · iOS \(UIDevice.current.systemVersion)")
        addRoute()
    }

    func add(_ text: String) {
        log.add(text, time: Self.now)
    }

    /// Where the sound goes and comes from: a headset that offers no microphone, or one
    /// on a narrow-band Bluetooth link, explains much of what is not heard.
    func addRoute() {
        let session = AVAudioSession.sharedInstance()
        let route = session.currentRoute
        let inputs = route.inputs.map { "\($0.portType.rawValue) “\($0.portName)”" }.joined(separator: ", ")
        let outputs = route.outputs.map { "\($0.portType.rawValue) “\($0.portName)”" }.joined(separator: ", ")
        add("audio route · in: \(inputs.isEmpty ? "none" : inputs) · out: \(outputs.isEmpty ? "none" : outputs)"
            + " · \(Int(session.sampleRate)) Hz")
    }

    func copy() {
        UIPasteboard.general.string = log.text
    }
}
#endif
