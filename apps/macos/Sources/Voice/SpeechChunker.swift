import Foundation

/// Splits streamed `say` chunks into complete sentences so speech starts as
/// soon as the first sentence exists.
public struct SpeechChunker: Sendable {
    private var buffer = ""

    public init() {}

    public mutating func reset() {
        buffer = ""
    }

    public mutating func append(_ chunk: String) -> [String] {
        guard !chunk.isEmpty else { return [] }
        buffer += chunk
        return drainCompleteSentences()
    }

    public mutating func flush() -> String? {
        let remainder = buffer.trimmingCharacters(in: .whitespacesAndNewlines)
        buffer = ""
        return remainder.isEmpty ? nil : remainder
    }

    private mutating func drainCompleteSentences() -> [String] {
        var sentences: [String] = []
        var sentenceStart = buffer.startIndex
        var index = buffer.startIndex

        while index < buffer.endIndex {
            let character = buffer[index]
            if character == "\n" {
                appendSentence(String(buffer[sentenceStart..<index]), to: &sentences)
                index = buffer.index(after: index)
                sentenceStart = index
                continue
            }
            if isSentenceTerminator(character) {
                var end = buffer.index(after: index)
                while end < buffer.endIndex, isClosingCharacter(buffer[end]) {
                    end = buffer.index(after: end)
                }
                let atEnd = end == buffer.endIndex
                let nextIsSpace = !atEnd && buffer[end].isWhitespace
                if isCJKPunctuation(character) || atEnd || nextIsSpace {
                    appendSentence(String(buffer[sentenceStart..<end]), to: &sentences)
                    var next = end
                    while next < buffer.endIndex,
                          buffer[next].isWhitespace,
                          buffer[next] != "\n" {
                        next = buffer.index(after: next)
                    }
                    index = next
                    sentenceStart = next
                    continue
                }
            }
            index = buffer.index(after: index)
        }

        if sentenceStart > buffer.startIndex {
            buffer = String(buffer[sentenceStart...])
        }
        return sentences
    }

    private func appendSentence(_ raw: String, to sentences: inout [String]) {
        let sentence = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if !sentence.isEmpty {
            sentences.append(sentence)
        }
    }

    private func isSentenceTerminator(_ character: Character) -> Bool {
        switch character {
        case ".", "!", "?", "…", "。", "！", "？":
            return true
        default:
            return false
        }
    }

    private func isCJKPunctuation(_ character: Character) -> Bool {
        switch character {
        case "。", "！", "？":
            return true
        default:
            return false
        }
    }

    private func isClosingCharacter(_ character: Character) -> Bool {
        switch character {
        case "\"", "'", "”", "’", ")", "]", "}":
            return true
        default:
            return false
        }
    }
}
