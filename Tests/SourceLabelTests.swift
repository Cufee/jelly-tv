import XCTest
@testable import JellyTV

final class SourceLabelTests: XCTestCase {
    /// HdHub puts host, size and the whole filename on the line that holds the resolution; the label
    /// once showed that entire line as the "resolution".
    func testAnHdHubNameYieldsItsHostAndResolutionNotTheWholeLine() throws {
        let json = """
        {"Id":"a","Name":"HdHub 1080p\\n[Example] [💾 2 GB] Sample S01E01 1080p [Hindi + English]\\nHindi",
         "Remux":{"ProviderInfo":{"source":"HdHub","name":"HdHub 1080p"},"Source":"filename_guess"}}
        """
        let source = try JSONDecoder().decode(MediaSource.self, from: Data(json.utf8))
        let label = SourceLabel(source)
        XCTAssertEqual(label.title, "HdHub · 1080p")
        XCTAssertEqual(label.host, "Example")
        XCTAssertTrue(label.detail.contains("Example"))
    }

    func testA2160pNameReadsAs4KAndPartialTokensDont() {
        XCTAssertEqual(SourceLabel.resolutionToken("Sample.2024.2160p.WEB-DL"), "4K")
        XCTAssertNil(SourceLabel.resolutionToken("Sample.2024.WEB-DL.x1080"))
    }
}
