import Foundation

/// Where the app talks to and the pages it links.
enum AppConfig {
    static let bundleId = Bundle.main.bundleIdentifier ?? "com.erbinr.connectify"
    static let keychainService = "com.erbinr.connectify"

    /// The server. A debug build can point at `npm run dev` on the Mac with the
    /// `CONNECTIFY_API` environment variable of the Xcode scheme.
    static let apiBase: URL = {
        #if DEBUG
        if let raw = ProcessInfo.processInfo.environment["CONNECTIFY_API"], let url = URL(string: raw) { return url }
        #endif
        if let raw = Bundle.main.object(forInfoDictionaryKey: "ConnectifyAPIBase") as? String, let url = URL(string: raw) { return url }
        return URL(string: "https://connectify.erbinr.com")!
    }()

    /// Signing in without Apple or Google only exists against a development server.
    static var allowsDevelopmentSignIn: Bool {
        #if DEBUG
        return ProcessInfo.processInfo.environment["CONNECTIFY_API"] != nil
        #else
        return false
        #endif
    }

    static var privacyURL: URL { apiBase.appendingPathComponent("privacidad") }
    static var termsURL: URL { apiBase.appendingPathComponent("normas") }
    static var supportURL: URL { apiBase.appendingPathComponent("soporte") }

    static var version: String {
        let short = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "1.0"
        let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "1"
        return "\(short) (\(build))"
    }
}
