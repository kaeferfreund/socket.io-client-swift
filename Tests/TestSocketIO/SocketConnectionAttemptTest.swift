import XCTest
@testable import SocketIO

/// A WebSocket the test drives by hand.
private final class AttemptTransport: EngineWebSocketTransport {
    var onEvent: ((EngineWebSocketEvent) -> Void)?
    var isWritable = true
    var sent = [EngineWebSocketMessage]()
    var texts: [String] {
        sent.compactMap { if case .text(let text) = $0 { return text } else { return nil } }
    }
    func connect() {}
    func sendBatch(_ messages: [EngineWebSocketMessage], completion: @escaping (Result<Void, Error>) -> Void) {
        sent += messages
        completion(.success(()))
    }
    func close(code: Int, reason: Data?) {}
    func abort() {}
}

/// The built-in engine reports from its own queue. What it reports about one
/// connection must never be taken for news about the next.
final class SocketConnectionAttemptTest: XCTestCase {
    private var queue: DispatchQueue!
    private var manager: SocketManager!
    private var engine: SocketEngine!
    private var transports = [AttemptTransport]()
    private var events = [String]()

    override func tearDown() {
        queue.sync { manager.disconnect() }
        settle()
        manager = nil; engine = nil; transports = []; events = []
        super.tearDown()
    }

    private func setUpManager(_ extra: [SocketIOClientOption] = []) {
        queue = DispatchQueue(label: "test.attempt")
        var config: SocketIOClientConfiguration = [.log(false), .handleQueue(queue), .forceWebsockets(true),
                                                   .reconnectWait(10), .reconnectWaitMax(10)]
        for option in extra { config.insert(option) }
        manager = SocketManager(socketURL: URL(string: "http://localhost:1")!, config: config)
        engine = SocketEngine(client: manager, url: manager.socketURL, config: manager.config)
        engine.webSocketTransportFactory = { [unowned self] _ in
            let transport = AttemptTransport()
            transports.append(transport)
            return transport
        }
        manager.engine = engine
        let socket = manager.defaultSocket
        socket.on(clientEvent: .connect) { [unowned self] _, _ in events.append("connect") }
        socket.on(clientEvent: .disconnect) { [unowned self] _, _ in events.append("disconnect") }
    }

    private func settle() {
        for _ in 0..<4 { engine.engineQueue.sync {}; queue.sync {} }
    }

    private func answer(_ transport: AttemptTransport, sid: String) {
        engine.engineQueue.sync {
            transport.onEvent?(.opened(protocol: nil))
            transport.onEvent?(.message(.text(
                "0{\"sid\":\"\(sid)\",\"upgrades\":[],\"pingInterval\":25000,\"pingTimeout\":20000}")))
        }
        settle()
        engine.engineQueue.sync { transport.onEvent?(.message(.text("40{\"sid\":\"\(sid)\"}"))) }
        settle()
    }

    func testDisconnectAndConnectInOneTurnKeepsTheNewConnection() {
        for reconnects in [true, false] {
            transports = []; events = []
            setUpManager([.reconnects(reconnects)])
            let socket = manager.defaultSocket
            queue.sync { socket.connect() }
            settle()
            answer(transports[0], sid: "one")
            XCTAssertEqual(events, ["connect"])

            queue.sync { socket.disconnect(); socket.connect() }
            settle()
            XCTAssertEqual(transports.count, 2)
            answer(transports[1], sid: "two")

            XCTAssertEqual(events, ["connect", "disconnect", "connect"], "reconnects: \(reconnects)")
            XCTAssertEqual(socket.status, .connected)
            XCTAssertEqual(manager.status, .connected)
            XCTAssertEqual(socket.sid, "two")
            queue.sync { manager.disconnect() }; settle()
        }
    }

    func testManagerDisconnectAndConnectInOneTurnReportsTheLostSession() {
        setUpManager()
        queue.sync { manager.defaultSocket.connect() }
        settle()
        answer(transports[0], sid: "one")
        queue.sync { manager.disconnect(); manager.connect(); manager.defaultSocket.connect() }
        settle()
        answer(transports[1], sid: "two")
        XCTAssertEqual(events, ["connect", "disconnect", "connect"])
        XCTAssertEqual(manager.defaultSocket.sid, "two")
    }

    /// The engine opened while `disconnect()` was running on the handle queue.
    func testAnOpenThatArrivesAfterDisconnectDoesNotReviveTheManager() {
        setUpManager()
        queue.sync { manager.defaultSocket.connect() }
        settle()
        queue.sync {
            engine.engineQueue.sync {
                transports[0].onEvent?(.opened(protocol: nil))
                transports[0].onEvent?(.message(.text(
                    "0{\"sid\":\"late\",\"upgrades\":[],\"pingInterval\":25000,\"pingTimeout\":20000}")))
            }
            manager.disconnect()
        }
        settle()
        XCTAssertEqual(manager.status, .disconnected)
        XCTAssertFalse(transports[0].texts.contains { $0.hasPrefix("40") })
    }

    /// A packet the first connection delivered must not reach the second one.
    func testPacketsOfTheEndedConnectionAreDropped() {
        setUpManager()
        let socket = manager.defaultSocket
        var received = [Any]()
        socket.on("news") { data, _ in received += data }
        queue.sync { socket.connect() }
        settle()
        answer(transports[0], sid: "one")
        queue.sync {
            engine.engineQueue.sync { transports[0].onEvent?(.message(.text("42[\"news\",\"old\"]"))) }
            socket.disconnect()
            socket.connect()
        }
        settle()
        answer(transports[1], sid: "two")
        XCTAssertTrue(received.isEmpty)
        engine.engineQueue.sync { transports[1].onEvent?(.message(.text("42[\"news\",\"new\"]"))) }
        settle()
        XCTAssertEqual(received as? [String], ["new"])
    }

    /// Nothing may be delivered with a gap in front of it.
    func testNothingIsDeliveredAfterTheReceiveBufferOverflowed() {
        setUpManager([.bufferLimits(SocketBufferLimits(maximumRecoveryReplayPackets: 1)), .reconnects(false)])
        let socket = manager.defaultSocket
        var received = [Any]()
        var errors = 0
        socket.on("news") { data, _ in received += data }
        socket.on(clientEvent: .error) { _, _ in errors += 1 }
        queue.sync { socket.connect() }
        settle()
        engine.engineQueue.sync {
            transports[0].onEvent?(.opened(protocol: nil))
            transports[0].onEvent?(.message(.text(
                "0{\"sid\":\"a\",\"upgrades\":[],\"pingInterval\":25000,\"pingTimeout\":20000}")))
        }
        settle()
        queue.sync {
            engine.engineQueue.sync {
                for index in 0..<4 { transports[0].onEvent?(.message(.text("42[\"news\",\(index)]"))) }
                transports[0].onEvent?(.message(.text("40{\"sid\":\"a\"}")))
                transports[0].onEvent?(.message(.text("42[\"news\",4]")))
            }
        }
        settle()
        XCTAssertTrue(received.isEmpty)
        XCTAssertEqual(errors, 1)
        XCTAssertEqual(manager.status, .notConnected)
    }

    func testDisconnectWhileWaitingForAReconnectAttemptReachesTheSockets() {
        setUpManager()
        queue.sync { manager.defaultSocket.connect() }
        settle()
        answer(transports[0], sid: "one")
        engine.engineQueue.sync { transports[0].onEvent?(.closed(code: 1006, reason: nil, error: nil)) }
        settle()
        XCTAssertEqual(events, ["connect", "disconnect"])
        queue.sync { manager.disconnect() }
        settle()
        XCTAssertEqual(manager.defaultSocket.status, .disconnected)
        XCTAssertEqual(manager.status, .disconnected)
    }

    /// A permit taken by the previous connection must not free quota of this one.
    func testReceiveQuotaBelongsToOneConnection() {
        setUpManager([.bufferLimits(SocketBufferLimits(maximumUnparsedPackets: 2)), .reconnects(false)])
        let socket = manager.defaultSocket
        queue.sync { socket.connect() }
        settle()
        answer(transports[0], sid: "one")
        queue.sync {
            engine.engineQueue.sync {
                transports[0].onEvent?(.message(.text("42[\"a\"]")))
                transports[0].onEvent?(.message(.text("42[\"a\"]")))
            }
            socket.disconnect()
            socket.connect()
        }
        settle()
        answer(transports[1], sid: "two")
        XCTAssertEqual(socket.status, .connected)
        queue.sync {
            engine.engineQueue.sync {
                for _ in 0..<3 { transports[1].onEvent?(.message(.text("42[\"a\"]"))) }
            }
        }
        settle()
        XCTAssertNotEqual(manager.status, .connected, "the third unparsed packet exceeds the limit")
    }
}
