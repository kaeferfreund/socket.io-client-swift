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

/// Leaves every write unfinished.
private final class HoldingEngine: SocketEngine {
    var written = [(String, (() -> ())?)]()
    var onWrite: ((String) -> Void)?
    override func write(_ msg: String, withType type: SocketEnginePacketType, withData data: [Data], completion: (() -> ())? = nil) {
        written.append((msg, completion))
        onWrite?(msg)
    }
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

    /// The server closes the whole connection for a DISCONNECT it does not expect
    /// and for a CONNECT to a namespace it has joined already.
    func testAnUnansweredNamespaceIsLeftOnceItsAnswerArrives() {
        let manager = SocketManager(socketURL: url, config: [.handleQueue(queue)])
        let engine = MockEngine()
        engine.holdsCompletions = true
        manager.engine = engine
        let slow = manager.socket(forNamespace: "/slow")
        func finishWrites() { queue.sync { engine.finishWrites() }; queue.sync {} }
        func receive(_ packet: String) { manager.parseEngineMessage(packet); queue.sync {} }
        func wire() -> [String] {
            defer { engine.sentPackets.removeAll() }
            return engine.sentPackets.map { $0.0 }.filter { $0.contains("/slow") }
        }
        queue.sync {
            manager.setTestStatus(.connected)
            manager.defaultSocket.connect()
            slow.connect()
            slow.disconnect()
            XCTAssertEqual(wire(), ["0/slow,"])
        }
        receive(#"0/slow,{"sid":"a"}"#)
        queue.sync {
            XCTAssertEqual(wire(), ["1/slow,"])
            XCTAssertEqual(slow.status, .disconnected)
        }
        finishWrites()
        queue.sync {
            // Joined again as someone else: the first answer is not theirs.
            slow.connect(withPayload: ["token": "old"])
            slow.disconnect()
            slow.connect(withPayload: ["token": "new"])
            slow.emit("private")
            XCTAssertEqual(wire(), [#"0/slow,{"token":"old"}"#])
        }
        receive(#"2/slow,["for-old"]"#)
        receive(#"0/slow,{"sid":"b"}"#)
        queue.sync {
            // The server would close the connection for both in one read.
            XCTAssertEqual(wire(), ["1/slow,"])
            XCTAssertEqual(slow.status, .connecting)
        }
        finishWrites()
        queue.sync {
            XCTAssertEqual(wire(), [#"0/slow,{"token":"new"}"#])
        }
        receive(#"0/slow,{"sid":"c"}"#)
        queue.sync {
            XCTAssertEqual(slow.sid, "c")
            XCTAssertEqual(wire(), [#"2/slow,["private"]"#])

            // Joined again as before: the answer on its way will do.
            slow.disconnect()
            slow.connect(); slow.disconnect(); slow.connect()
            XCTAssertEqual(wire(), ["1/slow,"])
        }
        finishWrites()
        queue.sync {
            slow.disconnect(); slow.connect()
            XCTAssertEqual(wire(), ["0/slow,"])
        }
        receive(#"0/slow,{"sid":"d"}"#)
        queue.sync {
            XCTAssertEqual(slow.sid, "d")
            XCTAssertEqual(wire(), [])
        }
    }

    /// An app that keeps trying must not push the second CONNECT back for good.
    func testRepeatedConnectsDoNotExtendTheWaitForAnAnswer() {
        for leaves in [false, true] {
            let manager = SocketManager(socketURL: url, config: [.handleQueue(queue), .connectTimeout(0.3)])
            let engine = MockEngine()
            manager.engine = engine
            let slow = manager.socket(forNamespace: "/slow")
            queue.sync {
                manager.setTestStatus(.connected)
                manager.defaultSocket.connect()
            }
            let start = DispatchTime.now().uptimeNanoseconds
            for _ in 0..<20 {
                queue.sync {
                    if leaves { slow.disconnect() }
                    slow.connect()
                }
                Thread.sleep(forTimeInterval: 0.05)
            }
            let written = queue.sync { engine.sentPackets.filter { $0.0 == "0/slow," }.count }
            XCTAssertGreaterThanOrEqual(written, 3, "leaves: \(leaves)")
            // Measured, because a busy machine sleeps longer than it was asked to.
            let elapsed = Double(DispatchTime.now().uptimeNanoseconds - start) / 1_000_000_000
            XCTAssertLessThanOrEqual(written, 2 + Int(elapsed / 0.3), "leaves: \(leaves)")
        }
    }

    /// Without a new request nothing is written again, but the next one is not held.
    func testAnOverdueAnswerDoesNotHoldTheNextConnect() {
        let manager = SocketManager(socketURL: url, config: [.handleQueue(queue), .connectTimeout(0.05)])
        let engine = MockEngine()
        manager.engine = engine
        let slow = manager.socket(forNamespace: "/slow")
        func written() -> Int { engine.sentPackets.filter { $0.0 == "0/slow," }.count }
        queue.sync {
            manager.setTestStatus(.connected)
            manager.defaultSocket.connect()
            slow.connect()
        }
        Thread.sleep(forTimeInterval: 0.2)
        queue.sync {
            XCTAssertEqual(written(), 1)
            slow.connect()
            XCTAssertEqual(written(), 2)
        }
        // An answer without a session ID ends the attempt as well.
        manager.parseEngineMessage("0/slow,")
        queue.sync {
            slow.connect()
            XCTAssertEqual(written(), 3)
        }
    }

    /// B joined without `connect()`. A is refused and connects again at once.
    func testAnInactiveNamespaceIsToldWhenTheManagerClosesForAnother() {
        let manager = SocketManager(socketURL: url, config: [.handleQueue(queue)])
        manager.engine = MockEngine()
        let refused = manager.defaultSocket, joined = manager.socket(forNamespace: "/b")
        var reasons = [String]()
        queue.sync {
            manager.setTestStatus(.connected)
            joined.joinNamespace()
            refused.on(clientEvent: .connectError) { [unowned refused] _, _ in refused.connect() }
            joined.on(clientEvent: .disconnect) { data, _ in reasons.append(data.first as? String ?? "") }
            refused.connect()
        }
        manager.parseEngineMessage(#"0/b,{"sid":"b"}"#)
        queue.sync { XCTAssertEqual(joined.status, .connected) }
        manager.parseEngineMessage(#"4{"message":"no"}"#)
        queue.sync {
            XCTAssertEqual(joined.status, .disconnected)
            XCTAssertEqual(reasons, ["io client disconnect"])
            XCTAssertEqual(refused.status, .connecting)
        }
    }

    /// Events of an unwanted session may still arrive after the app joined again.
    func testEventsOfAnAbandonedJoinDoNotReachTheNextSession() {
        let manager = SocketManager(socketURL: url, config: [.handleQueue(queue)])
        let engine = MockEngine()
        engine.holdsCompletions = true
        manager.engine = engine
        let slow = manager.socket(forNamespace: "/slow")
        var received = [String]()
        func finishWrites() { queue.sync { engine.finishWrites() }; queue.sync {} }
        func receive(_ packet: String) { manager.parseEngineMessage(packet); queue.sync {} }
        queue.sync {
            manager.setTestStatus(.connected)
            manager.defaultSocket.connect()
            slow.on("welcome") { data, _ in received += data as? [String] ?? [] }
            slow.connect()
            slow.disconnect()
        }
        receive(#"0/slow,{"sid":"a"}"#)
        queue.sync { slow.connect() }
        receive(#"2/slow,["welcome","a"]"#)
        finishWrites()
        receive(#"2/slow,["welcome","a"]"#)
        receive(#"0/slow,{"sid":"b"}"#)
        receive(#"2/slow,["welcome","b"]"#)
        XCTAssertEqual(received, ["b"])
    }

    /// `manager.disconnect(); socket.connect()` with a listener that cleans up.
    func testAConnectAfterAManagerDisconnectSurvivesACleanupListener() {
        let manager = SocketManager(socketURL: url, config: [.handleQueue(queue)])
        manager.engine = MockEngine()
        let socket = manager.defaultSocket
        queue.sync {
            manager.setTestStatus(.connected)
            socket.setTestStatus(.connected)
            socket.on(clientEvent: .disconnect) { [unowned socket] _, _ in socket.disconnect() }
            manager.disconnect()
            socket.connect()
            XCTAssertTrue(socket.active)
            XCTAssertEqual(socket.status, .connecting)
            XCTAssertEqual(manager.status, .connecting)
        }
    }

    /// The switch to an earlier attempt may still wait on the engine queue when a
    /// subclass has already opened the next one.
    func testAnEarlierPreparationDoesNotTakeBackTheAttemptOfASubclass() {
        let manager = SocketManager(socketURL: url, config: [.handleQueue(queue), .reconnects(false)])
        let engine = OpensAtOnceEngine(client: manager, url: url, config: manager.config)
        manager.engine = engine
        let socket = manager.defaultSocket
        engine.engineQueue.suspend()
        queue.sync { socket.connect(); socket.disconnect(); socket.connect() }
        queue.sync {}
        // After the switch to the first attempt, before the one to the second.
        engine.beforeSecondSwitch = { manager.parseEngineMessage(#"0{"sid":"b"}"#) }
        engine.engineQueue.resume()
        engine.engineQueue.sync {}
        queue.sync { XCTAssertEqual(socket.sid, "b") }
    }

    /// A subclass with its own `connect()` can fail before the engine queue has
    /// switched to the new attempt.
    func testAFailureFromInsideAnOwnConnectIsReported() {
        let manager = SocketManager(socketURL: url, config: [.handleQueue(queue), .reconnects(false)])
        let engine = FailingEngine(client: manager, url: url, config: manager.config)
        manager.engine = engine
        var errors = 0
        queue.sync {
            manager.defaultSocket.on(clientEvent: .connectError) { _, _ in errors += 1 }
            manager.defaultSocket.connect()
        }
        engine.engineQueue.sync {}
        queue.sync {
            XCTAssertEqual(errors, 1)
            XCTAssertEqual(manager.status, .notConnected)
        }
    }

    /// A server whose middleware never answers must not block the namespace for good.
    func testAnotherConnectFollowsWhenTheFirstIsNeverAnswered() {
        let manager = SocketManager(socketURL: url, config: [.handleQueue(queue), .connectTimeout(0.1)])
        let engine = MockEngine()
        manager.engine = engine
        let written = expectation(description: "second CONNECT")
        queue.sync {
            manager.setTestStatus(.connected)
            manager.defaultSocket.connect()
            let slow = manager.socket(forNamespace: "/slow")
            slow.connect(withPayload: ["token": "old"])
            slow.disconnect()
            engine.onWrite = { packet, _ in if packet.contains("new") { written.fulfill() } }
            slow.connect(withPayload: ["token": "new"])
        }
        wait(for: [written], timeout: 5)
    }

    /// A pong may come so late that the app has joined and left once more.
    func testAConfirmationOfAnEarlierLeaveDoesNotReleaseTheNextJoin() {
        let (manager, engine, slow) = makeOverdueNamespace()
        func connects() -> Int { engine.sentPackets.filter { $0.0.hasPrefix("0/slow,") }.count }
        func afterDeadline(_ check: @escaping () -> Void) {
            let done = expectation(description: "deadline")
            queue.socketAsyncAfter(deadline: .now() + 0.06) { check(); done.fulfill() }
            wait(for: [done], timeout: 5)
        }
        manager.parseEngineMessage(#"0/slow,{"sid":"one"}"#)
        queue.sync {
            engine.holdsCompletions = true
            slow.disconnect()
            slow.connect()
            XCTAssertEqual(connects(), 1)
        }
        afterDeadline { XCTAssertEqual(connects(), 2) }
        manager.parseEngineMessage(#"0/slow,{"sid":"two"}"#)
        queue.sync {
            XCTAssertEqual(slow.status, .connected)
            slow.disconnect()
            slow.connect()
            engine.finishWrites(1)
        }
        queue.sync { XCTAssertEqual(connects(), 2, "released by the first leave") }
        queue.sync { engine.finishWrites() }
        queue.sync { XCTAssertEqual(connects(), 3) }
    }

    /// A running request or upgrade keeps the DISCONNECT back. A CONNECT that a
    /// deadline adds meanwhile would travel with it.
    func testTheDeadlineOfALeaveStartsOnceTheDisconnectIsWritten() {
        let manager = SocketManager(socketURL: url, config: [.handleQueue(queue), .connectTimeout(0.05)])
        let engine = HoldingEngine(client: manager, url: url, options: nil)
        manager.engine = engine
        let slow = manager.socket(forNamespace: "/slow")
        queue.sync {
            manager.setTestStatus(.connected)
            manager.defaultSocket.connect()
            slow.connect()
        }
        manager.parseEngineMessage(#"0/slow,{"sid":"one"}"#)
        let waited = expectation(description: "longer than the deadline"), joined = expectation(description: "CONNECT")
        queue.sync {
            engine.written.removeAll()
            slow.disconnect()
            slow.connect()
            queue.socketAsyncAfter(deadline: .now() + 0.2) {
                XCTAssertEqual(engine.written.map { $0.0 }, ["1/slow,"])
                engine.onWrite = { if $0 == "0/slow," { joined.fulfill() } }
                engine.written[0].1?()
                waited.fulfill()
            }
        }
        wait(for: [waited, joined], timeout: 5)
    }

    func testAFailedAuthProviderWithdrawsTheWaitingConnect() {
        struct Refused: Error {}
        let manager = SocketManager(socketURL: url, config: [.handleQueue(queue)])
        let engine = MockEngine()
        manager.engine = engine
        let slow = manager.socket(forNamespace: "/slow")
        let failed = expectation(description: "provider failed")
        queue.sync {
            manager.setTestStatus(.connected)
            manager.defaultSocket.connect()
            slow.connect()
        }
        manager.parseEngineMessage(#"0/slow,{"sid":"one"}"#)
        queue.sync {
            engine.holdsCompletions = true
            engine.sentPackets.removeAll()
            slow.disconnect()
            slow.connect()
            slow.on(clientEvent: .error) { _, _ in failed.fulfill() }
            slow.setAuth { () async throws -> [String: Any]? in throw Refused() }
            slow.connect()
        }
        wait(for: [failed], timeout: 5)
        queue.sync { engine.finishWrites() }
        queue.sync {
            XCTAssertEqual(slow.status, .notConnected)
            XCTAssertEqual(engine.sentPackets.map { $0.0 }, ["1/slow,"])
        }
    }

    /// Two CONNECTs with different credentials are unanswered after the deadline.
    /// Neither an acceptance nor a refusal tells which one it is for.
    func testALateAnswerThatMayBeForOtherCredentialsIsNotUsed() {
        for answer in [#"0/slow,{"sid":"old"}"#, #"4/slow,{"message":"expired"}"#] {
            let (manager, engine, slow) = makeOverdueNamespace()
            var events = [String]()
            queue.sync {
                slow.on(clientEvent: .connect) { _, _ in events.append("connect") }
                slow.on(clientEvent: .connectError) { _, _ in events.append("connectError") }
                slow.on("welcome") { _, _ in events.append("welcome") }
                slow.connect(withPayload: ["token": "new"])
                slow.emit("private")
                XCTAssertEqual(engine.sentPackets.filter { $0.0.hasPrefix("0/slow,") }.count, 2)
            }
            manager.parseEngineMessage(#"2/slow,["welcome"]"#)
            manager.parseEngineMessage(answer)
            manager.parseEngineMessage(#"0/slow,{"sid":"new"}"#)
            queue.sync {}
            queue.sync {
                XCTAssertEqual(events, [], answer)
                XCTAssertEqual(engine.disconnectReasons, ["transport error"], answer)
                XCTAssertFalse(engine.sentPackets.contains { $0.0.contains("private") }, answer)
            }
        }
    }

    func testALateAnswerKeepsTheConnectionWhenItCannotBeWrong() {
        // The same request again: either answer is right.
        var (manager, engine, slow) = makeOverdueNamespace()
        queue.sync { slow.connect(withPayload: ["token": "old"]) }
        manager.parseEngineMessage(#"0/slow,{"sid":"one"}"#)
        queue.sync {
            XCTAssertEqual(slow.status, .connected)
            XCTAssertEqual(engine.disconnectReasons, [])
        }
        // Its second answer must not become the session of the next user.
        queue.sync {
            slow.disconnect()
            slow.connect(withPayload: ["token": "new"])
        }
        manager.parseEngineMessage(#"0/slow,{"sid":"two"}"#)
        queue.sync {
            XCTAssertNotEqual(slow.status, .connected)
            XCTAssertEqual(engine.disconnectReasons, ["transport error"])
        }

        // Nobody waits for the namespace any more.
        (manager, engine, slow) = makeOverdueNamespace()
        queue.sync {
            slow.connect(withPayload: ["token": "new"])
            slow.disconnect()
        }
        manager.parseEngineMessage(#"0/slow,{"sid":"old"}"#)
        queue.sync {
            XCTAssertNotEqual(slow.status, .connected)
            XCTAssertFalse(engine.sentPackets.contains { $0.0 == "1/slow," })
        }
        // The server is told once, when it owes no further answer.
        manager.parseEngineMessage(#"4/slow,{"message":"refused"}"#)
        queue.sync {}
        queue.sync {
            XCTAssertEqual(engine.sentPackets.filter { $0.0 == "1/slow," }.count, 1)
            slow.connect(withPayload: ["token": "third"])
        }
        manager.parseEngineMessage(#"0/slow,{"sid":"third"}"#)
        queue.sync {
            XCTAssertEqual(slow.status, .connected)
            XCTAssertEqual(engine.disconnectReasons, [])
        }

        // Both refused: nothing is open on the server and nothing uncertain left.
        (manager, engine, slow) = makeOverdueNamespace()
        queue.sync {
            slow.connect(withPayload: ["token": "new"])
            slow.disconnect()
        }
        for _ in 0..<2 { manager.parseEngineMessage(#"4/slow,{"message":"refused"}"#) }
        queue.sync { slow.connect(withPayload: ["token": "third"]) }
        manager.parseEngineMessage(#"0/slow,{"sid":"third"}"#)
        queue.sync {
            XCTAssertEqual(slow.status, .connected)
            XCTAssertEqual(engine.disconnectReasons, [])
            XCTAssertFalse(engine.sentPackets.contains { $0.0 == "1/slow," })
        }
    }

    /// `setAuth(new); connect(); emit()` while the earlier CONNECT is unanswered.
    func testAnAnswerThatOvertakesTheAuthProviderIsNotUsed() {
        let manager = SocketManager(socketURL: url, config: [.handleQueue(queue)])
        let engine = MockEngine()
        manager.engine = engine
        let slow = manager.socket(forNamespace: "/slow")
        var resolve: (([String: Any]?) -> Void)?
        queue.sync {
            manager.setTestStatus(.connected)
            manager.defaultSocket.connect()
            slow.connect(withPayload: ["token": "old"])
            engine.sentPackets.removeAll()
            slow.setAuth { resolve = $0 }
            slow.connect()
            slow.emit("private")
        }
        manager.parseEngineMessage(#"0/slow,{"sid":"old"}"#)
        queue.sync {
            XCTAssertNotEqual(slow.status, .connected)
            resolve?(["token": "new"])
        }
        queue.sync {}
        queue.sync { XCTAssertEqual(engine.sentPackets.map { $0.0 }, ["1/slow,", #"0/slow,{"token":"new"}"#]) }
        manager.parseEngineMessage(#"0/slow,{"sid":"new"}"#)
        queue.sync {
            XCTAssertEqual(slow.status, .connected)
            XCTAssertEqual(engine.sentPackets.last?.0, #"2/slow,["private"]"#)
        }
    }

    /// The same request was written twice. Only one of its two sessions can be
    /// left; the other would still receive the events of its rooms.
    func testTwoSessionsOfOneUserEndBeforeTheNextUserJoins() {
        for leavesFirst in [false, true] {
            let (manager, engine, slow) = makeOverdueNamespace()
            queue.sync { slow.connect(withPayload: ["token": "old"]) }
            manager.parseEngineMessage(#"0/slow,{"sid":"one"}"#)
            if leavesFirst {
                queue.sync {
                    engine.holdsCompletions = true
                    slow.disconnect()
                }
            }
            manager.parseEngineMessage(#"0/slow,{"sid":"two"}"#)
            queue.sync {
                XCTAssertEqual(engine.disconnectReasons, [])
                if !leavesFirst { slow.disconnect() }
                engine.finishWrites()
            }
            queue.sync { slow.connect(withPayload: ["token": "new"]) }
            queue.sync {}
            queue.sync {
                XCTAssertEqual(engine.disconnectReasons, ["transport error"], "leaves first: \(leavesFirst)")
                XCTAssertFalse(engine.sentPackets.contains { $0.0.contains("new") })
            }
        }
    }

    /// The second answer to an earlier request comes when the namespace is not
    /// joined and the auth provider of the next user works.
    func testAnAnswerThatIsLeftOverDoesNotJoinTheNextUser() {
        let (manager, engine, slow) = makeOverdueNamespace()
        queue.sync { slow.connect(withPayload: ["token": "old"]) }
        manager.parseEngineMessage(#"4/slow,{"message":"refused"}"#)
        queue.sync {
            slow.setAuth { _ in }
            slow.connect()
            slow.emit("private")
        }
        manager.parseEngineMessage(#"0/slow,{"sid":"old"}"#)
        queue.sync {
            XCTAssertNotEqual(slow.status, .connected)
            XCTAssertEqual(engine.disconnectReasons, ["transport error"])
        }
    }

    func testCredentialsThatDifferOnlyInNormalizationAreNotTheSame() {
        let (manager, engine, slow) = makeOverdueNamespace()
        queue.sync {
            slow.disconnect()
            slow.connect(withPayload: ["token": "\u{e9}"])
        }
        manager.parseEngineMessage(#"0/slow,{"sid":"old"}"#)
        XCTAssertEqual(queue.sync { engine.disconnectReasons }, ["transport error"])

        let manager2 = SocketManager(socketURL: url, config: [.handleQueue(queue)])
        let engine2 = MockEngine()
        manager2.engine = engine2
        let other = manager2.socket(forNamespace: "/slow")
        queue.sync {
            manager2.setTestStatus(.connected)
            manager2.defaultSocket.connect()
            other.connect(withPayload: ["token": "\u{e9}"])
            other.connect(withPayload: ["token": "e\u{301}"])
        }
        manager2.parseEngineMessage(#"0/slow,{"sid":"composed"}"#)
        XCTAssertNotEqual(queue.sync { other.status }, .connected)
    }

    func testANewConnectionUsesThePayloadGivenToTheManager() {
        let manager = OwnEngineManager(socketURL: url, config: [.handleQueue(queue), .reconnectWait(0)])
        let slow = manager.socket(forNamespace: "/slow")
        let rejoined = expectation(description: "joined again")
        queue.sync {
            manager.defaultSocket.connect()
            slow.connect(withPayload: ["token": "old"])
        }
        queue.sync {}
        queue.sync {
            manager.connectSocket(slow, withPayload: ["token": "new"])
            (manager.engine as? MockEngine)?.onWrite = { packet, _ in
                guard packet.hasPrefix("0/slow,") else { return }
                XCTAssertEqual(packet, #"0/slow,{"token":"new"}"#)
                rejoined.fulfill()
            }
        }
        manager.engineDidClose(reason: "transport error")
        wait(for: [rejoined], timeout: 5)

        // The same after the server has accepted it.
        manager.parseEngineMessage(#"0/slow,{"sid":"new"}"#)
        let again = expectation(description: "joined after a drop")
        queue.sync {
            XCTAssertEqual(slow.status, .connected)
            (manager.engine as? MockEngine)?.onWrite = { packet, _ in
                guard packet.hasPrefix("0/slow,") else { return }
                XCTAssertEqual(packet, #"0/slow,{"token":"new"}"#)
                again.fulfill()
            }
        }
        manager.engineDidClose(reason: "transport error")
        wait(for: [again], timeout: 5)
    }

    /// A view that is torn down late still holds the socket it has replaced.
    func testALateDisconnectOfAReplacedSocketDoesNotEndItsSuccessor() {
        for wasConnected in [false, true] {
            for removes in [false, true] {
                let manager = SocketManager(socketURL: url, config: [.handleQueue(queue)])
                let engine = MockEngine()
                manager.engine = engine
                let old = manager.socket(forNamespace: "/slow")
                queue.sync {
                    manager.setTestStatus(.connected)
                    manager.defaultSocket.connect()
                    old.connect(withPayload: ["token": "old"])
                }
                if wasConnected { manager.parseEngineMessage(#"0/slow,{"sid":"old"}"#) }
                let fresh = queue.sync { () -> SocketIOClient in
                    manager.disconnectSocket(old)
                    let fresh = manager.socket(forNamespace: "/slow")
                    fresh.connect(withPayload: ["token": "new"])
                    if removes { manager.disconnectSocket(old) } else { old.disconnect() }
                    return fresh
                }
                if !wasConnected { manager.parseEngineMessage(#"0/slow,{"sid":"old"}"#) }
                queue.sync {}
                queue.sync {
                    XCTAssertEqual(engine.sentPackets.last?.0, #"0/slow,{"token":"new"}"#,
                                   "connected: \(wasConnected), removes: \(removes)")
                    // Once more while the CONNECT is on its way.
                    if removes { manager.disconnectSocket(old) } else { old.disconnect() }
                }
                manager.parseEngineMessage(#"0/slow,{"sid":"new"}"#)
                queue.sync {
                    XCTAssertEqual(fresh.status, .connected, "connected: \(wasConnected), removes: \(removes)")
                    XCTAssertEqual(engine.sentPackets.filter { $0.0 == "1/slow," }.count, 1)
                    XCTAssertTrue(manager.nsps["/slow"] === fresh)
                    old.disconnect()
                    XCTAssertEqual(fresh.status, .connected)
                }
            }
        }
    }

    /// The successor exists already, but has not asked to join yet.
    func testDisconnectingAReplacedSocketStillWithdrawsItsOwnJoin() {
        let manager = SocketManager(socketURL: url, config: [.handleQueue(queue)])
        let engine = MockEngine()
        manager.engine = engine
        let old = manager.socket(forNamespace: "/slow")
        queue.sync {
            manager.setTestStatus(.connected)
            manager.defaultSocket.connect()
            old.connect(withPayload: ["token": "old"])
            manager.removeSocket(old)
            _ = manager.socket(forNamespace: "/slow")
            old.disconnect()
        }
        manager.parseEngineMessage(#"0/slow,{"sid":"old"}"#)
        queue.sync { XCTAssertEqual(engine.sentPackets.last?.0, "1/slow,") }
    }

    /// The same request was written twice; the server accepted one only.
    func testARefusalAfterAnAcceptedConnectAlsoEndsTheSessionOnTheServer() {
        let (manager, engine, slow) = makeOverdueNamespace()
        queue.sync { slow.connect(withPayload: ["token": "old"]) }
        manager.parseEngineMessage(#"0/slow,{"sid":"one"}"#)
        queue.sync { engine.holdsCompletions = true }
        manager.parseEngineMessage(#"4/slow,{"message":"used"}"#)
        queue.sync {
            XCTAssertNotEqual(slow.status, .connected)
            XCTAssertEqual(engine.sentPackets.filter { $0.0 == "1/slow," }.count, 1)
            slow.connect(withPayload: ["token": "new"])
            XCTAssertFalse(engine.sentPackets.contains { $0.0.contains("new") })
            engine.finishWrites()
        }
        queue.sync {}
        manager.parseEngineMessage(#"0/slow,{"sid":"two"}"#)
        queue.sync {
            XCTAssertEqual(slow.status, .connected)
            XCTAssertEqual(engine.disconnectReasons, [])
        }
    }

    func testRemovingAPendingAuthProviderKeepsTheLatestPayload() {
        let manager = SocketManager(socketURL: url, config: [.handleQueue(queue)])
        let engine = MockEngine()
        manager.engine = engine
        let slow = manager.socket(forNamespace: "/slow")
        queue.sync {
            manager.setTestStatus(.connected)
            manager.defaultSocket.connect()
            slow.setAuth { _ in }
            slow.connect(withPayload: ["token": "old"])
            manager.connectSocket(slow, withPayload: ["token": "new"])
            slow.clearAuth()
            XCTAssertEqual(engine.sentPackets.last?.0, #"0/slow,{"token":"new"}"#)
        }
    }

    func testAListenerCanConnectAgainWhenTheAuthProviderFails() {
        struct Refused: Error {}
        let manager = SocketManager(socketURL: url, config: [.handleQueue(queue)])
        let engine = MockEngine()
        manager.engine = engine
        let slow = manager.socket(forNamespace: "/slow")
        let retried = expectation(description: "connected without the provider")
        queue.sync {
            manager.setTestStatus(.connected)
            manager.defaultSocket.connect()
            slow.setAuth { () async throws -> [String: Any]? in throw Refused() }
            slow.on(clientEvent: .statusChange) { [unowned slow] _, _ in
                guard slow.status == .notConnected else { return }
                slow.clearAuth()
                slow.connect()
                retried.fulfill()
            }
            slow.connect()
        }
        wait(for: [retried], timeout: 5)
        manager.parseEngineMessage(#"0/slow,{"sid":"one"}"#)
        queue.sync { XCTAssertEqual(slow.status, .connected) }
    }

    func testAManagerWithItsOwnConnectReceivesAgainAfterALateAnswer() {
        let manager = OwnEngineManager(socketURL: url, config: [.handleQueue(queue), .reconnectWait(0), .connectTimeout(0.05)])
        let slow = manager.socket(forNamespace: "/slow")
        let written = expectation(description: "second CONNECT")
        queue.sync {
            manager.defaultSocket.connect()
            slow.connect(withPayload: ["token": "old"])
        }
        queue.sync {}
        queue.sync {
            (manager.engine as? MockEngine)?.onWrite = { packet, _ in if packet.contains("new") { written.fulfill() } }
            slow.connect(withPayload: ["token": "new"])
        }
        wait(for: [written], timeout: 5)
        manager.parseEngineMessage(#"0/slow,{"sid":"old"}"#)
        let rejoined = expectation(description: "joined again")
        queue.sync {
            (manager.engine as? MockEngine)?.onWrite = { packet, _ in if packet.contains("new") { rejoined.fulfill() } }
        }
        manager.engineDidClose(reason: "transport error")
        wait(for: [rejoined], timeout: 5)
        manager.parseEngineMessage(#"0/slow,{"sid":"new"}"#)
        queue.sync { XCTAssertEqual(slow.status, .connected) }
    }

    /// The CONNECT with the token "old" has waited longer than `connectTimeout`.
    private func makeOverdueNamespace() -> (SocketManager, MockEngine, SocketIOClient) {
        let manager = SocketManager(socketURL: url, config: [.handleQueue(queue), .connectTimeout(0.05)])
        let engine = MockEngine()
        manager.engine = engine
        let slow = manager.socket(forNamespace: "/slow")
        let overdue = expectation(description: "deadline")
        queue.sync {
            manager.setTestStatus(.connected)
            manager.defaultSocket.connect()
            engine.onWrite = { packet, _ in if packet.contains("probe") { overdue.fulfill() } }
            slow.connect(withPayload: ["token": "old"])
            // Scheduled after the deadline of the CONNECT, on the same queue.
            queue.socketAsyncAfter(deadline: .now() + 0.06) { engine.send("probe", withData: []) }
        }
        wait(for: [overdue], timeout: 5)
        return (manager, engine, slow)
    }

    /// An emit on any thread may find the heartbeat expired just as a late ping
    /// renews it. Without a common lock this left about one engine in 200 expired
    /// but open.
    func testAPingThatRacesTheExpiryCheckNeverLeavesTheEngineStuck() {
        let manager = SocketManager(socketURL: url, config: [.handleQueue(queue), .forceWebsockets(true)])
        let engine = SocketEngine(client: manager, url: url, config: manager.config)
        let transports = SocketUncheckedSendableBox(NSMutableArray())
        engine.webSocketTransportFactory = { _ in
            let transport = ManualTransport()
            transports.value.add(transport)
            return transport
        }
        let end = Date(timeIntervalSinceNow: 1.5)
        while Date() < end {
            engine.connect()
            engine.engineQueue.sync {
                let transport = transports.value.lastObject as? ManualTransport
                transport?.onEvent?(.opened(protocol: nil))
                transport?.onEvent?(.message(.text(#"0{"sid":"e","upgrades":[],"pingInterval":25000,"pingTimeout":20000}"#)))
                transports.value.removeAllObjects()
                let late = engine.heartbeatNow() + .seconds(3600)
                engine.heartbeatNow = { late }
            }
            let before = Int.random(in: 0..<400), after = Int.random(in: 0..<400)
            engine.engineQueue.socketAsync {
                for _ in 0..<before { _ = engine.closed }
                engine.parseEngineMessage("2")
            }
            for _ in 0..<after { _ = engine.closed }
            let expired = engine.hasPingExpired
            engine.engineQueue.sync {}
            engine.engineQueue.sync {}
            XCTAssertFalse(expired && !engine.closed && engine.hasPingExpired)
            engine.disconnect(reason: "next")
            engine.engineQueue.sync { engine.heartbeatNow = { .now() } }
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

private final class OwnSyncOpenAsyncClose: SocketEngine {
    override func connect() { client?.engineDidOpen(reason: "custom") }
    override func disconnect(reason: String) {
        engineQueue.socketAsync { self.client?.engineDidClose(reason: reason) }
    }
    override func write(_ msg: String, withType type: SocketEnginePacketType, withData data: [Data], completion: (() -> ())? = nil) { completion?() }
}

extension SocketReentrancyTest {
    func testAcknowledgedEmitsOfThePreviousIdentityAreNotSent() {
        let manager = SocketManager(socketURL: url, config: [.handleQueue(queue)])
        let engine = MockEngine()
        manager.engine = engine
        let socket = manager.defaultSocket
        var replies = [String]()
        queue.suspend()
        socket.emit("secret-old-plain", ack: { e,_ in replies.append(String(describing: e)) })
        socket.timeout(after: 10).emit("secret-old-timed") { e,_ in replies.append(String(describing: e)) }
        socket.clearRecoveryState()
        socket.emit("new")
        queue.resume()
        queue.sync {
            manager.setTestStatus(.connected)
            socket.didConnect(toNamespace: "/", payload: ["sid": "new"])
            XCTAssertEqual(engine.sentPackets.map(\.0), [#"2["new"]"#])
            XCTAssertEqual(socket.ackHandlers.pendingTimedAckIDs, [])
        }
    }

    func testEveryLateCloseOfACustomEngineIsIgnored() {
        let manager = SocketManager(socketURL: url, config: [.handleQueue(queue), .reconnects(false)])
        let engine = LateClosingEngine(client: manager, url: url, options: nil)
        manager.engine = engine
        let socket = manager.defaultSocket
        queue.sync { socket.connect() }
        engine.engineQueue.sync { engine.client?.engineDidOpen(reason:"a"); engine.client?.parseEngineMessage(#"0{"sid":"a"}"#) }
        queue.sync {
            XCTAssertEqual(socket.status, .connected)
            engine.engineQueue.suspend()
            for _ in 0..<2 { socket.disconnect(); socket.connect() }
            engine.engineQueue.resume()
        }
        engine.engineQueue.sync { engine.client?.engineDidOpen(reason:"c"); engine.client?.parseEngineMessage(#"0{"sid":"c"}"#) }
        queue.sync {
            XCTAssertEqual(socket.status, .connected)
            XCTAssertEqual(socket.sid, "c")
        }
    }

    func testALateCloseOfASubclassThatOpensAtOnceIsIgnored() {
        let manager = SocketManager(socketURL: url, config: [.handleQueue(queue), .reconnects(false)])
        let engine = OwnSyncOpenAsyncClose(client: manager, url: url, config: manager.config)
        manager.engine = engine
        let socket = manager.defaultSocket
        queue.sync { socket.connect() }
        engine.engineQueue.sync { engine.client?.parseEngineMessage(#"0{"sid":"a"}"#) }
        queue.sync {
            XCTAssertEqual(socket.status, .connected)
            engine.engineQueue.suspend()
            socket.disconnect(); socket.connect()
            engine.engineQueue.resume()
        }
        engine.engineQueue.sync { engine.client?.parseEngineMessage(#"0{"sid":"b"}"#) }
        queue.sync {
            XCTAssertEqual(manager.status, .connected)
            XCTAssertEqual(socket.status, .connected)
            XCTAssertEqual(socket.sid, "b")
        }
    }

    func testRemovingAnUnansweredNamespaceAndJoiningAgainKeepsTheConnection() throws { try checkRejoin(removing: true) }
    func testJoiningAgainBeforeALateAnswerKeepsTheConnection() throws { try checkRejoin(removing: false) }
    private func checkRejoin(removing: Bool) throws {
        let server = try TestServerProcess.start()
        defer { server.stop() }
        let manager = SocketManager(socketURL: URL(string: "http://127.0.0.1:\(server.port)")!,
                                    config: [.handleQueue(queue), .reconnects(false), .forceWebsockets(true)])
        let root = manager.defaultSocket
        let slow = manager.socket(forNamespace: "/slow")
        let begin = expectation(description: "began")
        let ended = expectation(description: "finished")
        queue.sync {
            root.on(clientEvent: .disconnect) { data,_ in XCTFail("root lost \(data)"); ended.fulfill() }
            root.on(clientEvent: .connect) { _, _ in
                slow.connect(withPayload: ["token": "old"])
                if removing { manager.disconnectSocket(slow) } else { slow.disconnect() }
                begin.fulfill()
                if !removing {
                    usleep(650_000)
                    slow.connect(withPayload: ["token": "new"])
                }
            }
            root.connect()
        }
        wait(for: [begin], timeout: 5)
        if removing {
            usleep(750_000)
            queue.sync {
                let fresh = manager.socket(forNamespace: "/slow")
                fresh.on(clientEvent: .connect) { _,_ in ended.fulfill() }
                fresh.connect(withPayload: ["token": "new"])
            }
        } else {
            queue.socketAsyncAfter(deadline: .now()+2.0) { if root.status == .connected { ended.fulfill() } }
        }
        wait(for: [ended],timeout: 4)
        queue.sync {
            XCTAssertEqual(root.status, .connected)
            root.removeAllHandlers()
            manager.disconnect()
        }
    }
}

extension SocketReentrancyTest {
    /// The server always takes longer than the app waits, which retries with a
    /// fresh token each time. The other namespaces must not pay for that again and
    /// again: at most one new connection.
    func testRetriesWithFreshTokensDoNotKeepReconnecting() throws {
        let server = try TestServerProcess.start()
        defer { server.stop() }
        let manager = SocketManager(socketURL: URL(string: "http://127.0.0.1:\(server.port)")!,
                                    config: [.handleQueue(queue), .reconnectWait(0), .forceWebsockets(true)])
        let root = manager.defaultSocket
        let review = manager.socket(forNamespace: "/review")
        let connected = expectation(description: "connected once the app has more patience")
        var attempts = 0, drops = 0
        func attempt() {
            attempts += 1
            review.connect(withPayload: ["token": "fresh \(attempts)"], timeoutAfter: attempts < 8 ? 0.5 : 5) { attempt() }
        }
        queue.sync {
            root.on(clientEvent: .disconnect) { _, _ in drops += 1 }
            root.once(clientEvent: .connect) { _, _ in
                manager.connectTimeout = 0.4
                attempt()
            }
            review.on(clientEvent: .connect) { _, _ in connected.fulfill() }
            root.connect()
        }
        wait(for: [connected], timeout: 20)
        queue.sync {
            XCTAssertLessThanOrEqual(drops, 1, "after \(attempts) attempts")
            root.removeAllHandlers()
            manager.disconnect()
        }
    }

    /// The server accepts "old" after the client has given up waiting for it.
    func testAUserSwitchAfterTheDeadlineReachesOnlyTheNewSession() throws {
        let server = try TestServerProcess.start()
        defer { server.stop() }
        let manager = SocketManager(socketURL: URL(string: "http://127.0.0.1:\(server.port)")!,
                                    config: [.handleQueue(queue), .reconnectWait(0), .forceWebsockets(true)])
        let root = manager.defaultSocket
        let review = manager.socket(forNamespace: "/review")
        let done = expectation(description: "server saw event")
        queue.sync {
            root.on("observed") { data, _ in
                XCTAssertEqual(data.prefix(2).map { "\($0)" }, ["new", "secret-for-new"])
                done.fulfill()
            }
            root.once(clientEvent: .connect) { _, _ in
                manager.connectTimeout = 0.05
                review.connect(withPayload: ["token": "old"])
                review.disconnect()
                review.connect(withPayload: ["token": "new"])
                review.emit("private", "secret-for-new")
                manager.connectTimeout = 20
            }
            root.connect()
        }
        wait(for: [done], timeout: 10)
        queue.sync {
            root.removeAllHandlers()
            manager.disconnect()
        }
    }

    func testJoiningAgainUsesTheNewCredentials() throws {
        let server = try TestServerProcess.start()
        defer { server.stop() }
        let manager = SocketManager(socketURL: URL(string: "http://127.0.0.1:\(server.port)")!,
                                    config: [.handleQueue(queue), .reconnects(false), .forceWebsockets(true)])
        let root = manager.defaultSocket
        let slow = manager.socket(forNamespace: "/review")
        let done = expectation(description: "server saw event")
        queue.sync {
            root.on("observed") { data,_ in
                XCTAssertEqual(data.first as? String, "new", "\(data)")
                done.fulfill()
            }
            root.on(clientEvent: .connect) { _,_ in
                slow.connect(withPayload: ["token":"old"])
                slow.clearRecoveryState()
                slow.disconnect()
                slow.connect(withPayload: ["token":"new"])
                slow.emit("private", "secret-for-new")
            }
            root.connect()
        }
        wait(for:[done], timeout: 4)
        queue.sync {
            root.removeAllHandlers()
            manager.disconnect()
        }
    }

    func testARemovedNamespaceSettlesItsCallers() {
        for disconnects in [true, false] {
            var manager: SocketManager? = SocketManager(socketURL: url, config: [.handleQueue(queue)])
            let socket = manager!.defaultSocket
            var replies = [String]()
            queue.sync {
                socket.emitWithAck("legacy").timingOut(after: 0) { _ in replies.append("legacy") }
                socket.timeout(after: .infinity).emit("modern") { _, _ in replies.append("modern") }
                if disconnects { manager?.disconnectSocket(socket) } else { manager?.removeSocket(socket) }
                manager = nil
            }
            queue.sync {
                XCTAssertNil(socket.manager)
                XCTAssertEqual(replies.count, 2, "disconnects: \(disconnects)")
                XCTAssertEqual(socket.ackHandlers.pendingTimedAckIDs, [])
            }
        }
    }

    func testAManagerRestartDoesNotRejoinAPendingNamespace() {
        let manager = SocketManager(socketURL:url,config:[.handleQueue(queue), .reconnects(false)])
        let engine = LateClosingEngine(client: manager, url: url, options: nil)
        manager.engine = engine
        let socket = manager.defaultSocket
        let slow = manager.socket(forNamespace:"/slow")
        queue.sync { socket.connect() }
        engine.engineQueue.sync { engine.client?.engineDidOpen(reason:"a"); engine.client?.parseEngineMessage(#"0{"sid":"a"}"#) }
        queue.sync {
            XCTAssertEqual(socket.status,.connected)
            slow.connect(withPayload: ["user":"old"])
            engine.sentPackets.removeAll()
            engine.engineQueue.suspend()
            manager.disconnect()
            socket.connect(withPayload: ["user":"new"])
            engine.engineQueue.resume()
        }
        engine.engineQueue.sync { engine.client?.engineDidOpen(reason:"b"); engine.client?.parseEngineMessage(#"0{"sid":"b"}"#) }
        queue.sync {
            XCTAssertEqual(socket.status,.connected)
            XCTAssertEqual(slow.status,.disconnected)
            XCTAssertFalse(engine.sentPackets.contains { $0.0.contains("old") }, "\(engine.sentPackets)")
        }
    }
}

extension SocketReentrancyTest {
    @MainActor
    func testAnAsyncAckAcceptsTheDeepestPermittedAnswerWithLogging() async throws {
        let q = DispatchQueue(label: "reentrancy.ack")
        let manager = SocketManager(socketURL: URL(string:"https://localhost")!, config: [.handleQueue(q), .log(true)])
        let socket = manager.defaultSocket
        let engine = MockEngine()
        manager.engine = engine
        q.sync {
            manager.setTestStatus(.connected)
            socket.didConnect(toNamespace: "/", payload: ["sid":"a"])
            engine.onWrite = { [weak manager] _,_ in
                let n = 510
                manager?.parseEngineMessage("30[" + String(repeating:"[", count:n) + "0" + String(repeating:"]", count:n) + "]")
            }
        }
        let response = try await socket.timeout(after: 1).emitWithAck("echo")
        XCTAssertEqual(response.count, 1)
        withExtendedLifetime(manager) {}
    }
    @MainActor
    func testAnAsyncAckAcceptsTheDeepestPermittedDictionary() async throws {
        let q = DispatchQueue(label: "reentrancy.ack")
        let manager = SocketManager(socketURL: URL(string:"https://localhost")!, config: [.handleQueue(q), .log(false)])
        let socket = manager.defaultSocket
        let engine = MockEngine()
        manager.engine = engine
        q.sync {
            manager.setTestStatus(.connected)
            socket.didConnect(toNamespace: "/", payload: ["sid":"a"])
            engine.onWrite = { [weak manager] _,_ in
                let n = 510
                manager?.parseEngineMessage("30[" + String(repeating:"{\"x\":", count:n) + "0" + String(repeating:"}", count:n) + "]")
            }
        }
        let response = try await socket.timeout(after: 1).emitWithAck("echo")
        XCTAssertEqual(response.count, 1)
        withExtendedLifetime(manager) {}
    }
}
extension SocketReentrancyTest {
    @MainActor
    func testAnAsyncAckKeepsCanonicallyEquivalentKeys() async throws {
        let q = DispatchQueue(label: "reentrancy.ack")
        let manager = SocketManager(socketURL: URL(string:"https://localhost")!, config: [.handleQueue(q), .log(false)])
        let socket = manager.defaultSocket
        let engine = MockEngine()
        manager.engine = engine
        q.sync {
            manager.setTestStatus(.connected)
            socket.didConnect(toNamespace: "/", payload: ["sid":"a"])
            engine.onWrite = { [weak manager] _,_ in
                manager?.parseEngineMessage(#"30[{"\u00e9":1,"e\u0301":2}]"#)
            }
        }
        let response = try await socket.timeout(after: 1).emitWithAck("echo")
        XCTAssertEqual(response.count, 1)
        withExtendedLifetime(manager) {}
    }
    func testAStoppedPacketSettlesItsLegacyAck() throws {
        let manager = SocketManager(socketURL: url, config: [.handleQueue(queue)])
        let engine = MockEngine()
        manager.engine = engine
        let socket = manager.defaultSocket
        var results = [String]()
        try queue.sync {
            manager.setTestStatus(.connected)
            manager.socket(forNamespace: "/other").connect()
            socket.connect(withPayload: ["token":"old"])
            socket.handlePacket(try manager.parseString(#"0{"sid":"a"}"#))
            socket.addAnyOutgoingListener { [weak socket] _ in
                socket?.clearRecoveryState()
                socket?.disconnect()
                socket?.connect(withPayload: ["token":"new"])
            }
            socket.emitWithAck("private","old payload").timingOut(after: 0) { data in results.append(data.first as? String ?? "none") }
            socket.handlePacket(try manager.parseString(#"0{"sid":"b"}"#))
        }
        queue.sync {
            XCTAssertFalse(engine.sentPackets.contains { $0.0.contains("old payload") })
            XCTAssertEqual(results, ["NO ACK"])
            socket.handleAck(0,data:["new session"])
            XCTAssertEqual(results, ["NO ACK"])
        }
    }
}

extension SocketReentrancyTest {
    func testANativeManagerRestartDoesNotRejoinAPendingNamespace() throws {
        let server = try TestServerProcess.start()
        defer { server.stop() }
        let manager = SocketManager(socketURL: URL(string: "http://127.0.0.1:\(server.port)")!,
                                    config: [.handleQueue(queue), .reconnects(false), .forceWebsockets(true)])
        let root = manager.defaultSocket
        let slow = manager.socket(forNamespace: "/review")
        let done = expectation(description: "server saw event")
        done.isInverted = true
        let second = expectation(description: "reconnected")
        var disconnects = 0
        var opened = 0
        queue.sync {
            root.on("observed") { data,_ in
                XCTFail("pending namespace rejoined: \(data)")
                done.fulfill()
            }
            slow.on(clientEvent: .disconnect) { _,_ in disconnects += 1 }
            slow.on(clientEvent: .connect) { _,_ in slow.emit("private","from-new-connection") }
            root.on(clientEvent: .connect) { _,_ in
                opened += 1
                guard opened == 1 else { second.fulfill(); return }
                slow.connect(withPayload: ["token":"old"])
                manager.disconnect()
                root.connect(withPayload: ["token":"new"])
            }
            root.connect()
        }
        wait(for:[second,done], timeout: 1.1)
        queue.sync {
            XCTAssertEqual(disconnects,1)
            XCTAssertEqual(slow.status,.disconnected)
            root.removeAllHandlers()
            slow.removeAllHandlers()
            manager.disconnect()
        }
    }
}

extension SocketReentrancyTest {
    /// The server handles a DISCONNECT one turn after reading it, so a CONNECT
    /// that arrives together with it ends the connection for every namespace.
    /// The proxy delivers what the client sends within 150 ms in one piece.
    func testLeavingAndJoiningAtOnceKeepsTheOtherNamespaces() throws {
        let server = try TestServerProcess.start()
        defer { server.stop() }
        let proxy = try TestServerProcess.start(serverScript: "held-packets-proxy.mjs",
                                                extraEnvironment: ["UPSTREAM_PORT": String(server.port)])
        defer { proxy.stop() }
        let manager = SocketManager(socketURL: URL(string: "http://127.0.0.1:\(proxy.port)")!,
                                    config: [.handleQueue(queue), .reconnects(false), .forceWebsockets(true)])
        let root = manager.defaultSocket, other = manager.socket(forNamespace: "/foo")
        let settled = expectation(description: "joined four times or lost")
        var joins = 0, lost = false
        queue.sync {
            root.on(clientEvent: .disconnect) { _, _ in
                lost = true
                settled.fulfill()
            }
            root.on(clientEvent: .connect) { _, _ in other.connect() }
            other.on(clientEvent: .connect) { [unowned other] _, _ in
                joins += 1
                guard joins < 4 else { return settled.fulfill() }
                other.disconnect()
                other.connect()
            }
            root.connect()
        }
        wait(for: [settled], timeout: 15)
        queue.sync {
            XCTAssertFalse(lost, "the connection ended after join \(joins)")
            root.removeAllHandlers()
            manager.disconnect()
        }
    }

    /// Only locally supplied data can hold itself; it must fail, not loop.
    func testAnAsyncAckRefusesDataThatContainsItself() {
        let cycle = NSMutableArray()
        cycle.add(cycle)
        defer { cycle.removeAllObjects() }
        XCTAssertThrowsError(try SocketValueSnapshot([cycle]))
    }
}

private final class FailingEngine: SocketEngine {
    override func connect() {
        client?.engineDidError(reason: "failed at once")
        client?.engineDidClose(reason: "failed at once")
    }
}

/// Opens inside `connect()` and does nothing to close.
private final class OpensAtOnceEngine: SocketEngine {
    var beforeSecondSwitch: (() -> Void)?
    private var connects = 0

    override func connect() {
        connects += 1
        if connects == 2 { engineQueue.async { self.beforeSecondSwitch?() } }
        client?.engineDidOpen(reason: "at once")
    }

    override func disconnect(reason: String) {}
}
