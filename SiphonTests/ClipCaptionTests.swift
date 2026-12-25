import Foundation
import Testing
@testable import Siphon

struct ClipCaptionTests {
    @Test func parsesCueTimesIdentifiersAndSettings() throws {
        let source = """
        WEBVTT Example
        Kind: captions
        Language: en

        opening
        00:04.125 --> 00:06.500 align:start position:20%
        First line
        Second line

        01:02:03.004 --> 01:02:05.000
        Later
        """
        let captions = ClipSubtitles.parse("\u{FEFF}" + source.replacingOccurrences(of: "\n", with: "\r\n"))

        #expect(captions.count == 2)
        let first = try #require(captions.first)
        #expect(first.start == 4.125)
        #expect(first.end == 6.5)
        #expect(first.text == "First line\nSecond line")
        let second = try #require(captions.last)
        #expect(second.start == 3723.004)
        #expect(second.end == 3725)
        #expect(second.text == "Later")
    }

    @Test func removesPresentationMarkupAndDecodesEscapesOnce() throws {
        let source = """
        WEBVTT

        00:01.000 --> 00:04.000
        <v Speaker><c.green><i>Go</i> &amp; see<00:02.000> &lt;there&gt; &amp;lt;</c></v>
        <ruby>漢<rt>かん</rt></ruby>&nbsp;A&lrm;&rlm;
        """
        let caption = try #require(ClipSubtitles.parse(source).first)
        #expect(caption.text == "Go & see <there> &lt;\n漢\u{00A0}A\u{200E}\u{200F}")
    }

    @Test func skipsInvalidAndMetadataBlocksAndKeepsLaterCues() {
        let source = """
        WEBVTT

        NOTE a comment
        00:01.000 --> 00:02.000
        Hidden

        STYLE
        ::cue { color: yellow; }

        REGION
        id:example
        width:40%

        00:04.000 --> 00:03.000
        Reversed

        00:04.000 --> 00:04.000
        Zero duration

        00:60.000 --> 01:01.000
        Invalid seconds

        00:03.00 --> 00:04.000
        Invalid milliseconds

        00:05.000 --> 00:06.000
        <c></c>

        cue
        00:07.000 --> 00:08.000
        Visible
        """
        let captions = ClipSubtitles.parse(source)
        #expect(captions.map(\.text) == ["Visible"])
        #expect(captions.map(\.start) == [7])
    }

    @Test func handlesMissingCuesAndCarriageReturnLineEndings() {
        #expect(ClipSubtitles.parse("").isEmpty)
        #expect(ClipSubtitles.parse("WEBVTT\n\nNOTE no cues").isEmpty)
        let captions = ClipSubtitles.parse("WEBVTT\r\r00:00.000 --> 00:01.000\rFirst\r\r00:01.000 --> 00:02.000\rSecond")
        #expect(captions.map(\.text) == ["First", "Second"])
    }
}
