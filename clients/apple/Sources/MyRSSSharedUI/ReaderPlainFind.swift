import SwiftUI

public struct ReaderPlainFind {
    public let total: Int
    private let matches: [[Range<String.Index>]]

    public init(sections: [String], query: String) {
        matches = sections.map { text in
            guard !query.isEmpty else { return [] }
            var found: [Range<String.Index>] = []
            var start = text.startIndex
            while let match = text.range(of: query, options: [.caseInsensitive, .literal], range: start..<text.endIndex) {
                found.append(match)
                start = match.upperBound
            }
            return found
        }
        total = matches.reduce(0) { $0 + $1.count }
    }

    public func highlight(_ text: String, section: Int, active: Int) -> Text {
        let ranges = matches[section]
        guard !ranges.isEmpty else { return Text(text) }
        var highlighted = AttributedString(text)
        let preceding = matches.prefix(section).reduce(0) { $0 + $1.count }
        for (index, range) in ranges.enumerated() {
            guard let target = Range(range, in: highlighted) else { continue }
            highlighted[target].backgroundColor = active == preceding + index + 1
                ? Color(red: 1, green: 0.69, blue: 0.31)
                : Color(red: 1, green: 0.91, blue: 0.64)
            highlighted[target].foregroundColor = Color(red: 0.16, green: 0.09, blue: 0.0)
        }
        return Text(highlighted)
    }
}
