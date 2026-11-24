import XCTest
@testable import PearlVoice

final class SentenceChunkerTests: XCTestCase {
    func testNoEmissionBelowMinimumLengthEvenWithPunctuation() {
        let chunker = SentenceChunker()
        let chunks = chunker.append(token: "Hi. OK!")
        XCTAssertEqual(chunks, [])
        XCTAssertEqual(chunker.finish(), ["Hi. OK!"])
    }

    func testEmissionAtSentenceBoundaryOnceAtLeast18Characters() {
        let chunker = SentenceChunker()
        let chunks = chunker.append(token: "Hello world, today.")
        XCTAssertEqual(chunks, ["Hello world, today."])
        XCTAssertEqual(chunker.finish(), [])
    }

    func testMultipleSentencesInSingleAppend() {
        let chunker = SentenceChunker()
        let chunks = chunker.append(token: "First sentence is long. Second sentence is also long.")
        XCTAssertEqual(chunks, [
            "First sentence is long.",
            "Second sentence is also long."
        ])
        XCTAssertEqual(chunker.finish(), [])
    }

    func testTokenByTokenStreamingMatchesSingleAppend() {
        let text = "Streaming tokens into a sentence. Another one follows."

        let single = SentenceChunker()
        var singleChunks = single.append(token: text)
        singleChunks.append(contentsOf: single.finish())

        let streamed = SentenceChunker()
        var streamedChunks: [String] = []
        var index = text.startIndex
        while index < text.endIndex {
            let next = text.index(index, offsetBy: 3, limitedBy: text.endIndex) ?? text.endIndex
            streamedChunks.append(contentsOf: streamed.append(token: String(text[index..<next])))
            index = next
        }
        streamedChunks.append(contentsOf: streamed.finish())

        XCTAssertEqual(streamedChunks, singleChunks)
    }

    func testClauseBoundariesAreValidBreaks() {
        let commaChunker = SentenceChunker()
        XCTAssertEqual(commaChunker.append(token: "This is a long clause, and more"), ["This is a long clause,"])
        XCTAssertEqual(commaChunker.finish(), ["and more"])

        let colonChunker = SentenceChunker()
        XCTAssertEqual(colonChunker.append(token: "Here is a long list: item one"), ["Here is a long list:"])
        XCTAssertEqual(colonChunker.finish(), ["item one"])

        let semicolonChunker = SentenceChunker()
        XCTAssertEqual(semicolonChunker.append(token: "First part is long; second part"), ["First part is long;"])
        XCTAssertEqual(semicolonChunker.finish(), ["second part"])
    }

    func testFinishReturnsTrailingFragmentAndClearsBuffer() {
        let chunker = SentenceChunker()
        XCTAssertEqual(chunker.append(token: "short fragment"), [])
        XCTAssertEqual(chunker.finish(), ["short fragment"])
        XCTAssertEqual(chunker.finish(), [])
    }

    func testFinishOnEmptyChunkerReturnsEmpty() {
        let chunker = SentenceChunker()
        XCTAssertEqual(chunker.finish(), [])
    }

    func testResetDiscardsBufferedText() {
        let chunker = SentenceChunker()
        XCTAssertEqual(chunker.append(token: "buffered text"), [])
        chunker.reset()
        XCTAssertEqual(chunker.finish(), [])
    }

    func testWhitespaceOnlyInputYieldsNoChunks() {
        let chunker = SentenceChunker()
        XCTAssertEqual(chunker.append(token: "   \n\t   "), [])
        XCTAssertEqual(chunker.finish(), [])
    }
}
