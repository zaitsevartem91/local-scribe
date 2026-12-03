import XCTest
@testable import LocalScribeCore
final class TranscriptTests: XCTestCase {
    func testWhisperRoundingPastEndPreservesFinalWord() {
        let result = WhisperWordNormalizer.normalize(startMilliseconds: 36290, endMilliseconds: 36390, text: " morning.", duration: 36.282625)
        XCTAssertEqual(result?.text, " morning.")
        XCTAssertEqual(result?.end, 36.282625)
        XCTAssertNotNil(result)
        XCTAssertNil(WhisperWordNormalizer.normalize(startMilliseconds: 99999, endMilliseconds: 100000, text: "outside", duration: 36.282625))
    }
    func testWordsFollowSpeakersInsteadOfAlternatingByParagraph() {
        let words = [WordSpan(start: 0, end: 0.4, text: " Привет"), WordSpan(start: 0.5, end: 0.9, text: ", мир!"), WordSpan(start: 1.1, end: 1.5, text: " Добрый день."), WordSpan(start: 2, end: 2.5, text: " Снова я.")]
        let turns = [SpeakerTurn(start: 0, end: 1, speakerID: "A"), SpeakerTurn(start: 1, end: 1.8, speakerID: "B"), SpeakerTurn(start: 2, end: 3, speakerID: "A")]
        let result = SpeakerMapper.assign(words: words, turns: turns, offset: 4)
        XCTAssertEqual(result.map(\.speakerID), ["A", "B", "A"])
        XCTAssertEqual(result.first?.start, 4)
        XCTAssertEqual(result.first?.text, "Привет, мир!")
        XCTAssertEqual(result.last?.end, 6.5)
    }
    func testUncoveredSpeechIsUnknownAndLongPausesAreNotMerged() {
        let turns = [SpeakerTurn(start: 0, end: 1, speakerID: "A"), SpeakerTurn(start: 7, end: 8, speakerID: "A")]
        let words = [WordSpan(start: 0, end: 0.5, text: "One"), WordSpan(start: 4, end: 5, text: "Unknown"), WordSpan(start: 7, end: 7.5, text: "Again")]
        XCTAssertEqual(SpeakerMapper.assign(words: words, turns: turns).map(\.speakerID), ["A", "unknown", "A"])
        XCTAssertEqual(SpeakerMapper.assign(words: [words[0], words[2]], turns: turns).count, 2)
    }
    func testOverlapChoosesLargestIntersectionAndIgnoresInvalidWords() {
        let turns = [SpeakerTurn(start: 0, end: 1, speakerID: "A"), SpeakerTurn(start: 0.8, end: 2, speakerID: "B")]
        let words = [WordSpan(start: 0.9, end: 1.5, text: "test"), WordSpan(start: 2, end: 1, text: "invalid"), WordSpan(start: .nan, end: 3, text: "bad"), WordSpan(start: 4, end: 5, text: " ")]
        let result = SpeakerMapper.assign(words: words, turns: turns)
        XCTAssertEqual(result.count, 1)
        XCTAssertEqual(result.first?.speakerID, "B")
    }
    func testTimestampDoesNotWrapAfterOneHour() {
        XCTAssertEqual(TranscriptExporter.timestamp(3661.2), "01:01:01")
        XCTAssertEqual(TranscriptExporter.timestamp(61), "01:01")
        XCTAssertEqual(TranscriptExporter.timestamp(-1), "00:00")
    }
    func testExportUsesRenamedSpeakersAndPreservesRussian() {
        let result = TranscriptExporter.text(title: "План", date: Date(timeIntervalSince1970: 0), segments: [TranscriptSegment(start: 2, end: 3, speakerID: "remote-1", text: "Привет, мир!")], names: ["remote-1": "Анна"], markdown: true)
        XCTAssertTrue(result.contains("# План"))
        XCTAssertTrue(result.contains("**Анна**"))
        XCTAssertTrue(result.contains("00:02"))
        XCTAssertTrue(result.contains("Привет, мир!"))
    }
}
