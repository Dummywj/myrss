import Foundation

public enum ReaderFindScript {
    public static let install = #"""
    globalThis.myrssFind = (() => {
        const matches = [];
        let current = -1;

        function clear() {
            const parents = new Set();
            for (const mark of matches) {
                if (!mark.parentNode) continue;
                parents.add(mark.parentNode);
                mark.replaceWith(document.createTextNode(mark.textContent));
            }
            for (const parent of parents) parent.normalize();
            matches.length = 0;
            current = -1;
        }

        function move(direction) {
            if (!matches.length) return [0, 0];
            matches[current]?.removeAttribute('data-myrss-find-active');
            current = current < 0 ? 0 : (current + direction + matches.length) % matches.length;
            matches[current].setAttribute('data-myrss-find-active', '1');
            return [current + 1, matches.length];
        }

        function search(query) {
            clear();
            if (!query) return [0, 0];
            // Escape the entire query. The regex only supplies Unicode case folding and UTF-16 offsets.
            const literal = new RegExp(query.replace(/[.*+?^${}()|[\]\\]/g, '\\$&'), 'giu');
            for (const root of document.querySelectorAll('body > p.lead, body > #content')) {
                const walker = document.createTreeWalker(root, NodeFilter.SHOW_TEXT, node =>
                    node.parentElement.closest('script, style, noscript, math') ? NodeFilter.FILTER_REJECT : NodeFilter.FILTER_ACCEPT);
                // Collect before editing so the walker cannot revisit the newly wrapped text.
                const nodes = [];
                while (walker.nextNode()) nodes.push(walker.currentNode);
                for (const node of nodes) {
                    const text = node.data;
                    const hits = Array.from(text.matchAll(literal));
                    if (!hits.length) continue;
                    const fragment = document.createDocumentFragment();
                    let start = 0;
                    for (const hit of hits) {
                        const mark = document.createElement('mark');
                        mark.setAttribute('data-myrss-find', '1');
                        mark.textContent = hit[0];
                        fragment.append(text.slice(start, hit.index), mark);
                        matches.push(mark);
                        start = hit.index + hit[0].length;
                    }
                    fragment.append(text.slice(start));
                    node.replaceWith(fragment);
                }
            }
            return move(1);
        }

        function reveal(top, bottomInset) {
            const mark = matches[current];
            if (!mark) return false;
            const rects = mark.getClientRects();
            const first = rects[0];
            const last = rects[rects.length - 1];
            if (!first) return false;
            const bottom = window.innerHeight - bottomInset;
            if (first.top < top || last.bottom > bottom) {
                window.scrollBy(0, (first.top + last.bottom - top - bottom) / 2);
            }
            return true;
        }

        return {clear, search, move, reveal};
    })();
    """#
}

public struct ReaderFindResult: Equatable, Sendable {
    public var current: Int
    public let total: Int

    public static let empty = Self(current: 0, total: 0)

    public init(current: Int, total: Int) { self.current = current; self.total = total }

    public mutating func move(by direction: Int) {
        guard total > 0 else { return }
        current = (current - 1 + direction + total) % total + 1
    }
}

public struct ReaderFindRequest: Equatable, Sendable {
    public let session: UUID
    public let articleID: String
    public let query: String

    public init(session: UUID, articleID: String, query: String) { self.session = session; self.articleID = articleID; self.query = query }
}
