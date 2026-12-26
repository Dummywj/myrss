import Foundation

/// A top-level section heading extracted from the rendered article DOM for the reader table of contents.
public struct ReaderTOCItem: Equatable, Hashable, Sendable, Identifiable {
    public let index: Int
    public let text: String
    /// Absolute document Y coordinate in CSS pixels (including `--head` top inset).
    public let top: Double

    public var id: Int { index }

    public init(index: Int, text: String, top: Double) {
        self.index = index
        self.text = text
        self.top = top
    }
}

/// Shared heading-extraction script, payload parser, and pure scroll-spy logic for the reader TOC.
public enum ReaderTOC {
    /// Hide the TOC for short articles that have fewer than two top-level headings.
    public static let minimumCount = 2

    /// Reading-line lead offset below the top of the viewport used by scroll-spy.
    public static let defaultActiveThreshold = 80.0

    /// Distance from the bottom of the document within which the final heading becomes active.
    public static let bottomSnapMargin = 24.0

    /// Computes the active TOC item index from the current scroll offset without JS/Swift IPC.
    public static func activeIndex(
        items: [ReaderTOCItem],
        scrollOffset: Double,
        maxScrollOffset: Double? = nil,
        threshold: Double = defaultActiveThreshold
    ) -> Int? {
        guard items.count >= minimumCount else { return nil }
        guard scrollOffset.isFinite else { return items.first?.index }
        if let maxScrollOffset, maxScrollOffset.isFinite, maxScrollOffset > 0,
           scrollOffset >= maxScrollOffset - bottomSnapMargin {
            return items.last?.index
        }
        let probe = max(0, scrollOffset) + (threshold.isFinite ? threshold : defaultActiveThreshold)
        var active = items[0].index
        for item in items where item.top <= probe {
            active = item.index
        }
        return active
    }

    /// Parses a `WKScriptMessage` payload posted by `installScript` when its owner matches the active document.
    public static func parse(message: Any, expectedOwner: String) -> [ReaderTOCItem]? {
        guard let payload = message as? [String: Any],
              let owner = payload["owner"] as? String,
              owner == expectedOwner,
              let rawItems = payload["items"] as? [[String: Any]] else { return nil }
        var items: [ReaderTOCItem] = []
        items.reserveCapacity(rawItems.count)
        for entry in rawItems {
            guard let index = (entry["index"] as? NSNumber)?.intValue,
                  let rawText = entry["text"] as? String,
                  let top = (entry["top"] as? NSNumber)?.doubleValue,
                  top.isFinite else { continue }
            let text = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { continue }
            items.append(ReaderTOCItem(index: index, text: text, top: top))
        }
        return items
    }

    /// Caps the collapsed edge rail to `maxTicks` while preserving endpoints and the active heading.
    public static func railItems(from items: [ReaderTOCItem], activeIndex: Int?, maxTicks: Int = 56) -> [ReaderTOCItem] {
        guard maxTicks >= 2, items.count > maxTicks else { return items }
        var picked = Set<Int>()
        let last = items.count - 1
        for step in 0..<maxTicks {
            let pos = Int((Double(step) * Double(last) / Double(maxTicks - 1)).rounded())
            picked.insert(min(last, max(0, pos)))
        }
        if let activeIndex, let activePos = items.firstIndex(where: { $0.index == activeIndex }) {
            picked.insert(activePos)
        }
        return picked.sorted().map { items[$0] }
    }

    /// Lightweight script injected into `WKContentWorld.defaultClient`.
    /// Never mutates the article DOM and never listens to `scroll` events.
    public static let installScript = #"""
    globalThis.myrssTOC = (() => {
      const root = document.documentElement;
      let timer = null;
      let lastSignature = '';

      function cleanText(el) {
        return (el.textContent || '').replace(/\s+/g, ' ').trim();
      }

      function inAISummary(el) {
        return Boolean(el.closest('section[data-ai-summary]'));
      }

      function headingElements() {
        const content = document.getElementById('content');
        const selected = [];
        const seen = new Set();

        function add(el) {
          if (!el || seen.has(el)) return;
          if (!cleanText(el)) return;
          seen.add(el);
          selected.push(el);
        }

        if (content) {
          const h2s = Array.from(content.querySelectorAll('h2')).filter((el) => !inAISummary(el) && cleanText(el));
          const bodyHeadings = h2s.length
            ? h2s
            : Array.from(content.querySelectorAll('h1')).filter((el) => !inAISummary(el) && cleanText(el));
          for (const el of bodyHeadings) add(el);
        }

        for (const section of document.querySelectorAll('section[data-ai-summary]')) {
          const directH2 = Array.from(section.children).filter((el) => el.tagName === 'H2' && cleanText(el));
          const directH1 = Array.from(section.children).filter((el) => el.tagName === 'H1' && cleanText(el));
          if (directH2.length) {
            for (const el of directH2) add(el);
          } else if (directH1.length) {
            for (const el of directH1) add(el);
          } else {
            const nested = Array.from(section.querySelectorAll('h2')).find((el) => cleanText(el))
              || Array.from(section.querySelectorAll('h1')).find((el) => cleanText(el));
            if (nested) add(nested);
          }
        }

        selected.sort((a, b) => {
          if (a === b) return 0;
          return (a.compareDocumentPosition(b) & Node.DOCUMENT_POSITION_FOLLOWING) ? -1 : 1;
        });
        return selected;
      }

      function collect() {
        const owner = root.getAttribute('data-reader-owner') || '';
        const elements = headingElements();
        const y = window.scrollY;
        const items = elements.map((el, index) => ({
          index,
          text: cleanText(el),
          top: Math.round((el.getBoundingClientRect().top + y) * 10) / 10,
        }));
        return { owner, items };
      }

      function report(force = false) {
        if (timer !== null) {
          clearTimeout(timer);
          timer = null;
        }
        const payload = collect();
        const signature = JSON.stringify(payload);
        if (!force && signature === lastSignature) return payload;
        lastSignature = signature;
        window.webkit?.messageHandlers?.readerTOC?.postMessage(payload);
        return payload;
      }

      function schedule() {
        if (timer !== null) clearTimeout(timer);
        timer = setTimeout(() => {
          timer = null;
          report(false);
        }, 80);
      }

      function scrollTo(index, clearance, smooth, owner, fallbackTop) {
        if (owner && root.getAttribute('data-reader-owner') !== owner) return false;
        const elements = headingElements();
        const el = elements[index];
        const targetTop = el
          ? (el.getBoundingClientRect().top + window.scrollY)
          : (typeof fallbackTop === 'number' && Number.isFinite(fallbackTop) ? fallbackTop : null);
        if (targetTop === null) return false;
        const offset = Math.max(0, Math.round(targetTop - (Number.isFinite(clearance) ? clearance : 0)));
        window.scrollTo({ top: offset, behavior: smooth ? 'smooth' : 'auto' });
        return true;
      }

      new ResizeObserver(schedule).observe(document.body, { box: 'border-box' });
      window.addEventListener('resize', schedule, { passive: true });

      return { collect, report, schedule, scrollTo };
    })();
    """#
}
