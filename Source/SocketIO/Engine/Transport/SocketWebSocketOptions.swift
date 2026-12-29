import Foundation

/// Native WebSocket resource limits. These are independent of the server's
/// Engine.IO `maxPayload`, which bounds HTTP polling POSTs only.
///
/// The outgoing queue is unlimited by default, like the JavaScript client's:
/// a burst of packets waits for the network instead of ending the connection.
/// With a configured `maximumPending…` limit, exceeding it is a transport error.
public struct SocketWebSocketOptions {
    public var maximumMessageSize: Int
    public var maximumPendingBytes: Int
    public var maximumPendingBatches: Int
    public var maximumPendingMessages: Int

    public init(maximumMessageSize: Int = 16 * 1024 * 1024,
                maximumPendingBytes: Int = .max,
                maximumPendingBatches: Int = .max,
                maximumPendingMessages: Int = .max) {
        self.maximumMessageSize = maximumMessageSize
        self.maximumPendingBytes = maximumPendingBytes
        self.maximumPendingBatches = maximumPendingBatches
        self.maximumPendingMessages = maximumPendingMessages
    }

    internal var validationError: String? {
        guard maximumMessageSize > 0, maximumPendingBytes > 0,
              maximumPendingBatches > 0, maximumPendingMessages > 0 else {
            return "all webSocketOptions limits must be greater than zero"
        }
        return nil
    }
}
