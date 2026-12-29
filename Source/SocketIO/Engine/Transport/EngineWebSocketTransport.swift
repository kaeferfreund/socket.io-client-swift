import Foundation

/// Internal transport contract. All methods, properties and callbacks are confined
/// to the serial engine queue supplied at construction. An open event only means
/// the WebSocket handshake succeeded, NOT that Engine.IO has received its open packet.
internal protocol EngineWebSocketTransport: AnyObject {
    var onEvent: ((EngineWebSocketEvent) -> Void)? { get set }
    var isWritable: Bool { get }
    /// Messages that left this transport so far; tells a slow link from a stalled one.
    var sentMessageCount: UInt64 { get }
    /// Size of the message being sent. Foundation does not say how much of it is out.
    var bytesInFlight: Int { get }
    func connect()
    func sendBatch(_ messages: [EngineWebSocketMessage], completion: @escaping (Result<Void, Error>) -> Void)
    /// Sends the closing message; the limits of the queue do not apply to it.
    func sendLast(_ message: EngineWebSocketMessage, completion: @escaping (Result<Void, Error>) -> Void)
    /// Runs `answered` once the other side has read everything sent so far.
    func roundTrip(_ answered: @escaping () -> Void)
    func close(code: Int, reason: Data?)
    func abort()
}

extension EngineWebSocketTransport {
    var sentMessageCount: UInt64 { 0 }
    var bytesInFlight: Int { 0 }
    func roundTrip(_ answered: @escaping () -> Void) { answered() }
    func sendLast(_ message: EngineWebSocketMessage, completion: @escaping (Result<Void, Error>) -> Void) {
        sendBatch([message], completion: completion)
    }
}

internal enum EngineWebSocketMessage: Equatable {
    case text(String)
    case binary(Data)

    var byteCount: Int {
        switch self {
        case .text(let text): return text.utf8.count
        case .binary(let data): return data.count
        }
    }
}

internal enum EngineWebSocketEvent {
    /// `url` is the URL of the handshake response; server cookies are stored
    /// for it. The handshake follows no redirect, so it is the request's URL.
    case opened(protocol: String?, headers: [String: String] = [:], url: URL? = nil)
    case message(EngineWebSocketMessage)
    case closed(code: Int?, reason: Data?, error: Error?)
}

internal enum EngineWebSocketError: Error, LocalizedError {
    case notOpen
    case cancelled
    case closed
    case queueLimitExceeded
    case invalidCloseFrame
    case unsupportedMessage
    /// The handshake ended without switching protocols, for example with a
    /// redirect, which is not followed.
    case handshakeFailed(statusCode: Int?)

    var errorDescription: String? {
        switch self {
        case .notOpen: return "The WebSocket transport is not open."
        case .cancelled: return "The WebSocket transport was cancelled."
        case .closed: return "The WebSocket transport was closed."
        case .queueLimitExceeded: return "The WebSocket send queue limit was exceeded."
        case .invalidCloseFrame: return "The WebSocket close code or reason is invalid."
        case .unsupportedMessage: return "The WebSocket received an unsupported message type."
        case .handshakeFailed(let statusCode?):
            return "The WebSocket handshake was answered with HTTP status \(statusCode)."
        case .handshakeFailed(nil): return "The WebSocket handshake failed."
        }
    }
}

/// A connection represents one concrete session/task pair, never a reconnect.
/// Callbacks may arrive on any queue, including after cancellation. The transport
/// marshals them onto engineQueue and validates both generation and identity.
internal protocol EngineWebSocketConnection: AnyObject {
    /// Snapshot before cancellation: a receive failure can precede the close delegate callback.
    var closeDetails: (code: Int?, reason: Data?) { get }
    var onEvent: ((EngineWebSocketEvent) -> Void)? { get set }
    func start()
    func send(_ message: EngineWebSocketMessage, completion: @escaping (Error?) -> Void)
    func receive(completion: @escaping (Result<EngineWebSocketMessage, Error>) -> Void)
    func close(code: Int, reason: Data?)
    func cancel()
    /// `completion` receives nil when the pong arrives.
    func ping(completion: @escaping (Error?) -> Void)
}

extension EngineWebSocketConnection {
    var closeDetails: (code: Int?, reason: Data?) { (nil, nil) }
}

extension EngineWebSocketConnection {
    func ping(completion: @escaping (Error?) -> Void) { completion(nil) }
}
