import Foundation

// MARK: - FTS5 Query Builder

/// Turns free-form user text into a safe FTS5 MATCH expression and decides
/// how many query terms a candidate must contain to count as relevant.
///
/// Stopwords (articles, pronouns, auxiliaries, prepositions, number words and
/// conversational filler) and tokens shorter than three characters are dropped
/// so that phrasing like "tell me a one line joke" only retrieves on "joke".
enum FTSQueryBuilder {

    /// A prepared retrieval plan for one user query.
    struct Plan: Equatable {
        /// Safe FTS5 expression: each term quoted and prefix-matched, OR-joined.
        let match: String
        /// Lowercased content terms (stopwords removed, deduplicated, order preserved).
        let terms: [String]
        /// Minimum number of distinct terms a candidate must contain.
        let minimumMatches: Int
    }

    /// Builds a retrieval plan, or `nil` when no content terms remain.
    static func plan(for query: String) -> Plan? {
        let terms = contentTerms(in: query)
        guard !terms.isEmpty else { return nil }

        let match = terms
            .map { "\"\(escape($0))\"*" }
            .joined(separator: " OR ")

        // Queries with three or more content terms need at least two matches
        // so a single incidental word cannot pull in an unrelated memory.
        let minimum = terms.count >= 3 ? 2 : 1
        return Plan(match: match, terms: terms, minimumMatches: minimum)
    }

    /// Lowercased alphanumeric tokens of length >= 3 that are not stopwords.
    static func contentTerms(in text: String) -> [String] {
        var seen = Set<String>()
        var ordered: [String] = []
        for token in tokenize(text) where token.count >= 3 && !stopwords.contains(token) {
            if seen.insert(token).inserted {
                ordered.append(token)
            }
        }
        return ordered
    }

    /// Counts how many of `terms` appear (as a word prefix, matching FTS5 `"term"*`)
    /// in `content`.
    static func matchCount(of terms: [String], in content: String) -> Int {
        let contentTokens = tokenize(content)
        return terms.reduce(0) { count, term in
            contentTokens.contains(where: { $0.hasPrefix(term) }) ? count + 1 : count
        }
    }

    // MARK: - Private helpers

    private static func tokenize(_ text: String) -> [String] {
        text.lowercased()
            .components(separatedBy: CharacterSet.alphanumerics.inverted)
            .filter { !$0.isEmpty }
    }

    /// Doubles embedded double quotes so a term can never break out of its quoted string.
    private static func escape(_ term: String) -> String {
        term.replacingOccurrences(of: "\"", with: "\"\"")
    }

    static let stopwords: Set<String> = [
        // Articles and determiners
        "the", "a", "an", "this", "that", "these", "those", "some", "any", "each", "every", "all", "both", "either", "neither", "no", "none", "such",
        // Pronouns
        "i", "me", "my", "mine", "myself", "we", "us", "our", "ours", "you", "your", "yours", "yourself", "he", "him", "his", "she", "her", "hers",
        "it", "its", "itself", "they", "them", "their", "theirs", "one", "ones", "someone", "anyone", "everyone", "something", "anything", "everything",
        "nothing", "thing", "things", "stuff",
        // Auxiliaries and modals
        "am", "is", "are", "was", "were", "be", "been", "being", "do", "does", "did", "doing", "done", "have", "has", "had", "having",
        "can", "could", "will", "would", "shall", "should", "may", "might", "must",
        // Prepositions and conjunctions
        "of", "in", "on", "at", "to", "for", "from", "by", "with", "about", "into", "onto", "over", "under", "after", "before", "between",
        "through", "during", "without", "within", "across", "against", "above", "below", "around", "near", "off", "out", "up", "down",
        "and", "or", "but", "nor", "so", "yet", "if", "then", "than", "because", "as", "while", "whether",
        // Adverbs and filler
        "not", "very", "too", "also", "just", "only", "even", "still", "again", "there", "here", "when", "where", "why", "how", "what", "which",
        "who", "whom", "whose", "more", "most", "much", "many", "few", "other", "another", "same", "own",
        // Conversational verbs and filler
        "tell", "give", "show", "please", "let", "lets", "make", "get", "got", "want", "wants", "need", "needs", "know", "think", "say", "says",
        "ask", "asked", "help", "like", "line", "lines", "okay", "ok", "yes", "yeah", "hey", "hi", "hello", "thanks", "thank", "sure", "well",
        "really", "maybe", "perhaps", "quick", "quickly", "kind", "sort",
        // Number words
        "two", "three", "four", "five", "six", "seven", "eight", "nine", "ten", "first", "second", "third", "single", "couple", "twice"
    ]
}
