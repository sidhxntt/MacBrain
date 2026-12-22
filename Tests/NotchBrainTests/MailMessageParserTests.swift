import Foundation
import Testing
@testable import NotchBrain

@Suite("Mail message parsing")
struct MailMessageParserTests {
    /// Builds a message with CRLF line endings, as mail is stored on disk.
    private func message(_ lines: [String]) -> Data {
        Data(lines.joined(separator: "\r\n").utf8)
    }

    @Test("A multipart/alternative message yields its quoted-printable plain part, not the HTML")
    func prefersPlainTextAlternative() {
        let data = message([
            "From: =?UTF-8?B?QW5uYSBFeGFtcGxl?= <anna@fixture.example>",
            "To: reader@fixture.example",
            "Subject: =?UTF-8?Q?Caf=C3=A9_menu?= =?UTF-8?Q?_for_Friday?=",
            "MIME-Version: 1.0",
            "Content-Type: multipart/alternative;",
            "\tboundary=\"=_alt-boundary\"",
            "",
            "This is a multi-part message in MIME format.",
            "--=_alt-boundary",
            "Content-Type: text/plain; charset=\"utf-8\"",
            "Content-Transfer-Encoding: quoted-printable",
            "",
            "The caf=C3=A9 opens at nine and the long line continues past the soft bre=",
            "ak without a gap.",
            "Total =3D 42 euros.",
            "--=_alt-boundary",
            "Content-Type: text/html; charset=\"utf-8\"",
            "Content-Transfer-Encoding: quoted-printable",
            "",
            "<html><body><p>HTML ONLY MARKER</p></body></html>",
            "--=_alt-boundary--",
            "",
        ])

        let content = MailMessageParser.parse(data)

        #expect(content.body == "The café opens at nine and the long line continues past the soft break without a gap.\nTotal = 42 euros.")
        #expect(!content.body.contains("HTML ONLY MARKER"))
        #expect(!content.body.contains("multi-part message"))
        #expect(content.subject == "Café menu for Friday")
        #expect(content.from == "Anna Example <anna@fixture.example>")
        #expect(content.to == "reader@fixture.example")
        #expect(!content.wasTruncated)
    }

    @Test("A base64 text part is decoded")
    func decodesBase64Text() {
        let body = "Quarterly figures are attached.\nRevenue grew by 12 percent — well above plan."
        let encoded = Data(body.utf8).base64EncodedString(options: [.lineLength76Characters, .endLineWithCarriageReturn, .endLineWithLineFeed])
        let data = message([
            "Subject: Figures",
            "Content-Type: text/plain; charset=UTF-8",
            "Content-Transfer-Encoding: base64",
            "",
            encoded,
            "",
        ])

        #expect(MailMessageParser.parse(data).body == body)
    }

    @Test("Non-UTF-8 charsets are decoded", arguments: [
        ("iso-8859-1", String.Encoding.isoLatin1, "Größe und Qualität: très bien"),
        ("windows-1252", String.Encoding.windowsCP1252, "Price: 15 € — “quoted”"),
        ("ISO-2022-JP", String.Encoding.iso2022JP, "こんにちは、会議は三時です"),
        ("Shift_JIS", String.Encoding.shiftJIS, "請求書を送ります"),
    ])
    func decodesLegacyCharsets(charset: String, encoding: String.Encoding, text: String) throws {
        let raw = try #require(text.data(using: encoding))
        var data = message([
            "Subject: Charset",
            "Content-Type: text/plain; charset=\(charset)",
            "Content-Transfer-Encoding: 8bit",
            "",
            "",
        ])
        data.append(raw)

        #expect(MailMessageParser.parse(data).body == text)
    }

    @Test("A quoted-printable part in a non-UTF-8 charset is decoded")
    func decodesQuotedPrintableLatin1() {
        let data = message([
            "Content-Type: text/plain; charset=ISO-8859-1",
            "Content-Transfer-Encoding: quoted-printable",
            "",
            "Le d=E9jeuner est pr=EAt.",
        ])

        #expect(MailMessageParser.parse(data).body == "Le déjeuner est prêt.")
    }

    @Test("A UTF-8 body cut off mid-character keeps its text instead of turning into mojibake")
    func decodesDamagedUTF8Lossily() {
        let text = "Résumé reçu — très bien, à bientôt"
        var bytes = Array(text.utf8)
        bytes.removeLast()  // cuts the final "t"; then cut inside the "ô" before it
        while bytes.last.map({ $0 < 0x80 }) == true { bytes.removeLast() }
        bytes.removeLast()

        // Declared UTF-8.
        var declared = message(["Content-Type: text/plain; charset=utf-8", "", ""])
        declared.append(contentsOf: bytes)
        let declaredBody = MailMessageParser.parse(declared).body
        #expect(declaredBody.hasPrefix("Résumé reçu — très bien, à bi"))
        #expect(!declaredBody.contains("Ã"))

        // No charset declared, but the bytes are plainly UTF-8.
        var undeclared = message(["Content-Type: text/plain", "", ""])
        undeclared.append(contentsOf: bytes)
        #expect(MailMessageParser.parse(undeclared).body.hasPrefix("Résumé reçu — très bien, à bi"))

        // One stray byte in the middle of otherwise valid UTF-8.
        var damaged = Array("Prix: 15 € — café".utf8)
        damaged.insert(0xFF, at: 5)
        #expect(MailMessageParser.string(from: damaged, charset: nil).contains("€ — café"))

        // A single-byte charset with no declaration is still read as one.
        let latin = Array("Größe und Qualität".data(using: .isoLatin1)!)
        #expect(MailMessageParser.string(from: latin, charset: nil) == "Größe und Qualität")
        #expect(MailMessageParser.string(from: latin, charset: "x-unknown-charset") == "Größe und Qualität")
    }

    @Test("A boundary that only starts like another one is not mistaken for it")
    func matchesWholeBoundaries() {
        let data = message([
            "Content-Type: multipart/mixed; boundary=\"part\"",
            "",
            "--part",
            "Content-Type: multipart/alternative; boundary=\"part-inner\"",
            "",
            "--part-inner",
            "Content-Type: text/plain; charset=utf-8",
            "",
            "Inner plain text.",
            "--part-inner",
            "Content-Type: text/html; charset=utf-8",
            "",
            "<p>INNER HTML MARKER</p>",
            "--part-inner--",
            "--part  ",
            "Content-Type: text/plain; charset=utf-8",
            "",
            "Outer footer.",
            "--part--",
        ])

        #expect(MailMessageParser.parse(data).body == "Inner plain text.\n\nOuter footer.")
    }

    @Test("HTML whose head is never closed still yields its body, and common entities are decoded")
    func toleratesUnclosedHeadAndDecodesEntities() {
        let unclosed = "<html><head><title>Hidden title</title><style>p{color:red}</style><BODY class=\"x\"><p>Visible body text.</p></body></html>"
        let body = HTMLTextExtractor.text(fromHTML: unclosed)
        #expect(body == "Visible body text.")

        // A head that is closed, and one with no body at all, behave as before.
        #expect(HTMLTextExtractor.text(fromHTML: "<head><title>T</title></head><p>After head</p>") == "After head")
        #expect(HTMLTextExtractor.text(fromHTML: "<head><title>Only a head") == "")

        let entities = "<p>Caf&eacute; &Agrave; la carte &ndash; &Uuml;ber &ntilde; &szlig; &yuml; &times; &divide; &frac12; &laquo;x&raquo; &bdquo;y&ldquo; &dagger; &le; &oelig; &copy;&nbsp;2026&shy;&zwnj;</p>"
        #expect(
            HTMLTextExtractor.text(fromHTML: entities)
                == "Café À la carte – Über ñ ß ÿ × ÷ ½ «x» „y“ † ≤ œ © 2026"
        )
        // Unknown names are left as written.
        #expect(HTMLTextExtractor.text(fromHTML: "<p>A &notanentity; B</p>") == "A &notanentity; B")
    }

    @Test("An HTML-only message is reduced to readable text")
    func stripsHTML() {
        let data = message([
            "Content-Type: text/html; charset=utf-8",
            "",
            "<!DOCTYPE html><html><head><title>Ignored title</title>",
            "<style>p { color: red; } .x > a { display: none }</style></head>",
            "<body><!-- hidden comment --><script>var leaked = 'SCRIPT MARKER';</script>",
            "<h1>Order&nbsp;confirmed</h1>",
            "<p>Hello &amp; welcome, your total is &pound;20 &#8212; paid &#x2713;.</p>",
            "<table><tr><td>Item</td><td>Qty</td></tr><tr><td>Lamp</td><td>2</td></tr></table>",
            "<div>Line one<br>Line two</div>",
            "<a href=\"https://fixture.example/track?a=1>2\">Track   your\norder</a>",
            "</body></html>",
        ])

        let body = MailMessageParser.parse(data).body

        #expect(body.contains("Order confirmed"))
        #expect(body.contains("Hello & welcome, your total is £20 — paid ✓."))
        #expect(body.contains("Item Qty"))
        #expect(body.contains("Lamp 2"))
        #expect(body.contains("Line one\nLine two"))
        #expect(body.contains("Track your order"))
        for unwanted in ["SCRIPT MARKER", "color: red", "hidden comment", "Ignored title", "<", "fixture.example/track"] {
            #expect(!body.contains(unwanted), "\(unwanted) should have been removed")
        }
    }

    @Test("When the plain alternative is empty the HTML alternative is used")
    func fallsBackToHTMLAlternative() {
        let data = message([
            "Content-Type: multipart/alternative; boundary=b1",
            "",
            "--b1",
            "Content-Type: text/plain; charset=utf-8",
            "",
            "   ",
            "--b1",
            "Content-Type: text/html; charset=utf-8",
            "",
            "<p>Only the HTML part has words.</p>",
            "--b1--",
        ])

        #expect(MailMessageParser.parse(data).body == "Only the HTML part has words.")
    }

    @Test("Nested multiparts contribute their text and attachments are ignored")
    func walksNestedMultipartsAndSkipsAttachments() {
        let attachment = Data("ATTACHMENT MARKER".utf8).base64EncodedString()
        let data = message([
            "Content-Type: multipart/mixed; boundary=\"outer\"",
            "",
            "--outer",
            "Content-Type: multipart/alternative; boundary=\"inner\"",
            "",
            "--inner",
            "Content-Type: multipart/related; boundary=\"related\"",
            "",
            "--related",
            "Content-Type: text/html; charset=utf-8",
            "",
            "<p>Rich version</p>",
            "--related",
            "Content-Type: image/png",
            "Content-Transfer-Encoding: base64",
            "",
            "iVBORw0KGgo=",
            "--related--",
            "--inner",
            "Content-Type: text/plain; charset=utf-8",
            "",
            "Plain version of the note.",
            "--inner--",
            "--outer",
            "Content-Type: text/plain; name=\"notes.txt\"",
            "Content-Disposition: attachment; filename=\"notes.txt\"",
            "",
            "TEXT ATTACHMENT MARKER",
            "--outer",
            "Content-Type: application/pdf; name=\"report.pdf\"",
            "Content-Transfer-Encoding: base64",
            "Content-Disposition: attachment; filename=\"report.pdf\"",
            "",
            attachment,
            "--outer",
            "Content-Type: text/plain; charset=utf-8",
            "",
            "Sent from the footer.",
            "--outer--",
        ])

        let body = MailMessageParser.parse(data).body

        #expect(body == "Plain version of the note.\n\nSent from the footer.")
    }

    @Test("A message cut off before its closing boundary still yields its text")
    func toleratesTruncatedMultipart() {
        let data = message([
            "Content-Type: multipart/mixed; boundary=cut",
            "",
            "--cut",
            "Content-Type: text/plain; charset=utf-8",
            "",
            "The text part arrived.",
            "--cut",
            "Content-Type: application/zip",
            "Content-Transfer-Encoding: base64",
            "",
            "UEsDBBQAAAAIAA",
        ])

        #expect(MailMessageParser.parse(data).body == "The text part arrived.")
    }

    @Test("The body is capped at 64 KiB on a character boundary")
    func capsBodySize() {
        // Three-byte characters, so the cap cannot land between characters by luck.
        let longBody = String(repeating: "日本語のテキスト ", count: 12_000)
        let data = message(["Content-Type: text/plain; charset=utf-8", "", longBody])

        let content = MailMessageParser.parse(data)

        #expect(content.wasTruncated)
        #expect(content.body.utf8.count <= 64 * 1024)
        #expect(content.body.utf8.count > 64 * 1024 - 4)
        #expect(longBody.hasPrefix(content.body))
        #expect(MailMessageParser.parse(data, bodyLimit: 10).body == "日本語")
    }

    @Test("The message is taken out of its .emlx container")
    func unwrapsEMLXContainer() {
        let inner = MailStoreFixture.plainMessage(subject: "Wrapped", body: "Inside the container.")
        let container = MailStoreFixture.emlx(wrapping: inner)

        #expect(MailMessageParser.messageData(fromEMLX: container) == inner)
        let content = MailMessageParser.parse(MailMessageParser.messageData(fromEMLX: container))
        #expect(content.body == "Inside the container.")
        #expect(content.subject == "Wrapped")
        #expect(!content.body.contains("plist"))

        // A prefix of the file (large messages are not read whole) keeps what was read.
        let prefix = container.prefix(container.count - inner.count / 2 - 150)
        #expect(inner.starts(with: MailMessageParser.messageData(fromEMLX: Data(prefix))))
        // Bytes that are not a container are passed through.
        #expect(MailMessageParser.messageData(fromEMLX: inner) == inner)
    }

    @Test("Encoded words in headers are decoded and joined")
    func decodesEncodedWords() {
        #expect(MailMessageParser.decodeEncodedWords("=?ISO-8859-1?Q?R=E9union_demain?=") == "Réunion demain")
        #expect(
            MailMessageParser.decodeEncodedWords("Re: =?utf-8?B?5pel5pys6Kqe?=  =?utf-8?B?44Gu5Lu25ZCN?= (fwd)")
                == "Re: 日本語の件名 (fwd)"
        )
        #expect(MailMessageParser.decodeEncodedWords("Plain subject") == "Plain subject")
        #expect(MailMessageParser.decodeEncodedWords("Broken =?utf-8?B?") == "Broken =?utf-8?B?")
    }

    @Test("A display name and address are separated")
    func splitsAddresses() {
        let named = MailMessageParser.splitAddress("\"Anna Example\" <anna@fixture.example>")
        #expect(named.name == "Anna Example")
        #expect(named.address == "anna@fixture.example")
        let bare = MailMessageParser.splitAddress("anna@fixture.example")
        #expect(bare.name == "")
        #expect(bare.address == "anna@fixture.example")
    }
}

@Suite("Library sync state")
struct LibrarySyncStateTests {
    @Test("State survives a round trip through connector fingerprints")
    func roundTrips() {
        var state = LibrarySyncState(formatVersion: 3)
        state.attributes["timeZone"] = "Asia/Kolkata"
        state.setEntry(.init(fingerprint: 0xDEAD_BEEF_1234_5678, needsRetry: true), forKey: "<message-1@fixture.example>")
        state.setEntry(.init(fingerprint: 7), forKey: "messages:+15550100:2026-08-24")

        let stored = state.fileFingerprints
        let restored = LibrarySyncState(fileFingerprints: stored, formatVersion: 3)

        #expect(restored == state)
        #expect(restored.count == 2)
        #expect(restored.attributes["timeZone"] == "Asia/Kolkata")
        let entry = restored.entry(forKey: "<message-1@fixture.example>")
        #expect(entry?.needsRetry == true)
        #expect(entry?.isPresenceOnly == false)
        #expect(entry?.matches(fingerprint: 0xDEAD_BEEF_1234_5678) == true)
        #expect(entry?.matches(fingerprint: 0xDEAD_BEEF_1234_5679) == false)
        #expect(restored.entry(forKey: "messages:+15550100:2026-08-24")?.needsRetry == false)
        #expect(restored.entry(forKey: "unknown") == nil)
        // Deterministic, so an unchanged library leaves the saved record unchanged.
        #expect(restored.fileFingerprints == stored)
        #expect(stored.count == 1)
    }

    @Test("State written by another format version proves presence but never matches")
    func keepsOtherVersionsForPresenceOnly() {
        var state = LibrarySyncState(formatVersion: 1)
        state.attributes["timeZone"] = "Asia/Kolkata"
        state.setEntry(.init(fingerprint: 1), forKey: "item")

        let restored = LibrarySyncState(fileFingerprints: state.fileFingerprints, formatVersion: 2)

        #expect(restored.count == 1)
        let entry = restored.entry(forKey: "item")
        #expect(entry?.isPresenceOnly == true)
        #expect(entry?.matches(fingerprint: 1) == false)
        // Settings that keep identifiers stable survive the format change.
        #expect(restored.attributes["timeZone"] == "Asia/Kolkata")

        // Carried into the new state, it is still presence-only after another round trip.
        var next = LibrarySyncState(formatVersion: 2)
        next.setEntry(try! #require(entry), forKey: "item")
        let again = LibrarySyncState(fileFingerprints: next.fileFingerprints, formatVersion: 2)
        #expect(again.entry(forKey: "item")?.matches(fingerprint: 1) == false)

        #expect(LibrarySyncState(fileFingerprints: [:], formatVersion: 1).count == 0)
    }

    @Test("The stable hash does not vary between runs")
    func hashIsStable() {
        // FNV-1a of "a" followed by the 0xFF terminator.
        var expected: UInt64 = 0xcbf2_9ce4_8422_2325
        for byte in [UInt8(ascii: "a"), 0xFF] {
            expected = (expected ^ UInt64(byte)) &* 0x0000_0100_0000_01B3
        }
        #expect(StableHasher.hash("a") == expected)
        #expect(StableHasher.hash("ab") != StableHasher.hash("ba"))
    }

    @Test("Metadata dates are fixed-format UTC instants that sort as text")
    func rendersUTCInstants() throws {
        let earlier = Date(timeIntervalSince1970: 1_787_572_809.75)
        let later = Date(timeIntervalSince1970: 1_787_580_000)
        #expect(ConnectorMetadataDate.instantString(earlier) == "2026-08-24T12:00:09Z")
        #expect(ConnectorMetadataDate.instantString(later) == "2026-08-24T14:00:00Z")
        #expect(ConnectorMetadataDate.instantString(earlier) < ConnectorMetadataDate.instantString(later))
        #expect(try Date(ConnectorMetadataDate.instantString(later), strategy: .iso8601) == later)
    }

    @Test("Dates shown in document text carry the zone's offset")
    func rendersZonedDates() throws {
        // 2026-08-24T12:00:09Z
        let date = Date(timeIntervalSince1970: 1_787_572_809)
        let kolkata = ZonedDateParts(date: date, timeZone: try #require(TimeZone(identifier: "Asia/Kolkata")))
        #expect(kolkata.iso8601 == "2026-08-24T17:30:09+05:30")
        #expect(kolkata.longDate == "Monday, 24 August 2026")
        #expect(kolkata.clockTime == "17:30")

        let losAngeles = ZonedDateParts(date: date, timeZone: try #require(TimeZone(identifier: "America/Los_Angeles")))
        #expect(losAngeles.iso8601 == "2026-08-24T05:00:09-07:00")

        let utc = ZonedDateParts(date: Date(timeIntervalSince1970: -1), timeZone: try #require(TimeZone(identifier: "UTC")))
        #expect(utc.iso8601 == "1969-12-31T23:59:59+00:00")
        #expect(utc.longDate == "Wednesday, 31 December 1969")

        // The stored form parses back to the same instant with the app's metadata date parser.
        #expect(try Date(kolkata.iso8601, strategy: .iso8601) == date)
        #expect(try Date(losAngeles.iso8601, strategy: .iso8601) == date)
        #expect(ZonedDateParts.isoDate(forDayNumber: kolkata.dayNumber) == "2026-08-24")
        #expect(ZonedDateParts.longDate(forDayNumber: 0) == "Thursday, 1 January 1970")
        #expect(ZonedDateParts.isoDate(forDayNumber: 19_782) == "2024-02-29")
    }

    @Test("A corrupt date is clamped rather than trapping")
    func clampsCorruptDates() throws {
        let utc = try #require(TimeZone(identifier: "UTC"))
        #expect(ZonedDateParts(date: Date(timeIntervalSince1970: 1e300), timeZone: utc).year == 9999)
        #expect(ZonedDateParts(date: Date(timeIntervalSince1970: -1e300), timeZone: utc).year == 1)
        #expect(ZonedDateParts(date: Date(timeIntervalSince1970: .infinity), timeZone: utc).isoDate == "1970-01-01")
        #expect(ZonedDateParts(date: Date(timeIntervalSince1970: .nan), timeZone: utc).isoDate == "1970-01-01")
    }
}
