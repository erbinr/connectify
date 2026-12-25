import AuthenticationServices
import ConnectifyCore
import CryptoKit
import UIKit

enum SignInError: LocalizedError {
    case cancelled
    case failed(String)

    var errorDescription: String? {
        switch self {
        case .cancelled: nil
        case .failed(let message): message
        }
    }
}

/// A value to tie the answer of Apple or Google to this request: sent hashed, checked raw.
enum Nonce {
    static func make() -> String {
        var bytes = [UInt8](repeating: 0, count: 32)
        _ = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        return Data(bytes).base64URL
    }

    static func sha256(_ value: String) -> String {
        SHA256.hash(data: Data(value.utf8)).map { String(format: "%02x", $0) }.joined()
    }
}

extension Data {
    var base64URL: String {
        base64EncodedString().replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
    }
}

/// What Apple hands over after "Sign in with Apple".
struct AppleCredential {
    var identityToken: String
    var authorizationCode: String?

    init?(_ authorization: ASAuthorization) {
        guard let credential = authorization.credential as? ASAuthorizationAppleIDCredential,
              let token = credential.identityToken.flatMap({ String(data: $0, encoding: .utf8) }) else { return nil }
        identityToken = token
        authorizationCode = credential.authorizationCode.flatMap { String(data: $0, encoding: .utf8) }
    }
}

/// "Continue with Google" without Google's SDK: the standard web flow for installed apps
/// (authorization code with PKCE) in the system's own sign-in sheet.
@MainActor
final class GoogleSignIn: NSObject, ASWebAuthenticationPresentationContextProviding {
    private var webSession: ASWebAuthenticationSession?

    /// The iOS client id is public by design; the server lists the ones it accepts.
    func idToken(clientId: String) async throws -> String {
        let suffix = ".apps.googleusercontent.com"
        guard clientId.hasSuffix(suffix) else { throw SignInError.failed("El inicio de sesión con Google no está configurado.") }
        let scheme = "com.googleusercontent.apps.\(clientId.dropLast(suffix.count))"
        let redirect = "\(scheme):/oauth2redirect"
        let verifier = Nonce.make() + Nonce.make()
        let challenge = Data(SHA256.hash(data: Data(verifier.utf8))).base64URL
        let state = Nonce.make()

        var components = URLComponents(string: "https://accounts.google.com/o/oauth2/v2/auth")!
        components.queryItems = [
            .init(name: "client_id", value: clientId),
            .init(name: "redirect_uri", value: redirect),
            .init(name: "response_type", value: "code"),
            .init(name: "scope", value: "openid email"),
            .init(name: "code_challenge", value: challenge),
            .init(name: "code_challenge_method", value: "S256"),
            .init(name: "state", value: state),
        ]
        let callback = try await authorize(components.url!, scheme: scheme)
        let items = URLComponents(url: callback, resolvingAgainstBaseURL: false)?.queryItems ?? []
        guard items.first(where: { $0.name == "state" })?.value == state,
              let code = items.first(where: { $0.name == "code" })?.value else {
            throw SignInError.failed("Google no ha completado el inicio de sesión.")
        }

        var request = URLRequest(url: URL(string: "https://oauth2.googleapis.com/token")!)
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        var form = URLComponents()
        form.queryItems = [
            .init(name: "client_id", value: clientId),
            .init(name: "code", value: code),
            .init(name: "code_verifier", value: verifier),
            .init(name: "grant_type", value: "authorization_code"),
            .init(name: "redirect_uri", value: redirect),
        ]
        request.httpBody = Data((form.percentEncodedQuery ?? "").utf8)
        struct Answer: Decodable { var id_token: String? }
        guard let (data, _) = try? await URLSession.shared.data(for: request),
              let token = (try? JSONDecoder().decode(Answer.self, from: data))?.id_token else {
            throw SignInError.failed("Google no ha completado el inicio de sesión.")
        }
        return token
    }

    private func authorize(_ url: URL, scheme: String) async throws -> URL {
        try await withCheckedThrowingContinuation { continuation in
            let session = ASWebAuthenticationSession(url: url, callbackURLScheme: scheme) { callback, error in
                if let callback {
                    continuation.resume(returning: callback)
                } else if (error as? ASWebAuthenticationSessionError)?.code == .canceledLogin {
                    continuation.resume(throwing: SignInError.cancelled)
                } else {
                    continuation.resume(throwing: SignInError.failed("No se pudo abrir el inicio de sesión de Google."))
                }
            }
            session.presentationContextProvider = self
            session.prefersEphemeralWebBrowserSession = false
            webSession = session
            if !session.start() { continuation.resume(throwing: SignInError.failed("No se pudo abrir el inicio de sesión de Google.")) }
        }
    }

    func presentationAnchor(for session: ASWebAuthenticationSession) -> ASPresentationAnchor {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        return scenes.flatMap(\.windows).first { $0.isKeyWindow } ?? ASPresentationAnchor()
    }
}
