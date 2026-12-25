import LocalAuthentication
import Observation
import SwiftUI

/// Optional lock with Face ID, Touch ID or the phone's code when the app comes back after a while.
@MainActor
@Observable
final class AppLock {
    static let graceSeconds: TimeInterval = 60

    var enabled: Bool {
        didSet { UserDefaults.standard.set(enabled, forKey: "appLock.enabled") }
    }
    private(set) var locked: Bool
    private var leftAt: Date?

    init() {
        let on = UserDefaults.standard.bool(forKey: "appLock.enabled")
        enabled = on
        locked = on
    }

    var available: Bool {
        LAContext().canEvaluatePolicy(.deviceOwnerAuthentication, error: nil)
    }

    func wentAway() {
        if leftAt == nil { leftAt = Date() }
    }

    func cameBack() {
        defer { leftAt = nil }
        guard enabled, let leftAt, Date().timeIntervalSince(leftAt) >= Self.graceSeconds else { return }
        locked = true
    }

    /// Answers whether the person proved it is them.
    @discardableResult
    func unlock(reason: String = "Desbloquea Connectify") async -> Bool {
        let context = LAContext()
        guard context.canEvaluatePolicy(.deviceOwnerAuthentication, error: nil) else {
            // A phone without a code cannot lock anything.
            locked = false
            return true
        }
        let ok = (try? await context.evaluatePolicy(.deviceOwnerAuthentication, localizedReason: reason)) ?? false
        if ok { locked = false }
        return ok
    }

    /// Turning it on or off asks first, so nobody else can switch it off.
    func set(_ on: Bool) async {
        guard await unlock(reason: on ? "Activa el bloqueo de Connectify" : "Desactiva el bloqueo de Connectify") else { return }
        enabled = on
    }
}

struct LockScreen: View {
    @Environment(AppLock.self) private var lock

    var body: some View {
        VStack(spacing: 20) {
            Image(systemName: "lock.fill").font(.system(size: 44)).foregroundStyle(.tint)
            Text("Connectify está bloqueado").font(.title3.weight(.semibold))
            Button("Desbloquear") { Task { await lock.unlock() } }
                .buttonStyle(.borderedProminent)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(.systemBackground))
        .task { await lock.unlock() }
    }
}
