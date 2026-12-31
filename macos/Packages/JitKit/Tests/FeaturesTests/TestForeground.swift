import Foundation

@testable import Features

extension AppModel {
    /// Lets the visible tab load, and keeps it loading.
    ///
    /// The test app is never the active one, and Jit reads no repository then. Telling the model once is not enough: the
    /// window controller asks the system again whenever an app or a window comes to the front, which another test in the
    /// same process can cause.
    func stayInForeground() {
        UserDefaults.standard.register(defaults: ["JitAssumeForeground": true])
        setForeground(true)
    }
}
