import XCTest
@testable import TetherCore

/// Diagnostics > Copy all (L5): one text for a bug report, with the log's first line on top.
final class DiagnosticsCopyAllTests: XCTestCase {
    func testCopyAllHasTheHeaderThenEachSectionsRows() {
        let d = ServerDiagnostics(listening: ["172.20.10.1:51820"], udpIn: 12, tcpFailed: 1, lastError: "TCP to 1.1.1.1:443: connection refused")
        let text = Diagnostics.all(Diagnostics.sections(d, sharing: true), header: "Tether 1.14.0 (700), iOS 26.5.0, iPhone18,1")
        XCTAssertEqual(text, """
            Tether 1.14.0 (700), iOS 26.5.0, iPhone18,1

            WireGuard port
            Listening on: 172.20.10.1:51820
            UDP in: 12
            Last UDP from: None yet
            Rejected messages: 0
            Replies not sent: 0
            Last send error: None

            Tunnel
            Packets in: 0
            Dropped for their source address: 0

            Out to the internet
            TCP connections tried: 0
            TCP connections failed: 1
            UDP sends failed: 0
            NAT64 prefix: Not needed yet
            Last connection error: TCP to 1.1.1.1:443: connection refused
            """)
    }

    /// The footers explain the screen, so they stay out of the copy, sharing or not.
    func testCopyAllLeavesTheFootersOut() {
        for sharing in [true, false] {
            let sections = Diagnostics.sections(ServerDiagnostics(), sharing: sharing)
            let text = Diagnostics.all(sections, header: "Tether")
            for footer in sections.map(\.footer) where !footer.isEmpty {
                XCTAssertFalse(text.contains(footer), footer)
            }
        }
    }

    /// #425: a copy goes through the log's redaction, line by line, so it can go into a public issue.
    func testACopyShortensPublicAddressesLikeTheLog() {
        let d = ServerDiagnostics(listening: ["172.20.10.1:51820", "[2607:fb91:1234:5678:9abc:def0:1234:5678]:51820"],
                                  udpIn: 12, lastError: "TCP to 93.184.216.34:443: connection refused")
        let text = Diagnostics.forCopy(Diagnostics.all(Diagnostics.sections(d, sharing: true), header: "Tether 1.14.0 (700), iOS 26.5.0, iPhone18,1"))
        XCTAssertTrue(text.hasPrefix("Tether 1.14.0 (700), iOS 26.5.0, iPhone18,1\n\nWireGuard port\n"), text)
        XCTAssertTrue(text.contains("Last connection error: TCP to 93.184.…:443: connection refused"), text)
        XCTAssertFalse(text.contains("216.34"), text)
        XCTAssertFalse(text.contains("1234:5678"), text)
        XCTAssertTrue(text.contains("172.20.10.1:51820"), "the hotspot's own address says nothing about who it is")
        XCTAssertTrue(text.contains("UDP in: 12"))
    }

    func testARowsCopyIsRedactedToo() {
        XCTAssertEqual(Diagnostics.forCopy("UDP to 8.8.4.4:53: i/o timeout"), "UDP to 8.8.…:53: i/o timeout")
        XCTAssertEqual(Diagnostics.forCopy("None yet"), "None yet")
    }

    func testACopyLastsTenMinutes() {
        XCTAssertEqual(Diagnostics.copyLasts, 600)
    }
}
