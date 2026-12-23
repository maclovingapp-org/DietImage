import Foundation
import DietImageKit
import Testing

@Suite("Format sniffing")
struct FormatSnifferTests {
    @Test func detectsCommonSignatures() {
        #expect(FormatSniffer.sniff(data: Data([0xFF, 0xD8, 0xFF, 0xE0, 0, 0])) == .format(.jpeg))
        #expect(FormatSniffer.sniff(data: Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0, 0])) == .format(.png))
        #expect(FormatSniffer.sniff(data: Data("GIF89a......".utf8)) == .format(.gif))
        #expect(FormatSniffer.sniff(data: Data("RIFF\u{0}\u{0}\u{0}\u{0}WEBPVP8 ".utf8)) == .format(.webp))
        #expect(FormatSniffer.sniff(data: Data([0x49, 0x49, 0x2A, 0x00, 8, 0, 0, 0])) == .format(.tiff))
        #expect(FormatSniffer.sniff(data: Data([0xFF, 0x0A, 0xFA, 0x7F, 0, 0])) == .format(.jxl))
        #expect(FormatSniffer.sniff(data: Data([0, 0, 0, 0x0C, 0x4A, 0x58, 0x4C, 0x20, 0x0D, 0x0A, 0x87, 0x0A, 0, 0])) == .format(.jxl))
        #expect(FormatSniffer.sniff(data: Data("<?xml version=\"1.0\"?>\n<!-- c -->\n<svg xmlns=\"http://www.w3.org/2000/svg\"/>".utf8)) == .format(.svg))
    }
}
