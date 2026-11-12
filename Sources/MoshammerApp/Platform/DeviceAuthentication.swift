#if canImport(UIKit)
import Foundation
import LocalAuthentication

/// Device owner authentication for the app lock: Face ID (or Touch ID) with the passcode as
/// the fallback (`deviceOwnerAuthentication`).
enum DeviceAuthentication {
    /// `false` when the device has no passcode: then nothing can authenticate the owner, and
    /// the app lock stays off.
    static func isAvailable() -> Bool {
        var error: NSError?
        return LAContext().canEvaluatePolicy(.deviceOwnerAuthentication, error: &error)
    }

    /// Shows the system prompt. `false` when it failed or was cancelled.
    static func authenticate(reason: String) async -> Bool {
        await withCheckedContinuation { continuation in
            let context = LAContext()
            context.evaluatePolicy(.deviceOwnerAuthentication, localizedReason: reason) { success, _ in
                continuation.resume(returning: success)
            }
        }
    }
}
#endif
