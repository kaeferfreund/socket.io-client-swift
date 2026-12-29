import XCTest
@testable import SocketIO

final class ReservedEventE2ETest: XCTestCase {
    /// Counts what the server reads from the connection, ahead of its decoder.
    func testReservedEmitsDoNotReachServer() throws {
        let server = try TestServerProcess.start()
        defer { server.stop() }
        let manager = SocketManager(socketURL: URL(string: "http://127.0.0.1:\(server.port)")!,
                                    config: [.reconnects(false)])
        defer { manager.disconnect() }
        let socket = manager.defaultSocket
        let connected = expectation(description: "connected")
        socket.once(clientEvent: .connect) { _, _ in connected.fulfill() }
        socket.connect()
        wait(for: [connected], timeout: 5)

        for name in ["connect", "connect_error", "disconnect", "disconnecting"] { socket.emit(name, "x") }

        // Frames arrive in order: with this answer the server has read them all.
        let answered = expectation(description: "answered")
        socket.timeout(after: 5).emit("ping") { error, _ in
            XCTAssertNil(error)
            answered.fulfill()
        }
        wait(for: [answered], timeout: 6)

        let sid = try XCTUnwrap(manager.engine?.sid)
        let (status, body) = try server.admin("/admin/event-frames?sid=\(sid)", method: "GET")
        XCTAssertEqual(status, 200)
        let frames = (try JSONSerialization.jsonObject(with: body) as? [String: Any])?["frames"] as? [String]
        XCTAssertEqual(frames, [#"20["ping"]"#])
    }
}
