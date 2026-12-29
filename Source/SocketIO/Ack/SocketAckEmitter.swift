//
//  SocketAckEmitter.swift
//  Socket.IO-Client-Swift
//
//  Created by Erik Little on 9/16/15.
//
//  Permission is hereby granted, free of charge, to any person obtaining a copy
//  of this software and associated documentation files (the "Software"), to deal
//  in the Software without restriction, including without limitation the rights
//  to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
//  copies of the Software, and to permit persons to whom the Software is
//  furnished to do so, subject to the following conditions:
//
//  The above copyright notice and this permission notice shall be included in
//  all copies or substantial portions of the Software.
//
//  THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
//  IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
//  FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
//  AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
//  LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
//  OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN
//  THE SOFTWARE.

import Dispatch
import Foundation

/// A class that represents a waiting ack call.
///
/// An event is acknowledged once, like in JS, where all listeners receive the
/// same ack function and only its first call sends: after the first `with(_:)`
/// of any handler, further calls do nothing.
///
/// **NOTE**: You should not store this beyond the life of the event handler.
public final class SocketAckEmitter: NSObject {
    private weak var socket: SocketIOClient?
    private let ackNum: Int
    /// The server tracks acknowledgements per session, and a new session counts
    /// from 0 again: an answer given after a reconnect must not match an
    /// unrelated event there.
    private let session: UInt64
    private var sent = false
    /// Guards `sent`, held for a flip only. Shared, because every received event
    /// creates an emitter and hardly any two are answered at the same moment.
    private static let sentLock = NSLock()

    // MARK: Properties

    /// If true, this handler is expecting to be acked. Call `with(_: SocketData...)` to ack.
    public var expected: Bool {
        return ackNum != -1
    }

    // MARK: Initializers

    /// Creates a new `SocketAckEmitter`.
    ///
    /// - parameter socket: The socket for this emitter.
    /// - parameter ackNum: The ack number for this emitter.
    public init(socket: SocketIOClient, ackNum: Int) {
        self.socket = socket
        self.ackNum = ackNum
        self.session = ackNum == -1 ? 0 : socket.sessionGeneration
    }

    // MARK: Methods

    /// Call to ack receiving this event.
    ///
    /// If an error occurs trying to transform `items` into their socket representation, a `SocketClientEvent.error`
    /// will be emitted. The structure of the error data is `[ackNum, items, theError]`
    ///
    /// - parameter items: A variable number of items to send when acking.
    public func with(_ items: SocketData...) {
        send(items, binary: true)
    }

    /// Call to ack receiving this event.
    ///
    /// - parameter items: An array of items to send when acking. Use `[]` to send nothing.
    @objc
    public func with(_ items: [Any]) {
        send(encodable: items, binary: true)
    }

    internal func send(_ items: [SocketData], binary: Bool) {
        guard ackNum != -1, let socket = socket else { return }

        do {
            send(encodable: try items.map({ try $0.socketRepresentation() }), binary: binary)
        } catch {
            socket.handleClientEvent(.error, data: [ackNum, items, error])
        }
    }

    internal func send(encodable items: [Any], binary: Bool) {
        guard ackNum != -1, let socket = socket else { return }

        // A payload that cannot be sent leaves the acknowledgement open, so the
        // handler can still answer with another one.
        let payload: [Any]
        do {
            payload = try SocketPacket.jsonSafeEmitData(items, allowBinary: binary)
        } catch {
            return socket.handleClientEvent(.error, data: [ackNum, items, error])
        }
        Self.sentLock.lock()
        let isFirst = !sent
        sent = true
        Self.sentLock.unlock()
        guard isFirst else {
            return DefaultSocketLogger.Logger.log("Event \(ackNum) is already acknowledged", type: "SocketAckEmitter")
        }
        guard socket.sessionGeneration == session else {
            return socket.handleClientEvent(.error, data: ["Tried acknowledging an event of an earlier connection"])
        }
        if binary { socket.emitAck(ackNum, with: payload) }
        else { socket.emit(payload, ack: ackNum, binary: false, isAck: true, normalized: true) }
    }
}

extension SocketAckEmitter {
    /// A view into this emitter where emits do not check for binary data.
    ///
    /// Usage:
    ///
    /// ```swift
    /// ack.rawEmitView.with(myObject)
    /// ```
    ///
    /// **NOTE**: It is not safe to hold on to this view beyond the life of the socket.
    @objc
    public var rawEmitView: SocketRawAckView { SocketRawAckView(emitter: self) }
}

/// A class that represents an emit that will request an ack that has not yet been sent.
/// Call `timingOut(after:callback:)` to complete the emit
/// Example:
///
/// ```swift
/// socket.emitWithAck("myEvent").timingOut(after: 1) {data in
///     ...
/// }
/// ```
public final class OnAckCallback: NSObject {
    private let ackNumber: Int
    private let binary: Bool
    private let items: [Any]

    private weak var socket: SocketIOClient?

    init(ackNumber: Int, items: [Any], socket: SocketIOClient, binary: Bool = true) {
        self.ackNumber = ackNumber
        self.items = items
        self.socket = socket
        self.binary = binary
    }

    /// :nodoc:
    deinit {
        DefaultSocketLogger.Logger.log("OnAckCallback for \(ackNumber) being released", type: "OnAckCallback")
    }

    // MARK: Methods

    /// Completes an emitWithAck. If this isn't called, the emit never happens.
    ///
    /// - parameter seconds: The number of seconds before this emit times out if an ack hasn't been received.
    /// - parameter callback: The callback called when an ack is received, or when a timeout happens.
    ///                       To check for timeout, use `SocketAckStatus`'s `noAck` case.
    @objc
    public func timingOut(after seconds: Double, callback: @escaping AckCallback) {
        guard let socket = self.socket, ackNumber != -1 else { return }

        // Retained callback syntax shares retry ordering and per-attempt ACKs.
        // Adapt typed failures to its historical NO ACK sentinel at the boundary.
        if socket.enqueueRetriableIfActive(items, userAck: { error, data in
            callback(error == nil ? data : [SocketAckStatus.noAck.rawValue])
        }, attemptTimeout: seconds == 0 ? nil : seconds, binary: binary) { return }

        // The timer holds the ack number only, not the payload, and ends with
        // the acknowledgement. Like JS, a timed-out packet that is still
        // buffered is not sent later.
        let id = ackNumber
        let timer = seconds == 0 ? nil : DispatchWorkItem { [weak socket] in
            socket?.dropBufferedEmit(ack: id)
            socket?.ackHandlers.timeoutAck(id)
        }
        socket.ackHandlers.addAck(id, callback: callback, timer: timer)
        socket.emit(items, ack: id, binary: binary)

        guard let timer = timer, !timer.isCancelled else { return }

        socket.manager?.handleQueue.socketAsyncAfter(deadline: DispatchTime.now() + seconds, execute: timer)
    }

}
