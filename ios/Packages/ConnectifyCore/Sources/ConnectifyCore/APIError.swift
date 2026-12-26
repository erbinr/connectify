import Foundation

/// What the API answers when it says no: a sentence to show and a stable code to act on.
public struct APIError: Error, Sendable, Equatable, LocalizedError {
    public var status: Int
    public var message: String
    public var code: String?

    public init(status: Int, message: String, code: String? = nil) {
        self.status = status
        self.message = message
        self.code = code
    }

    public var errorDescription: String? { message }
    public var isUnauthorized: Bool { status == 401 }
    /// The account is suspended: all it can do is delete itself or sign out.
    public var isSuspended: Bool { code == "suspended" }
    /// Nothing reached the server, or it failed on its side: trying again later may work.
    public var isTemporary: Bool { status == 0 || status >= 500 || status == 429 }

    private struct Body: Decodable {
        var error: String?
        var code: String?
    }

    public static func decode(status: Int, data: Data) -> APIError {
        if let body = try? JSONDecoder().decode(Body.self, from: data), let message = body.error, !message.isEmpty {
            return APIError(status: status, message: message, code: body.code)
        }
        if status == 401 { return APIError(status: 401, message: "Tu sesión ha caducado. Vuelve a entrar.", code: "unauthorized") }
        return APIError(status: status, message: "Algo ha fallado.", code: nil)
    }

    public static let network = APIError(status: 0, message: "No hay conexión con Connectify.", code: "network")
    public static let timeout = APIError(status: 0, message: "Está tardando demasiado. Revisa tu conexión y prueba otra vez.", code: "timeout")
    public static let invalidResponse = APIError(status: 0, message: "La respuesta del servidor no se entiende.", code: "invalid_response")
    public static let signedOut = APIError(status: 401, message: "Tu sesión ha caducado. Vuelve a entrar.", code: "unauthorized")
}
