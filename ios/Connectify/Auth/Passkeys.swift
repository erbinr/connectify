import AuthenticationServices
import ConnectifyCore
import UIKit

/// Passkeys: a key the iPhone keeps (and iCloud Keychain carries to the person's other devices),
/// used with Face ID instead of a password. The private half never leaves Apple's keychain; the
/// server gets a signature to check.
@MainActor
final class PasskeyAuth: NSObject, ASAuthorizationControllerDelegate, ASAuthorizationControllerPresentationContextProviding {
    struct Created {
        var clientDataJSON: String
        var attestationObject: String
    }

    struct Signed {
        var credentialId: String
        var clientDataJSON: String
        var authenticatorData: String
        var signature: String
    }

    private var waiting: CheckedContinuation<ASAuthorization, Error>?

    /// Makes a new passkey on this iPhone. `name` is what Passwords shows next to it.
    func create(for challenge: APIClient.PasskeyChallenge, name: String) async throws -> Created {
        guard let bytes = Data(base64URL: challenge.challenge), let userId = challenge.userId else { throw SignInError.failed("No se pudo crear la passkey.") }
        let provider = ASAuthorizationPlatformPublicKeyCredentialProvider(relyingPartyIdentifier: challenge.rpId)
        let request = provider.createCredentialRegistrationRequest(challenge: bytes, name: name, userID: Data(userId.utf8))
        request.userVerificationPreference = .required
        if #available(iOS 17.4, *) {
            request.excludedCredentials = (challenge.exclude ?? []).compactMap { Data(base64URL: $0) }.map { ASAuthorizationPlatformPublicKeyCredentialDescriptor(credentialID: $0) }
        }
        let authorization = try await perform(request)
        guard let credential = authorization.credential as? ASAuthorizationPlatformPublicKeyCredentialRegistration,
              let attestation = credential.rawAttestationObject else { throw SignInError.failed("No se pudo crear la passkey.") }
        return Created(clientDataJSON: credential.rawClientDataJSON.base64URL, attestationObject: attestation.base64URL)
    }

    /// Asks for a passkey of Connectify that this iPhone already has.
    func sign(_ challenge: APIClient.PasskeyChallenge) async throws -> Signed {
        guard let bytes = Data(base64URL: challenge.challenge) else { throw SignInError.failed("No se pudo usar la passkey.") }
        let provider = ASAuthorizationPlatformPublicKeyCredentialProvider(relyingPartyIdentifier: challenge.rpId)
        let request = provider.createCredentialAssertionRequest(challenge: bytes)
        request.userVerificationPreference = .required
        let authorization = try await perform(request)
        guard let credential = authorization.credential as? ASAuthorizationPlatformPublicKeyCredentialAssertion else { throw SignInError.failed("No se pudo usar la passkey.") }
        return Signed(
            credentialId: credential.credentialID.base64URL,
            clientDataJSON: credential.rawClientDataJSON.base64URL,
            authenticatorData: credential.rawAuthenticatorData.base64URL,
            signature: credential.signature.base64URL
        )
    }

    private func perform(_ request: ASAuthorizationRequest) async throws -> ASAuthorization {
        waiting?.resume(throwing: SignInError.cancelled)
        waiting = nil
        let controller = ASAuthorizationController(authorizationRequests: [request])
        controller.delegate = self
        controller.presentationContextProvider = self
        return try await withCheckedThrowingContinuation { continuation in
            waiting = continuation
            controller.performRequests()
        }
    }

    nonisolated func authorizationController(controller: ASAuthorizationController, didCompleteWithAuthorization authorization: ASAuthorization) {
        MainActor.assumeIsolated {
            waiting?.resume(returning: authorization)
            waiting = nil
        }
    }

    nonisolated func authorizationController(controller: ASAuthorizationController, didCompleteWithError error: Error) {
        let code = (error as? ASAuthorizationError)?.code
        MainActor.assumeIsolated {
            switch code {
            case .canceled: waiting?.resume(throwing: SignInError.cancelled)
            case .matchedExcludedCredential: waiting?.resume(throwing: SignInError.failed("Este iPhone ya tiene una passkey de tu cuenta."))
            default: waiting?.resume(throwing: SignInError.failed("No se pudo usar la passkey. Revisa que el llavero de iCloud esté activado."))
            }
            waiting = nil
        }
    }

    nonisolated func presentationAnchor(for controller: ASAuthorizationController) -> ASPresentationAnchor {
        MainActor.assumeIsolated {
            let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
            return scenes.flatMap(\.windows).first { $0.isKeyWindow } ?? ASPresentationAnchor()
        }
    }
}

extension Data {
    init?(base64URL text: String) {
        var padded = text.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        while padded.count % 4 != 0 { padded.append("=") }
        self.init(base64Encoded: padded)
    }
}

extension AppSession {
    /// Whether the server and this account allow adding a passkey, and it has none yet.
    var canSuggestPasskey: Bool {
        config?.passkeyDomain != nil && account?.providers.contains("passkey") == false
    }

    /// Adds a passkey to the account that is signed in.
    func addPasskey(with auth: PasskeyAuth) async {
        do {
            let challenge = try await api.myPasskeyChallenge()
            let name = challenge.username.map { "@\($0)" } ?? "Connectify"
            let made = try await auth.create(for: challenge, name: name)
            let fresh = try await api.addPasskey(challenge: challenge.challenge, clientDataJSON: made.clientDataJSON, attestationObject: made.attestationObject, device: UIDevice.current.name)
            await adopt(account: fresh)
            notice = "Passkey añadida. Ya puedes entrar con ella."
        } catch SignInError.cancelled {
        } catch let error as SignInError {
            notice = error.errorDescription
        } catch {
            show(error)
        }
    }

    func removePasskey(_ id: String) async {
        do {
            await adopt(account: try await api.removePasskey(id))
        } catch {
            show(error)
        }
    }
}
