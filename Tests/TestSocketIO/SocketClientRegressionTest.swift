import XCTest
@testable import SocketIO

/// Client-level behaviour the JS client defines, driven packet by packet.
final class SocketClientRegressionTest: XCTestCase {
    private var queue: DispatchQueue!
    private var manager: SocketManager!
    private var socket: SocketIOClient!
    private var engine: MockEngine!

    override func setUp() {
        super.setUp()
        make([])
    }

    override func tearDown() {
        settle()
        socket = nil; manager = nil; engine = nil
        super.tearDown()
    }

    private func make(_ extra: [SocketIOClientOption]) {
        queue = DispatchQueue(label: "test.client.regression")
        var config: SocketIOClientConfiguration = [.log(false), .handleQueue(queue)]
        for option in extra { config.insert(option) }
        manager = SocketManager(socketURL: URL(string: "http://localhost:1")!, config: config)
        engine = MockEngine()
        manager.engine = engine
        manager.setTestStatus(.connected)
        socket = manager.defaultSocket
    }

    private func settle() { for _ in 0..<3 { queue?.sync {} } }
    private var sent: [String] { engine.sentPackets.map(\.0) }

    private func receive(_ text: String) throws {
        let packet = try manager.parseString(text)
        queue.sync { socket.handlePacket(packet) }
    }
    private func connect(sid: String = "one", pid: String? = nil) throws {
        queue.sync { socket.connect() }
        let recovery = pid.map { ",\"pid\":\"\($0)\"" } ?? ""
        try receive("0{\"sid\":\"\(sid)\"\(recovery)}")
        XCTAssertEqual(socket.status, .connected)
        engine.sentPackets.removeAll()
    }
    private func loseTransport() {
        queue.sync { socket.setReconnecting(reason: "transport close") }
    }

    // MARK: Acknowledging a received event

    func testAnEventIsAcknowledgedOnceAcrossHandlersAndViews() throws {
        try connect()
        socket.on("ask") { _, ack in ack.with("first"); ack.with("second") }
        socket.on("ask") { _, ack in ack.with("other handler"); ack.rawEmitView.with("raw view") }
        try receive("27[\"ask\"]")
        settle()
        XCTAssertEqual(sent, ["37[\"first\"]"])
    }

    func testAnAnswerThatCannotBeSentLeavesTheAcknowledgementOpen() throws {
        try connect()
        var errors = 0
        socket.on(clientEvent: .error) { _, _ in errors += 1 }
        socket.on("ask") { _, ack in
            ack.with([NSObject()] as [Any])
            ack.with("ok")
        }
        try receive("27[\"ask\"]")
        settle()
        XCTAssertEqual(errors, 1)
        XCTAssertEqual(sent, ["37[\"ok\"]"])
    }

    /// The new session numbers its own events from 0, so a late answer would
    /// be taken for the answer to an unrelated one.
    func testALateAnswerIsNotSentToTheNextSession() throws {
        try connect()
        var held: SocketAckEmitter?
        socket.on("ask") { _, ack in held = ack }
        try receive("20[\"ask\"]")
        loseTransport()
        try connect(sid: "two")
        held?.with("late")
        settle()
        XCTAssertTrue(sent.isEmpty)
    }

    func testAnAnswerAfterTheSocketWasReleasedDoesNothing() {
        var temporary: SocketIOClient? = SocketIOClient(manager: manager, nsp: "/temporary")
        let emitter = SocketAckEmitter(socket: temporary!, ackNum: 1)
        temporary = nil
        emitter.with("nobody")
        emitter.rawEmitView.with("nobody")
        settle()
        XCTAssertTrue(sent.isEmpty)
    }

    // MARK: Connection state recovery

    /// JS reads the last argument, which is the ack function for such an event.
    func testAnEventWithAcknowledgementCarriesNoOffset() throws {
        try connect(pid: "p")
        try receive("2[\"a\",\"offset-1\"]")
        XCTAssertEqual(socket._lastOffset, "offset-1")
        try receive("25[\"question\",\"some text\"]")
        XCTAssertEqual(socket._lastOffset, "offset-1")
    }

    // MARK: Handlers

    func testServerEventsDoNotReachHandlersOfClientEventsWithTheSameName() throws {
        try connect()
        var client = 0, named = [Any]()
        socket.on(clientEvent: .ping) { _, _ in client += 1 }
        socket.once(clientEvent: .reconnect) { _, _ in client += 1 }
        socket.on("ping") { data, _ in named += data }
        try receive("2[\"ping\",\"from server\"]")
        try receive("2[\"reconnect\"]")
        XCTAssertEqual(client, 0)
        XCTAssertEqual(named as? [String], ["from server"])
        queue.sync { socket.handleClientEvent(.ping, data: []) }
        XCTAssertEqual(client, 1)
    }

    func testOnceRunsOnceWhenTheEventIsDispatchedFromAHandler() {
        var calls = 0, nested = false
        socket.on("outer") { [unowned self] _, _ in
            if !nested { nested = true; socket.handleEvent("outer", data: [], isInternalMessage: true) }
        }
        socket.once("outer") { _, _ in calls += 1 }
        queue.sync { socket.handleEvent("outer", data: [], isInternalMessage: true) }
        XCTAssertEqual(calls, 1)
    }

    func testRemoveAllListenersRemovesEveryObserver() throws {
        try connect()
        var calls = 0
        socket.on("a") { _, _ in calls += 1 }
        socket.onAny { _ in calls += 1 }
        socket.addAnyListener { _ in calls += 1 }
        socket.addAnyOutgoingListener { _ in calls += 1 }
        socket.removeAllListeners()
        try receive("2[\"a\"]")
        queue.sync { socket.emit("b") }
        settle()
        XCTAssertEqual(calls, 0)
        XCTAssertEqual(sent, ["2[\"b\"]"])
    }

    // MARK: Namespaces

    /// `disconnect(); connect()` while another namespace keeps the connection:
    /// the server sends nothing for the new session before its CONNECT.
    func testEventsOfTheLeftSessionAreNotBufferedForTheNext() throws {
        let other = manager.socket(forNamespace: "/other")
        queue.sync { other.connect() }
        try connect()
        var received = [Any]()
        socket.on("news") { data, _ in received += data }
        queue.sync { socket.disconnect(); socket.connect() }
        manager.parseEngineMessage("2[\"news\",\"old\"]"); settle()
        // The CONNECT waits until the DISCONNECT has been written.
        settle()
        manager.parseEngineMessage("0{\"sid\":\"two\"}"); settle()
        manager.parseEngineMessage("2[\"news\",\"new\"]"); settle()
        XCTAssertEqual(received as? [String], ["new"])
    }

    /// The answer to the first CONNECT arrives after the app left and joined
    /// again; the server then opens a second session, which is the live one.
    func testASecondSessionReplacesTheFirst() throws {
        var connects = 0
        socket.on(clientEvent: .connect) { _, _ in connects += 1 }
        try connect(sid: "one")
        try receive("0{\"sid\":\"one\"}")
        XCTAssertEqual(connects, 1, "the same session again is not a new one")
        try receive("0{\"sid\":\"two\"}")
        XCTAssertEqual(connects, 2)
        XCTAssertEqual(socket.sid, "two")
        XCTAssertEqual(socket.status, .connected)
    }

    func testARefusalAfterAnAcceptedConnectEndsTheSession() throws {
        try connect()
        var events = [String]()
        socket.on(clientEvent: .disconnect) { _, _ in events.append("disconnect") }
        socket.on(clientEvent: .connectError) { _, _ in events.append("connect_error") }
        try receive("4{\"message\":\"no\"}")
        XCTAssertEqual(events, ["disconnect", "connect_error"])
        XCTAssertNotEqual(socket.status, .connected)
        XCTAssertFalse(socket.active)
    }

    func testTheManagerClosesWhenTheServerEndedItsLastSocket() throws {
        let other = manager.socket(forNamespace: "/other")
        queue.sync { other.connect() }
        try connect()
        try receive("1")
        XCTAssertTrue(engine.disconnectReasons.isEmpty, "another namespace is still in use")
        queue.sync { other.handlePacket(SocketPacket(type: .error, data: [["message": "no"]], nsp: "/other")) }
        XCTAssertEqual(engine.disconnectReasons, ["io client disconnect"])
        XCTAssertEqual(manager.status, .disconnected)
    }

    func testANamespaceRequestedWithoutConnectIsJoinedAfterTheTransportOpened() {
        manager.setTestStatus(.connecting)
        let other = manager.socket(forNamespace: "/later")
        queue.sync { other.joinNamespace() }
        XCTAssertTrue(sent.isEmpty || sent == ["0/later,"])
        engine.sentPackets.removeAll()
        manager.engineDidOpen(reason: "open")
        settle()
        XCTAssertEqual(sent, ["0/later,"])
    }

    func testAConnectPayloadIsEncodedLikeEveryOtherPacket() {
        queue.sync {
            socket.connect(withPayload: ["at": Date(timeIntervalSince1970: 0), "limit": Double.infinity])
        }
        settle()
        XCTAssertEqual(sent, ["0/,{\"at\":\"1970-01-01T00:00:00.000Z\",\"limit\":null}"])
    }

    // MARK: Emitting

    func testAnOutgoingListenerThatDisconnectsKeepsTheRestOfTheBuffer() throws {
        queue.sync {
            socket.emit("one"); socket.emit("two"); socket.emit("three")
            socket.connect()
        }
        settle()
        engine.sentPackets.removeAll()
        var connects = 0
        socket.on(clientEvent: .connect) { _, _ in connects += 1 }
        let id = socket.addAnyOutgoingListener { [unowned self] event in
            if event.event == "two" { socket.disconnect() }
        }
        try receive("0{\"sid\":\"a\"}")
        XCTAssertEqual(socket.testRetainedBuffers.sendPackets, 1)
        XCTAssertEqual(connects, 0, "the session ended before it was reported")
        socket.removeAnyOutgoingListener(id: id)
        manager.setTestStatus(.connected)
        engine.sentPackets.removeAll()
        queue.sync { socket.connect() }
        try receive("0{\"sid\":\"b\"}")
        XCTAssertEqual(sent.filter { $0.hasPrefix("2") }, ["2[\"three\"]"])
    }

    func testAnUnencodableEmitSettlesItsAcknowledgement() throws {
        try connect()
        var timed = [Error?](), legacy = [Any]()
        queue.sync {
            let id = socket.allocateAckId()
            socket.ackHandlers.addTimedAck(id, on: queue, callback: { error, _ in timed.append(error) }, timeout: 100)
            socket.emit(["x", NSObject()], ack: id)
            let other = socket.allocateAckId()
            socket.ackHandlers.addAck(other, callback: { legacy += $0 })
            socket.emit(["x", NSObject()], ack: other)
        }
        settle()
        XCTAssertEqual(timed.count, 1)
        XCTAssertNotNil(timed.first ?? nil)
        XCTAssertEqual(legacy as? [String], [SocketAckStatus.noAck.rawValue])
        XCTAssertTrue(sent.isEmpty)
    }

    func testReleasingTheManagerEndsWaitingAcknowledgements() {
        var results = [String]()
        for retries in [0, 2] {
            make([.retries(retries), .ackTimeout(100)])
            socket.emit("waiting", ack: { error, _ in results.append("\(retries) \(error as? SocketAckError == .disconnected)") })
            settle()
            manager = nil
            settle()
        }
        XCTAssertEqual(results, ["0 true", "2 true"])
        let volatileAnswer = expectation(description: "volatile ack")
        socket.volatile.emit("gone", ack: { error, _ in
            XCTAssertEqual(error as? SocketAckError, .disconnected)
            volatileAnswer.fulfill()
        })
        wait(for: [volatileAnswer], timeout: 2)
    }

    /// `rawEmitView` and `emitAll` are ordinary emits in JS: with `retries` they
    /// wait for the packets in front of them.
    func testRawEmitsAndEmitAllKeepTheOrderOfTheRetryQueue() throws {
        make([.retries(3), .ackTimeout(100)])
        try connect()
        queue.sync {
            socket.emit("a")
            socket.rawEmitView.emit("b", with: [])
            manager.emitAll("c")
        }
        settle()
        XCTAssertEqual(sent, ["20[\"a\"]"])
        try receive("30[]")
        try receive("31[]")
        try receive("32[]")
        settle()
        XCTAssertEqual(sent, ["20[\"a\"]", "21[\"b\"]", "22[\"c\"]"])
    }

    /// An attempt made by a listener during this very connect is in flight.
    func testAPacketSentInThisSessionIsNotSentTwiceOnConnect() throws {
        make([.retries(3), .ackTimeout(100)])
        queue.sync { socket.connect() }
        try receive("2[\"early\"]")
        socket.on("early") { [unowned self] _, _ in socket.emit("answer") }
        engine.sentPackets.removeAll()
        try receive("0{\"sid\":\"a\"}")
        settle()
        XCTAssertEqual(sent.count, 1)
        XCTAssertTrue(sent[0].hasSuffix("[\"answer\"]"))
        loseTransport()
        queue.sync { socket.connect() }
        engine.sentPackets.removeAll()
        try receive("0{\"sid\":\"b\"}")
        settle()
        XCTAssertEqual(sent.count, 1, "a new session sends it again")
    }

    func testNothingIsRetriedOnceTheHeartbeatExpired() throws {
        make([.retries(3), .ackTimeout(100)])
        try connect()
        engine.hasPingExpired = true
        queue.sync { socket.emit("late") }
        settle()
        XCTAssertTrue(sent.isEmpty)
        XCTAssertEqual(socket.testRetryQueueCount, 1)
        engine.hasPingExpired = false
        loseTransport()
        queue.sync { socket.connect() }
        engine.sentPackets.removeAll()
        try receive("0{\"sid\":\"b\"}")
        settle()
        XCTAssertEqual(sent.count, 1)
    }

    // MARK: emitWithAck(_:).timingOut

    func testALegacyTimeoutWithdrawsTheBufferedPacketAndEndsWithTheAnswer() throws {
        final class Payload: NSObject {}
        var answers = [[Any]]()
        queue.sync { socket.emitWithAck("buffered").timingOut(after: 0.4) { answers.append($0) } }
        settle()
        XCTAssertEqual(socket.testRetainedBuffers.sendPackets, 1)
        let waited = expectation(description: "timeout")
        queue.asyncAfter(deadline: .now() + 0.6) { waited.fulfill() }
        wait(for: [waited], timeout: 10)
        XCTAssertEqual(answers.count, 1)
        XCTAssertEqual(answers.first as? [String], [SocketAckStatus.noAck.rawValue])
        XCTAssertEqual(socket.testRetainedBuffers.sendPackets, 0, "JS withdraws a timed-out packet")

        try connect()
        queue.sync { socket.emitWithAck("sent").timingOut(after: 0.4) { answers.append($0) } }
        settle()
        let id = try XCTUnwrap(sent.last.flatMap { Int($0.dropFirst().prefix { $0.isNumber }) })
        try receive("3\(id)[\"done\"]")
        XCTAssertEqual(answers.last as? [String], ["done"])
        let later = expectation(description: "past the timeout")
        queue.asyncAfter(deadline: .now() + 0.6) { later.fulfill() }
        wait(for: [later], timeout: 10)
        XCTAssertEqual(answers.count, 2)
    }

    // MARK: Growth

    /// Withdrawing timed-out packets searched the whole buffer for each of
    /// them: 20 000 took minutes. Compared with itself, in CPU time of this thread
    /// (`queue.sync` runs here), so neither a slow nor a busy machine fails it.
    func testWithdrawingBufferedPacketsStaysLinear() {
        func seconds(_ count: Int) -> Double {
            make([])
            queue.sync {
                for index in 0..<count { socket.emit("x", with: [index], ack: { _, _ in }) }
            }
            settle()
            XCTAssertEqual(socket.testRetainedBuffers.sendPackets, count)
            let start = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)
            queue.sync { for id in 0..<count { socket.dropBufferedEmit(ack: id) } }
            let elapsed = Double(clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID) - start) / 1e9
            XCTAssertEqual(socket.testRetainedBuffers.sendPackets, 0)
            return elapsed
        }
        func best(_ count: Int) -> Double { (0..<3).map { _ in seconds(count) }.min()! }
        _ = seconds(500)
        let small = max(best(2_000), 0.0005), large = best(16_000)
        XCTAssertLessThan(large / small, 32, "8 times the packets must not take 64 times as long")
    }
}

// MARK: - Decoding

final class SocketParserRegressionTest: XCTestCase, SocketManagerSpecHelper {
    /// `JSON.parse` accepts half of an emoji; Foundation refuses the document.
    func testUnpairedSurrogatesDecodeToTheReplacementCharacter() throws {
        let manager = makeManager()
        let cases = [
            ("\\ud83d", "\u{fffd}"), ("\\ude00", "\u{fffd}"), ("a\\uD83Db", "a\u{fffd}b"),
            ("\\ud83d\\ud83d\\ude00", "\u{fffd}\u{1f600}"), ("\\\\ud83d \\ud83d", "\\ud83d \u{fffd}"),
            ("\\\"\\ude00\\\"", "\"\u{fffd}\""), ("\\ud83d\\u0041", "\u{fffd}A")
        ]
        for (json, expected) in cases {
            XCTAssertEqual(try manager.parseString("2[\"x\",\"\(json)\"]").args.first as? String, expected, json)
        }
        XCTAssertThrowsError(try manager.parseString("2[\"x\",\"\\ud83d\""))
        XCTAssertThrowsError(try manager.parseString("2[\"x\",\"\\ud83\"]"))
    }

    func testOptionsMissingFromANewConfigurationReturnToTheirDefaults() {
        let manager = makeManager([.reconnects(false), .reconnectAttempts(3), .retries(4), .ackTimeout(2),
                                   .reconnectWait(7), .connectTimeout(3),
                                   .bufferLimits(SocketBufferLimits(maximumSendBufferPackets: 1))])
        XCTAssertFalse(manager.reconnects)
        manager.config = [.log(false), .reconnectAttempts(5)]
        XCTAssertTrue(manager.reconnects)
        XCTAssertEqual(manager.reconnectAttempts, 5)
        XCTAssertEqual(manager.retries, 0)
        XCTAssertNil(manager.ackTimeout)
        XCTAssertEqual(manager.reconnectWait, 1)
        XCTAssertEqual(manager.connectTimeout, 20)
        XCTAssertEqual(manager.bufferLimits, .unlimited)
    }
}

private protocol SocketManagerSpecHelper {}
private extension SocketManagerSpecHelper {
    func makeManager(_ options: [SocketIOClientOption] = []) -> SocketManager {
        var config: SocketIOClientConfiguration = [.log(false)]
        for option in options { config.insert(option) }
        return SocketManager(socketURL: URL(string: "http://localhost:1")!, config: config)
    }
}
