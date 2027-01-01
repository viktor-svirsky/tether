import XCTest
@testable import TetherCore

/// The config page speaks the language of the browser that asks, not the iPhone's.
final class ConfigPageLanguageTests: XCTestCase {
    private func head(_ accept: String?) -> Data {
        Data(("GET / HTTP/1.1\r\n" + (accept.map { "Accept-Language: \($0)\r\n" } ?? "") + "\r\n").utf8)
    }

    private func language(_ accept: String?) -> String {
        ConfigPage.language(for: head(accept)).lowercased()
    }

    private func html(_ response: ConfigPage.Response) -> String { String(decoding: response.body, as: UTF8.self) }

    func testTheBrowsersLanguagesPickTheLanguageBestFirst() {
        let cases: [(accept: String?, language: String, line: UInt)] = [
            (nil, "en", #line),
            ("de", "de", #line),
            ("de-AT,de;q=0.9,en;q=0.8", "de", #line),
            ("en;q=0.5, fr;q=0.9", "fr", #line), // by weight, not by order
            ("fr;q=0, de;q=0.1", "de", #line), // q=0 is refused
            ("de;Q=0, fr;q=0.9", "fr", #line), // the weight's name in either case
            ("zh-CN", "zh-hans", #line),
            ("zh-TW,zh;q=0.9", "zh-hant", #line),
            ("pt-PT", "pt-br", #line),
            ("AR-eg", "ar", #line),
            ("xx, it", "it", #line),
            ("xx", "en", #line),
            ("*", "en", #line),
            ("", "en", #line),
        ]
        for c in cases {
            XCTAssertEqual(language(c.accept), c.language, c.accept ?? "none", line: c.line)
        }
    }

    /// One list may arrive as several lines, weighed together.
    func testSeveralHeaderLinesAreOneList() {
        XCTAssertEqual(language("de;q=0.5\r\naccept-language: ja"), "ja")
        XCTAssertEqual(language("xx\r\nAccept-Language: it"), "it")
    }

    /// Anything a client can put in the header is read safely, and only so much of it.
    func testAHostileHeaderIsReadSafely() {
        for accept in [String(repeating: "xx,", count: 2_000) + "de", "de;q=abc", ";;;,,,q=1", "\"<script>", String(repeating: "a", count: 7_000), "de;q=-1", "de;q=2"] {
            XCTAssertNotNil(language(accept))
            XCTAssertFalse(html(ConfigPage.page(.ready, language: ConfigPage.language(for: head(accept)))).contains("<script"))
        }
        XCTAssertEqual(language(String(repeating: "xx,", count: 2_000) + "de"), "en", "only the first few count")
        XCTAssertEqual(ConfigPage.language(for: Data([0xFF, 0xFE])), "en")
    }

    func testThePageSaysItsLanguageAndDirection() {
        let german = html(ConfigPage.page(.ready, tunnel: .notConnected, language: "de"))
        XCTAssertTrue(german.contains(#"<html lang="de" dir="ltr">"#), german)
        XCTAssertFalse(german.contains("Connect to Tether"))
        XCTAssertFalse(german.contains("Download the config"))
        XCTAssertFalse(german.contains("isn't connected"))
        XCTAssertTrue(html(ConfigPage.page(.ready, language: "ar")).contains(#"<html lang="ar" dir="rtl">"#))
        XCTAssertTrue(html(ConfigPage.page(.ready)).contains(#"<html lang="en" dir="ltr">"#))
    }

    /// Every language keeps the page's links and command, and escapes its own words.
    func testEveryLanguageKeepsTheLinksAndCommand() {
        let languages = Copy.bundle.localizations.filter { $0 != "Base" }
        XCTAssertGreaterThan(languages.count, 18)
        for language in languages {
            let page = html(ConfigPage.page(.ready, language: language))
            for kept in [#"href="https://apps.apple.com/app/wireguard/id1451685025""#, #"href="https://www.wireguard.com/install/""#, "<code>sudo wg-quick up</code>", ConfigPage.token] {
                XCTAssertTrue(page.contains(kept), "\(language) \(kept)")
            }
            XCTAssertFalse(page.contains("\u{1}"), language)
            if language != "en" { XCTAssertFalse(page.contains("Then import it in the WireGuard app."), language) }
            for state in [ConfigPage.State.openTether, .openAddDevice, .noConfig] where language != "en" {
                XCTAssertFalse(html(ConfigPage.page(state, stale: .oldKeys, language: language)).contains("on the iPhone,"), language)
            }
        }
    }

    /// The handler answers each visitor in their own language.
    func testTheHandlerAnswersInTheVisitorsLanguage() {
        for language in ["de", "ja"] {
            let inputs = ConfigPageHandler.Inputs(letIn: false, onScreen: true, ready: nil, host: nil, config: nil,
                                                  stale: [], hosts: [], now: Date(), nonce: "n", language: language)
            var handler = ConfigPageHandler()
            XCTAssertEqual(handler.answer(.page, from: "172.20.10.2", inputs),
                           .answer(ConfigPage.page(.openAddDevice, tunnel: .notConnected, nonce: "n", language: language)))
        }
    }
}
