import XCTest
@testable import SocketIO

/// Defects found in the full review of 2026-12, against a real socket.io server.
final class ClientRegressionE2ETest: XCTestCase {
    private var server: TestServerProcess!
    private var manager: SocketManager!
    private let queue = DispatchQueue(label: "regression.e2e")

    override func setUpWithError() throws { server = try TestServerProcess.start() }

    override func tearDown() {
        manager?.disconnect()
        manager = nil
        server?.stop()
        server = nil
        super.tearDown()
    }

    private func connect(_ extra: [SocketIOClientOption] = []) -> SocketIOClient {
        var config: SocketIOClientConfiguration = [.log(false), .handleQueue(queue), .forceNew(true),
                                                   .reconnectWait(1), .reconnectWaitMax(1), .randomizationFactor(0)]
        for option in extra { config.insert(option) }
        manager = SocketManager(socketURL: URL(string: "http://127.0.0.1:\(server.port)")!, config: config)
        let socket = manager.socket(forNamespace: "/regression")
        let connected = expectation(description: "connected")
        socket.once(clientEvent: .connect) { _, _ in connected.fulfill() }
        queue.sync { socket.connect() }
        wait(for: [connected], timeout: 10)
        return socket
    }

    func testReconnectingInOneTurnKeepsTheNewConnection() {
        for options in [[SocketIOClientOption.reconnects(true)], [.reconnects(false)],
                        [.reconnects(true), .forceWebsockets(true)]] {
            let socket = connect(options)
            let first = socket.sid
            let again = expectation(description: "second session"), answered = expectation(description: "answer")
            var disconnects = 0
            socket.on(clientEvent: .disconnect) { _, _ in disconnects += 1 }
            socket.once(clientEvent: .connect) { _, _ in again.fulfill() }
            queue.sync { socket.disconnect(); socket.connect() }
            wait(for: [again], timeout: 10)
            // The report of the first connection's end would arrive by now.
            Thread.sleep(forTimeInterval: 0.3)
            queue.sync {
                XCTAssertEqual(disconnects, 1)
                XCTAssertEqual(socket.status, .connected)
                XCTAssertNotEqual(socket.sid, first)
                socket.emit("counted", ack: { error, _ in XCTAssertNil(error); answered.fulfill() })
            }
            wait(for: [answered], timeout: 5)
            queue.sync { manager.disconnect() }
        }
    }

    func testALargeBurstMadeOfflineArrivesCompletely() {
        for options in [[SocketIOClientOption.forceWebsockets(true)], [.forcePolling(true)], []] {
            let socket = connect(options)
            let again = expectation(description: "connected again"), counted = expectation(description: "counted")
            queue.sync {
                socket.disconnect()
                for _ in 0..<6_000 { socket.emit("count") }
                socket.once(clientEvent: .connect) { _, _ in again.fulfill() }
                socket.connect()
            }
            wait(for: [again], timeout: 10)
            queue.sync {
                socket.emit("counted", ack: { error, data in
                    XCTAssertNil(error)
                    XCTAssertEqual(data.first as? Int, 6_000)
                    counted.fulfill()
                })
            }
            wait(for: [counted], timeout: 20)
            queue.sync { manager.disconnect() }
        }
    }

    func testHalfAnEmojiDoesNotEndTheConnection() {
        let socket = connect()
        let received = expectation(description: "half emoji")
        var disconnects = 0
        socket.on(clientEvent: .disconnect) { _, _ in disconnects += 1 }
        socket.on("half-emoji") { data, _ in
            XCTAssertEqual(data.first as? String, "\u{fffd}")
            received.fulfill()
        }
        queue.sync { socket.emit("half-emoji") }
        wait(for: [received], timeout: 5)
        queue.sync { XCTAssertEqual(disconnects, 0) }
    }

    func testOneAcknowledgementLeavesForAnEventWithTwoHandlers() {
        let socket = connect()
        let reported = expectation(description: "frames")
        socket.on("question") { _, ack in ack.with("one"); ack.with("two") }
        socket.on("question") { _, ack in ack.with("three") }
        socket.on("ack-frames") { data, _ in
            XCTAssertEqual(data.first as? Int, 1)
            reported.fulfill()
        }
        queue.sync { socket.emit("ask-me") }
        wait(for: [reported], timeout: 5)
    }

    /// The text of the question is not an offset. Taking it for one made the
    /// server refuse the recovery, and the missed event was lost.
    func testRecoverySurvivesAnEventWithAcknowledgement() {
        let socket = connect()
        let missed = expectation(description: "missed event")
        var news = [String]()
        socket.on("news") { data, _ in
            news.append(data.first as? String ?? "")
            if news.last == "missed" { missed.fulfill() }
        }
        queue.sync { socket.emit("lose-connection") }
        wait(for: [missed], timeout: 10)
        queue.sync {
            XCTAssertEqual(news, ["first", "missed"])
            XCTAssertTrue(socket.recovered)
        }
    }

    func testTheManagerClosesWhenTheServerEndsItsOnlySocket() {
        let socket = connect()
        let ended = expectation(description: "disconnect")
        var reasons = [String]()
        socket.on(clientEvent: .disconnect) { data, _ in reasons.append(data.first as? String ?? ""); ended.fulfill() }
        queue.sync { socket.emit("kick") }
        wait(for: [ended], timeout: 5)
        Thread.sleep(forTimeInterval: 0.2)
        queue.sync {
            XCTAssertEqual(reasons, ["io server disconnect"])
            XCTAssertEqual(manager.status, .disconnected)
            XCTAssertFalse(manager.engine?.connected ?? true)
        }
    }
}
