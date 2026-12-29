import Foundation
import XCTest
@testable import SocketIO

/// A subclass with its own `connect()` that never calls super.
private final class SelfOpeningEngine: SocketEngine {
    override func connect() {
        engineQueue.socketAsync { self.client?.engineDidOpen(reason: "custom") }
    }
    override func disconnect(reason: String) {}
}

private final class ManualTransport: EngineWebSocketTransport {
    var onEvent: ((EngineWebSocketEvent) -> Void)?
    var isWritable = true
    var aborted = false
    func connect() {}
    func sendBatch(_ messages: [EngineWebSocketMessage], completion: @escaping (Result<Void, Error>) -> Void) { completion(.success(())) }
    func close(code: Int, reason: Data?) {}
    func abort() { aborted = true }
}

/// Reports the handshake before `connect()` returns.
private final class SynchronousEngine: SocketEngine {
    override func connect() { client?.engineDidOpen(reason: "custom") }
    override func disconnect(reason: String) {}
}

/// Attaches its own engine and never calls `super.connect()`.
private final class OwnEngineManager: SocketManager {
    override func connect() {
        engine = engine ?? MockEngine()
        engineDidOpen(reason: "custom")
    }
}

/// A custom engine that reports its close on its own queue.
private final class LateClosingEngine: NSObject, SocketEngineSpec {
    weak var client: SocketEngineClient?
    var closed: Bool = false
    var connected: Bool = true
    var connectParams: [String: Any]?
    var cookies: [HTTPCookie]?
    var engineQueue: DispatchQueue = DispatchQueue(label: "mock.engineQueue")
    var extraHeaders: [String: String]?
    var fastUpgrade: Bool = false
    var forcePolling: Bool = false
    var forceWebsockets: Bool = false
    var polling: Bool = false
    var probing: Bool = false
    var sid: String = "mock-sid"
    var socketPath: String = "/socket.io/"
    var urlPolling: URL = URL(string: "http://localhost/")!
    var urlWebSocket: URL = URL(string: "ws://localhost/")!

    var writable: Bool = true
    var hasPingExpired: Bool = false

    var sentPackets: [(String, [Data])] = []
    var onWrite: ((String, [Data]) -> Void)?

    required convenience init(client: SocketEngineClient, url: URL, options: [String: Any]?) {
        self.init()
        self.client = client
    }

    override init() {
        super.init()
    }

    var disconnectReasons: [String] = []

    func connect() {}
    func didError(reason: String) {}
    func disconnect(reason: String) { engineQueue.socketAsync { self.client?.engineDidClose(reason:reason) } }
    func doFastUpgrade() {}
    func flushWaitingForPostToWebSocket() {}
    func parseEngineData(_ data: Data) {}
    func parseEngineMessage(_ message: String) {}

    func write(_ msg: String,
               withType type: SocketEnginePacketType,
               withData data: [Data],
               completion: (() -> ())?) {
        sentPackets.append((msg, data))
        onWrite?(msg, data)
        completion?()
    }
}

private final class HandlerToken {
    weak var socket: SocketIOClient?
    init(_ socket: SocketIOClient) { self.socket = socket }
    deinit { socket?.off("other") }
}

/// Application code that disconnects, reconnects or removes handlers from inside
/// a callback, and engines whose callbacks arrive late.
final class SocketReentrancyTest: XCTestCase {
    private let queue = DispatchQueue(label: "reentrancy.handle")
    private let url = URL(string: "https://localhost")!

    func testASubclassWithItsOwnConnectOpensTheManager() {
        let manager = SocketManager(socketURL: url, config: [.handleQueue(queue)])
        let engine = SelfOpeningEngine(client: manager, url: url, config: manager.config)
        manager.engine = engine
        queue.sync { manager.defaultSocket.connect() }
        engine.engineQueue.sync {}
        queue.sync { XCTAssertEqual(manager.status, .connected) }
    }

    func testALateCloseOfACustomEngineDoesNotEndTheNextConnection() {
        let manager = SocketManager(socketURL: url, config: [.handleQueue(queue), .reconnects(false)])
        let engine = LateClosingEngine(client: manager, url: url, options: nil)
        manager.engine = engine
        let socket = manager.defaultSocket
        queue.sync { socket.connect() }
        engine.engineQueue.sync { engine.client?.engineDidOpen(reason:"a"); engine.client?.parseEngineMessage(#"0{"sid":"a"}"#) }
        queue.sync {
            XCTAssertEqual(socket.status, .connected)
            engine.engineQueue.suspend()
            socket.disconnect()
            socket.connect()
            engine.engineQueue.resume()
        }
        engine.engineQueue.sync { engine.client?.engineDidOpen(reason:"b"); engine.client?.parseEngineMessage(#"0{"sid":"b"}"#) }
        queue.sync {
            XCTAssertEqual(socket.status, .connected)
            XCTAssertEqual(socket.sid, "b")
        }
    }

    func testADisconnectListenerCanRejoinARefusedNamespace() throws {
        let manager = SocketManager(socketURL: url, config: [.handleQueue(queue)])
        let engine = MockEngine()
        manager.engine = engine
        let socket = manager.defaultSocket
        try queue.sync {
            manager.setTestStatus(.connected)
            socket.connect()
            socket.handlePacket(try manager.parseString(#"0{"sid":"a"}"#))
            socket.on(clientEvent: .disconnect) { [weak socket] _,_ in socket?.connect() }
            socket.handlePacket(try manager.parseString(#"4{"message":"refused"}"#))
            socket.handlePacket(try manager.parseString(#"0{"sid":"b"}"#))
            XCTAssertEqual(socket.sid, "b")
        }
    }

    func testAnOutgoingListenerThatSwitchesUsersStopsThePacket() throws {
        let manager = SocketManager(socketURL: url, config: [.handleQueue(queue)])
        let engine = MockEngine()
        manager.engine = engine
        let socket = manager.defaultSocket
        try queue.sync {
            manager.setTestStatus(.connected)
            manager.socket(forNamespace: "/other").connect()
            var results = [String]()
            socket.timeout(after: 10).emit("private", "old payload") { err, data in
                results.append(err == nil ? "success" : "failed")
            }
            socket.connect(withPayload: ["token":"old"])
            engine.sentPackets.removeAll()
            socket.addAnyOutgoingListener { [weak socket] _ in
                socket?.clearRecoveryState()
                socket?.disconnect()
                socket?.connect(withPayload: ["token":"new"])
            }
            socket.handlePacket(try manager.parseString(#"0{"sid":"a"}"#))
            XCTAssertFalse(engine.sentPackets.contains { $0.0.contains("old payload") })
        }
    }

    func testAConnectErrorListenerCanRetryAfterATimeout() {
        let manager = SocketManager(socketURL: url, config: [.handleQueue(queue), .forceWebsockets(true), .connectTimeout(0), .reconnects(false)])
        let engine = SocketEngine(client: manager, url: url, config: manager.config)
        manager.engine = engine
        let socket = manager.defaultSocket
        var transports: [ManualTransport] = []
        engine.webSocketTransportFactory = { _ in
            let t = ManualTransport()
            transports.append(t)
            return t
        }
        let done = expectation(description: "after retry")
        queue.sync {
            socket.once(clientEvent:.connectError) { [weak socket, weak manager] _,_ in
                manager?.connectTimeout = .infinity
                socket?.disconnect()
                socket?.connect()
                done.fulfill()
            }
            socket.connect()
        }
        wait(for: [done], timeout: 1)
        for _ in 0..<4 { queue.sync {}; engine.engineQueue.sync {} }
        XCTAssertEqual(transports.count, 2)
        XCTAssertFalse(transports[1].aborted)
        XCTAssertEqual(manager.status, .connecting)
    }

    func testAnOldOversizedPacketDoesNotCloseTheNewConnection() {
        let manager = SocketManager(socketURL: url, config: [.handleQueue(queue), .forceWebsockets(true), .reconnects(false), .bufferLimits(SocketBufferLimits(maximumUnparsedBytes: 32))])
        let engine = SocketEngine(client: manager, url: url, config: manager.config)
        manager.engine = engine
        let socket = manager.defaultSocket
        var transports: [ManualTransport] = []
        engine.webSocketTransportFactory = { _ in
            let t = ManualTransport()
            transports.append(t)
            return t
        }
        func settle() { for _ in 0..<4 { engine.engineQueue.sync {}; queue.sync {} } }
        queue.sync { socket.connect() }
        settle()
        engine.engineQueue.sync {
            transports[0].onEvent?(.opened(protocol: nil))
            transports[0].onEvent?(.message(.text(#"0{"sid":"a","upgrades":[],"pingInterval":25000,"pingTimeout":20000}"#)))
        }
        settle()
        engine.engineQueue.sync { transports[0].onEvent?(.message(.text(#"40{"sid":"a"}"#))) }
        settle()
        XCTAssertEqual(socket.status, .connected)
        queue.sync {
            engine.engineQueue.suspend()
            engine.engineQueue.socketAsync {
                transports[0].onEvent?(.message(.text(#"42["old","123456789012345678901234567890"]"#)))
            }
            socket.disconnect()
            socket.connect()
            engine.engineQueue.resume()
            engine.engineQueue.sync {}
        }
        settle()
        XCTAssertEqual(transports.count, 2)
        XCTAssertFalse(transports[1].aborted)
        XCTAssertEqual(manager.status, .connecting)
    }

    func testRemovingAHandlerMayReleaseAnObjectThatRemovesHandlers() {
        let manager = SocketManager(socketURL: url, config: [.handleQueue(queue)])
        let socket = manager.defaultSocket
        let done = expectation(description: "listener removed")
        queue.socketAsync {
            socket.on("other") { _,_ in }
            socket.on("first") { [token = HandlerToken(socket)] _,_ in _ = token }
            socket.off("first")
            done.fulfill()
        }
        wait(for: [done], timeout: 1)
    }

    func testEveryBufferedPacketOfARepeatedLegacyAckIsWithdrawn() {
        let manager = SocketManager(socketURL: url, config: [.handleQueue(queue)])
        let socket = manager.defaultSocket
        let engine = MockEngine()
        manager.engine = engine
        let done = expectation(description: "legacy ack")
        queue.sync {
            let ack = socket.emitWithAck("expiring")
            ack.timingOut(after: 0.02) { _ in done.fulfill() }
            ack.timingOut(after: 0.02) { _ in done.fulfill() }
        }
        wait(for: [done], timeout: 1)
        queue.sync {
            XCTAssertEqual(socket.testRetainedBuffers.sendPackets,0)
            socket.didConnect(toNamespace:"/",payload:["sid":"b"])
            XCTAssertEqual(engine.sentPackets.count,0)
        }
    }

    @MainActor
    func testAnAsyncAckAcceptsTheDeepestPermittedAnswer() async throws {
        let q = DispatchQueue(label: "reentrancy.ack")
        let manager = SocketManager(socketURL: URL(string:"https://localhost")!, config: [.handleQueue(q), .log(false)])
        let socket = manager.defaultSocket
        let engine = MockEngine()
        manager.engine = engine
        q.sync {
            manager.setTestStatus(.connected)
            socket.didConnect(toNamespace: "/", payload: ["sid":"a"])
            engine.onWrite = { [weak manager] _,_ in
                let n = 500
                manager?.parseEngineMessage("30[" + String(repeating:"[", count:n) + "0" + String(repeating:"]", count:n) + "]")
            }
        }
        let response = try await socket.timeout(after: 1).emitWithAck("echo")
        XCTAssertEqual(response.count, 1)
        withExtendedLifetime(manager) {}
    }

    /// Off `handleQueue` and while that queue is busy: what follows the call
    /// already belongs to the next identity.
    func testClearingTheRecoveryStateTakesEffectAtOnce() {
        let manager = SocketManager(socketURL: url, config: [.handleQueue(queue)])
        let engine = MockEngine()
        manager.engine = engine
        let socket = manager.defaultSocket
        socket._pid = "pid"
        socket._lastOffset = "offset"
        socket.emit("old")
        queue.suspend()
        socket.clearRecoveryState()
        socket.emit("new")
        XCTAssertNil(socket._pid)
        XCTAssertNil(socket._lastOffset)
        queue.resume()
        queue.sync {
            manager.setTestStatus(.connected)
            socket.didConnect(toNamespace: "/", payload: ["sid": "a"])
        }
        XCTAssertEqual(engine.sentPackets.map(\.0), [#"2["new"]"#])
    }

    func testASubclassMayOpenBeforeConnectReturns() {
        let manager = SocketManager(socketURL: url, config: [.handleQueue(queue)])
        let engine = SynchronousEngine(client: manager, url: url, config: manager.config)
        manager.engine = engine
        queue.sync { manager.defaultSocket.connect() }
        engine.engineQueue.sync {}
        queue.sync { XCTAssertEqual(manager.status, .connected) }
    }

    func testAManagerWithItsOwnConnectCanReopenAfterDisconnect() {
        let manager = OwnEngineManager(socketURL: url, config: [.handleQueue(queue), .reconnects(false)])
        for _ in 0..<2 {
            queue.sync { manager.connect() }
            queue.sync { XCTAssertEqual(manager.status, .connected) }
            queue.sync { manager.disconnect() }
            queue.sync { XCTAssertEqual(manager.status, .disconnected) }
        }
    }

    func testAManagerDisconnectFollowedByASocketConnectStartsAgain() {
        let manager = SocketManager(socketURL: url, config: [.handleQueue(queue), .forceWebsockets(true)])
        let engine = SocketEngine(client: manager, url: url, config: manager.config)
        manager.engine = engine
        let socket = manager.defaultSocket
        var transports = [ManualTransport]()
        engine.webSocketTransportFactory = { _ in
            transports.append(ManualTransport())
            return transports[transports.count - 1]
        }
        func settle() { for _ in 0..<4 { engine.engineQueue.sync {}; queue.sync {} } }
        func open(_ sid: String) {
            engine.engineQueue.sync {
                transports.last?.onEvent?(.opened(protocol: nil))
                transports.last?.onEvent?(.message(.text(#"0{"sid":"e","upgrades":[],"pingInterval":25000,"pingTimeout":20000}"#)))
            }
            settle()
            engine.engineQueue.sync { transports.last?.onEvent?(.message(.text("40{\"sid\":\"\(sid)\"}"))) }
            settle()
        }
        queue.sync { socket.connect() }
        settle(); open("a")
        var disconnects = 0
        queue.sync {
            socket.on(clientEvent: .disconnect) { _, _ in disconnects += 1 }
            manager.disconnect()
            socket.connect()
        }
        settle(); open("b")
        queue.sync {
            XCTAssertEqual(transports.count, 2)
            XCTAssertEqual(disconnects, 1)
            XCTAssertEqual(socket.status, .connected)
            XCTAssertEqual(socket.sid, "b")
            socket.disconnect()
        }
    }

    /// The server closes the whole connection for a DISCONNECT it does not expect.
    func testAnUnansweredNamespaceIsLeftOnceItsAnswerArrives() throws {
        let manager = SocketManager(socketURL: url, config: [.handleQueue(queue)])
        let engine = MockEngine()
        manager.engine = engine
        try queue.sync {
            manager.setTestStatus(.connected)
            manager.defaultSocket.connect()
            manager.defaultSocket.handlePacket(try manager.parseString(#"0{"sid":"root"}"#))
            let slow = manager.socket(forNamespace: "/slow")
            func wire() -> [String] { engine.sentPackets.map { $0.0 }.filter { $0.contains("/slow") } }
            slow.connect()
            slow.disconnect()
            XCTAssertEqual(wire(), ["0/slow,"])
            slow.handlePacket(try manager.parseString(#"0/slow,{"sid":"a"}"#))
            XCTAssertEqual(wire(), ["0/slow,", "1/slow,"])
            XCTAssertEqual(slow.status, .disconnected)

            // Left, joined again and left as the first answer's session: one DISCONNECT.
            engine.sentPackets.removeAll()
            slow.connect(); slow.disconnect(); slow.connect()
            slow.handlePacket(try manager.parseString(#"0/slow,{"sid":"b"}"#))
            slow.disconnect()
            slow.handlePacket(try manager.parseString(#"0/slow,{"sid":"c"}"#))
            XCTAssertEqual(wire(), ["0/slow,", "0/slow,", "1/slow,"])
        }
    }

    func testReleasingTheManagerSettlesCallersThatWaitWithoutATimeout() {
        var manager: SocketManager? = SocketManager(socketURL: url, config: [.handleQueue(queue)])
        let socket = manager!.defaultSocket
        let settled = expectation(description: "settled")
        settled.expectedFulfillmentCount = 2
        socket.emit("modern", ack: { error, _ in
            XCTAssertEqual(error as? SocketAckError, .disconnected)
            settled.fulfill()
        })
        socket.emitWithAck("legacy").timingOut(after: 0) { data in
            XCTAssertEqual(data.first as? String, SocketAckStatus.noAck.rawValue)
            settled.fulfill()
        }
        queue.sync {}
        manager = nil
        wait(for: [settled], timeout: 5)
    }
}
