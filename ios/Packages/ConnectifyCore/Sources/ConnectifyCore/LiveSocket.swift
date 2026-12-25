import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

public protocol SocketSession: Sendable {
    func send(_ text: String) async throws
    func receive() async throws -> String
    func close() async
}

public protocol SocketConnecting: Sendable {
    func connect(_ request: URLRequest) async throws -> any SocketSession
}

public final class URLSessionSocketConnector: SocketConnecting, @unchecked Sendable {
    private let session: URLSession

    public init(session: URLSession = .shared) {
        self.session = session
    }

    public func connect(_ request: URLRequest) async throws -> any SocketSession {
        let task = session.webSocketTask(with: request)
        task.resume()
        return Session(task: task)
    }

    private final class Session: SocketSession, @unchecked Sendable {
        let task: URLSessionWebSocketTask

        init(task: URLSessionWebSocketTask) {
            self.task = task
        }

        func send(_ text: String) async throws {
            try await task.send(.string(text))
        }

        func receive() async throws -> String {
            switch try await task.receive() {
            case .string(let text): return text
            case .data(let data): return String(decoding: data, as: UTF8.self)
            @unknown default: throw APIError.invalidResponse
            }
        }

        func close() async {
            task.cancel(with: .goingAway, reason: nil)
        }
    }
}

/// The open connection the server pushes events through. It reconnects by itself and says when
/// something may have been missed, so that the lists get loaded again.
public actor LiveSocket {
    public enum Signal: Sendable, Equatable {
        case connected
        case event(LiveEvent)
        /// Events were lost (a gap in the numbering, or a new connection): load the lists again.
        case resync
        case disconnected
    }

    public static let pingEveryMs = 25_000
    /// With a ping every 25 s, a minute of silence means the connection is dead.
    public static let silenceLimit: TimeInterval = 60

    private let connector: any SocketConnecting
    private let clock: any ClockProviding
    private let request: @Sendable () -> URLRequest?
    private var session: (any SocketSession)?
    private var seq = SeqTracker()
    private var running = false
    private var attempt = 0
    private var everConnected = false
    private var lastHeardAt = Date.distantPast
    private var loop: Task<Void, Never>?
    private var helpers: [Task<Void, Never>] = []
    private var listeners: [UUID: AsyncStream<Signal>.Continuation] = [:]

    public init(
        request: @escaping @Sendable () -> URLRequest?,
        connector: any SocketConnecting = URLSessionSocketConnector(),
        clock: any ClockProviding = SystemClock()
    ) {
        self.request = request
        self.connector = connector
        self.clock = clock
    }

    public func signals() -> AsyncStream<Signal> {
        let id = UUID()
        return AsyncStream { continuation in
            listeners[id] = continuation
            continuation.onTermination = { [weak self] _ in
                Task { await self?.forget(id) }
            }
        }
    }

    private func forget(_ id: UUID) {
        listeners[id] = nil
    }

    public func start() {
        guard !running else { return }
        running = true
        attempt = 0
        loop = Task { [weak self] in await self?.run() }
    }

    public func stop() {
        guard running else { return }
        running = false
        loop?.cancel()
        loop = nil
        stopHelpers()
        let current = session
        session = nil
        Task { await current?.close() }
        emit(.disconnected)
    }

    public var isRunning: Bool { running }

    /// One frame from the server. Internal so that tests can feed it.
    func handle(_ text: String) {
        lastHeardAt = clock.now()
        guard let frame = try? JSONCoding.decoder.decode(LiveFrame.self, from: Data(text.utf8)) else { return }
        switch frame {
        case .ready(let readySeq):
            // The numbering continues where the server says. Anything pushed while away is not replayed.
            seq.reset(readySeq)
            emit(.connected)
            if everConnected { emit(.resync) }
            everConnected = true
        case .pong:
            break
        case .event(let event, let eventSeq):
            switch seq.accept(eventSeq) {
            case .stale: return
            case .gap: emit(.resync)
            case .ok: break
            }
            emit(.event(event))
        }
    }

    func isSilent(at now: Date) -> Bool {
        now.timeIntervalSince(lastHeardAt) >= Self.silenceLimit
    }

    private func emit(_ signal: Signal) {
        for listener in listeners.values { listener.yield(signal) }
    }

    private func stopHelpers() {
        helpers.forEach { $0.cancel() }
        helpers = []
    }

    private func run() async {
        while running, !Task.isCancelled {
            if let request = request() {
                do {
                    let socket = try await connector.connect(request)
                    session = socket
                    lastHeardAt = clock.now()
                    startHelpers(socket)
                    while running, !Task.isCancelled {
                        handle(try await socket.receive())
                        attempt = 0
                    }
                } catch {
                    // Falls through to wait and try again.
                }
                stopHelpers()
                await session?.close()
                session = nil
                if running { emit(.disconnected) }
            }
            guard running, !Task.isCancelled else { break }
            let wait = Backoff.delayMs(attempt: attempt)
            attempt += 1
            try? await clock.sleep(milliseconds: wait)
        }
    }

    private func startHelpers(_ socket: any SocketSession) {
        stopHelpers()
        let clock = clock
        helpers.append(Task {
            while !Task.isCancelled {
                try? await clock.sleep(milliseconds: Self.pingEveryMs)
                if Task.isCancelled { break }
                try? await socket.send(#"{"type":"ping"}"#)
            }
        })
        helpers.append(Task { [weak self] in
            while !Task.isCancelled {
                try? await clock.sleep(milliseconds: 5_000)
                guard let self, !Task.isCancelled else { break }
                if await self.isSilent(at: clock.now()) {
                    await socket.close()
                    break
                }
            }
        })
    }
}
