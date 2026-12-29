import XCTest
@testable import SocketIO

private final class RegressionEngineClient: NSObject, SocketEngineClient {
    var errors = [String](), closes = [String](), messages = [String](), upgrades = [String]()
    var typedErrors = [SocketTransportError]()
    var pongs = 0
    func engineDidError(reason: String) { errors.append(reason) }
    func engineDidError(reason: String, error: SocketTransportError) { errors.append(reason); typedErrors.append(error) }
    func engineDidClose(reason: String) { closes.append(reason) }
    func engineDidClose(reason: String, error: SocketTransportError) { closes.append(reason); typedErrors.append(error) }
    func engineDidOpen(reason: String) {}
    func engineDidReceivePing() {}
    func engineDidReceivePong() { pongs += 1 }
    func engineDidSendPong() {}
    func parseEngineMessage(_ msg: String) { messages.append(msg) }
    func parseEngineBinaryData(_ data: Data) {}
    func engineDidCompleteUpgrade() { upgrades.append("upgrade") }
    func engineDidFailUpgrade(error: SocketTransportError) { upgrades.append("upgradeError") }
    func engineDidWebsocketUpgrade(headers: [String: String]) {}
}

private final class RegressionTransport: EngineWebSocketTransport {
    var onEvent: ((EngineWebSocketEvent) -> Void)?
    var isWritable = true
    /// Every look at the counter finds progress until `progress` is used up, so a
    /// stall test does not depend on how fast the machine is.
    var progress = 0, looks = 0
    private var sent: UInt64 = 0
    var sentMessageCount: UInt64 {
        looks += 1
        if progress > 0 { progress -= 1; sent += 1 }
        return sent
    }
    var bytesInFlight = 0
    var texts = [String]()
    var hold = false
    var held = [(Result<Void, Error>) -> Void]()
    var aborts = 0, closes = 0
    func connect() {}
    func sendBatch(_ messages: [EngineWebSocketMessage], completion: @escaping (Result<Void, Error>) -> Void) {
        texts += messages.compactMap { if case .text(let text) = $0 { return text } else { return nil } }
        if hold { held.append(completion) } else { completion(.success(())) }
    }
    func close(code: Int, reason: Data?) { closes += 1 }
    func abort() { aborts += 1 }
}

private final class RegressionPollingEngine: SocketEngine {
    var writes = [String]()
    override func doPoll() {}
    override func sendPollMessage(_ message: String, withType type: SocketEnginePacketType,
                                  withData datas: [Data], completion: (() -> ())?) {
        writes.append(String(type.rawValue) + message)
        completion?()
    }
}

final class SocketEngineRegressionTest: XCTestCase {
    private let url = URL(string: "http://localhost:1")!
    private let client = RegressionEngineClient()
    private let transport = RegressionTransport()

    private func drain(_ engine: SocketEngine) { for _ in 0..<3 { engine.engineQueue.sync {} } }

    private func handshake(upgrades: String = "", interval: Int = 25_000, timeout: Int = 20_000) -> String {
        "0{\"sid\":\"s\",\"upgrades\":[\(upgrades)],\"pingInterval\":\(interval),\"pingTimeout\":\(timeout)}"
    }

    private func webSocketEngine(_ options: SocketIOClientConfiguration = [.forceWebsockets(true)]) -> SocketEngine {
        let engine = SocketEngine(client: client, url: url, config: options)
        engine.webSocketTransportFactory = { [transport] _ in transport }
        engine.connect(); drain(engine)
        engine.engineQueue.sync {
            transport.onEvent?(.opened(protocol: nil))
            transport.onEvent?(.message(.text(handshake())))
        }
        return engine
    }

    private func probingEngine() -> RegressionPollingEngine {
        let engine = RegressionPollingEngine(client: client, url: url, config: [])
        engine.webSocketTransportFactory = { [transport] _ in transport }
        engine.engineQueue.sync {
            engine.parseEngineMessage(handshake(upgrades: "\"websocket\""))
            transport.onEvent?(.opened(protocol: nil))
        }
        XCTAssertTrue(engine.probing)
        XCTAssertEqual(transport.texts, ["2probe"])
        return engine
    }

    // MARK: Upgrade

    func testAnyOtherAnswerToTheProbeStaysOnPolling() {
        for answer in [EngineWebSocketMessage.text("4data"), .text("3"), .binary(Data([1]))] {
            client.messages = []; client.upgrades = []; transport.texts = []
            let engine = probingEngine()
            engine.engineQueue.sync { transport.onEvent?(.message(answer)) }
            drain(engine)
            XCTAssertTrue(engine.polling)
            XCTAssertTrue(engine.connected)
            XCTAssertFalse(engine.probing)
            XCTAssertTrue(client.messages.isEmpty)
            XCTAssertEqual(client.upgrades, ["upgradeError"])
            engine.disconnect(reason: "test"); drain(engine)
        }
    }

    func testAProbeAnswerOverPollingUpgradesNothing() {
        let engine = probingEngine()
        engine.engineQueue.sync { engine.parsePollingMessage("3probe") }
        drain(engine)
        XCTAssertTrue(engine.polling)
        XCTAssertFalse(engine.fastUpgrade)
        XCTAssertEqual(client.pongs, 1)
        engine.disconnect(reason: "test"); drain(engine)
    }

    /// A candidate that never answers must not hold back heartbeats or data.
    func testPacketsAndPongsLeaveOverPollingWhileProbing() {
        let engine = probingEngine()
        engine.write("data", withType: .message, withData: []); drain(engine)
        engine.engineQueue.sync { engine.parsePollingMessage("2") }
        drain(engine)
        XCTAssertEqual(engine.writes, ["4data", "3"])
        XCTAssertTrue(engine.writable)
        engine.disconnect(reason: "io client disconnect"); drain(engine)
        XCTAssertTrue(engine.closed, "nothing is paused yet, so the close does not wait")
    }

    // MARK: Heartbeat

    func testTheHeartbeatClockIncludesSleep() {
        let engine = webSocketEngine()
        let real = SocketEngine(client: client, url: url, config: []).heartbeatNow().uptimeNanoseconds
        XCTAssertGreaterThanOrEqual(clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW), real)
        XCTAssertGreaterThan(real + 1_000_000_000, clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW))
        XCTAssertFalse(engine.hasPingExpired)
        engine.engineQueue.sync {
            let woken = engine.heartbeatNow() + .seconds(3600)
            engine.heartbeatNow = { woken }
        }
        XCTAssertTrue(engine.hasPingExpired)
        XCTAssertFalse(engine.writable)
        engine.disconnect(reason: "test"); drain(engine)
    }

    func testALongPollMayStaySilentForAsLongAsTheHeartbeatAllows() {
        let engine = RegressionPollingEngine(client: client, url: url, config: [.forcePolling(true)])
        XCTAssertNil(engine.pollingReadTimeout)
        engine.engineQueue.sync { engine.parseEngineMessage(handshake(interval: 90_000, timeout: 30_000)) }
        XCTAssertEqual(engine.pollingReadTimeout, 120)
        let usual = RegressionPollingEngine(client: client, url: url, config: [.forcePolling(true)])
        usual.engineQueue.sync { usual.parseEngineMessage(handshake()) }
        XCTAssertNil(usual.pollingReadTimeout, "45 seconds fit the native limit")
        usual.disconnect(reason: "test"); drain(usual)
        engine.disconnect(reason: "test"); drain(engine)
    }

    // MARK: Closing

    /// JS lets its write buffer drain; only a write without progress is given up.
    func testAGracefulCloseWaitsForASlowLinkButNotForADeadOne() {
        let engine = webSocketEngine()
        engine.engineQueue.sync {
            engine.retirementDeadline = 0.01
            transport.hold = true
            transport.progress = 5
        }
        engine.write("last", withType: .message, withData: []); drain(engine)
        engine.disconnect(reason: "io client disconnect"); drain(engine)
        XCTAssertEqual(transport.texts.suffix(2), ["4last", "1"])

        let deadline = Date(timeIntervalSinceNow: 10)
        while engine.engineQueue.sync(execute: { transport.aborts }) == 0, Date() < deadline { usleep(5_000) }
        engine.engineQueue.sync {
            XCTAssertEqual(transport.aborts, 1)
            XCTAssertEqual(transport.looks, 6, "given up at the first look without progress, not before")
        }
    }

    /// Nothing tells how much of one message has been sent, so its size decides.
    func testAGracefulCloseGivesALargeMessageTheTimeItNeeds() {
        let engine = webSocketEngine()
        engine.engineQueue.sync {
            engine.retirementDeadline = 0.01
            transport.hold = true
            transport.bytesInFlight = 100 * 1024 * 1024
        }
        engine.write("large", withType: .message, withData: []); drain(engine)
        engine.disconnect(reason: "io client disconnect"); drain(engine)
        usleep(200_000)
        engine.engineQueue.sync {
            XCTAssertEqual(transport.aborts, 0)
            transport.held.forEach { $0(.success(())) }
            XCTAssertEqual(transport.closes, 1)
        }
    }

    /// The close code explains why the writes behind it failed.
    func testACloseCodeIsReportedAheadOfTheWritesItFailed() {
        let engine = webSocketEngine()
        engine.engineQueue.sync { transport.hold = true }
        engine.write("big", withType: .message, withData: []); drain(engine)
        engine.engineQueue.sync {
            transport.onEvent?(.closed(code: 1009, reason: Data("too big".utf8), error: nil))
            transport.held.forEach { $0(.failure(EngineWebSocketError.closed)) }
        }
        drain(engine)
        XCTAssertEqual(client.closes.count, 1)
        XCTAssertTrue("\(client.typedErrors)".contains("1009"), "\(client.typedErrors)")
    }

    // MARK: Configuration

    func testTheOutgoingQueueIsUnlimitedByDefault() {
        let options = SocketWebSocketOptions()
        XCTAssertEqual(options.maximumPendingBytes, .max)
        XCTAssertEqual(options.maximumPendingBatches, .max)
        XCTAssertEqual(options.maximumPendingMessages, .max)
        XCTAssertEqual(options.maximumMessageSize, 16 * 1024 * 1024)
    }

    func testAnOmittedOptionReturnsToItsDefault() {
        let engine = SocketEngine(client: client, url: url, config: [
            .forceWebsockets(true), .path("/custom/"), .bufferLimits(SocketBufferLimits(maximumUnparsedPackets: 1))])
        engine.setConfigs([])
        XCTAssertFalse(engine.forceWebsockets)
        XCTAssertEqual(engine.bufferLimits, .unlimited)
        XCTAssertNotEqual(engine.socketPath, "/custom/")
    }

    /// A response that is still on its way must not fill the jar of the next user.
    func testTurningCredentialsOffRetiresTheCookieJar() throws {
        let engine = SocketEngine(client: client, url: url, config: [.withCredentials(true)])
        let old = try XCTUnwrap(engine.credentialCookies)
        engine.setConfigs([])
        engine.setConfigs([.withCredentials(true)])
        old.store(responseHeaders: ["Set-Cookie": "session=old"], from: url)
        XCTAssertTrue(engine.credentialCookies?.storage.cookies?.isEmpty ?? true)
        XCTAssertFalse(engine.credentialCookies === old)
    }

    func testAnUnusableURLIsAnErrorInsteadOfACrash() {
        let engine = SocketEngine(client: client, url: URL(string: "http://[::1%25en0]:80/")!, config: [.path("//evil")])
        engine.webSocketTransportFactory = { [transport] _ in transport }
        engine.connect(); drain(engine)
        engine.disconnect(reason: "test"); drain(engine)
        let odd = SocketEngine(client: client, url: URL(string: "mailto:someone")!, config: [.path("x")])
        odd.connect(); drain(odd)
        XCTAssertFalse(odd.connected)
        odd.disconnect(reason: "test"); drain(odd)
    }

    /// Only http(s) and ws(s) have an origin credentials may return to.
    func testAnotherSchemeIsNeverTheSameOrigin() {
        XCTAssertNil(SocketSessionDelegateProxy.origin(of: URL(string: "ftp://a.example/")))
        XCTAssertNotNil(SocketSessionDelegateProxy.origin(of: URL(string: "https://a.example/")))
    }
}
