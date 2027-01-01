/// Injected in the isolated client world. Source article scripts stay disabled.
public enum ReaderImageInteraction {
    // UIKit handles managed image callouts. Keep WebKit callouts for ordinary links and text.
    public static let normalizeImageLinks = #"""
    (() => {
      document.querySelectorAll('#content a img').forEach(image => {
        const link = image.closest('a');
        if (!link || !link.parentElement) return;
        const images = link.querySelectorAll('img');
        if (images.length !== 1 || (link.textContent || '').trim() !== '' ||
            link.querySelector('figcaption, video, svg, table')) return;
        image.dataset.myrssImageLink = link.href || '';
        link.replaceWith(image);
      });
    })();
    """#

    public static let useNativeImageMenus = #"""
    (() => {
      if (document.getElementById('myrss-image-menu-style')) return;
      const style = document.createElement('style');
      style.id = 'myrss-image-menu-style';
      style.textContent = '#content img[src^="myrss-image:"] { -webkit-touch-callout: none; }';
      document.head.append(style);
    })();
    """#

    public static let install = #"""
    (() => {
      window.__myrssActiveImage = null;
      const imageOnlyLink = (link) => {
        if (!link || link.querySelectorAll('img').length !== 1 ||
            (link.textContent || '').trim() !== '' ||
            link.querySelector('figcaption, video, svg, table')) return false;
        const image = link.querySelector('img');
        return image && image.closest('a') === link;
      };
      const markImageLinks = () => {
        document.querySelectorAll('#content a').forEach(link => {
          if (imageOnlyLink(link)) link.classList.add('myrss-image-link');
        });
      };
      markImageLinks();
      if (window.myrssImageClickInstalled) return;
      window.myrssImageClickInstalled = true;
      window.__myrssSuppressImageClick = false;
      const imageAt = (event) => {
        let target = event.target;
        if (target && target.nodeType !== 1) target = target.parentElement;
        let image = target?.closest?.('#content img') || null;
        if (!image && event.touches?.[0]) image = document.elementFromPoint(event.touches[0].clientX, event.touches[0].clientY)?.closest?.('#content img') || null;
        if (!image && event.clientX != null) image = document.elementFromPoint(event.clientX, event.clientY)?.closest?.('#content img') || null;
        return image;
      };
      const track = event => {
        window.__myrssSuppressImageClick = false;
        const image = imageAt(event);
        window.__myrssActiveImage = image ? (image.getAttribute('data-full') || image.getAttribute('src') || null) : null;
        window.webkit.messageHandlers.readerImagePress?.postMessage(window.__myrssActiveImage || '');
      };
      document.addEventListener('touchstart', track, {capture:true, passive:true});
      document.addEventListener('pointerdown', track, {capture:true, passive:true});
      window.__myrssGetActiveImage = () => window.__myrssActiveImage;
      document.addEventListener('click', event => {
        let target = event.target;
        if (target && target.nodeType !== 1) target = target.parentElement;
        const image = target?.closest?.('#content img');
        const link = target?.closest?.('#content a');
        // An image-only link may still receive a click on its box when WebKit
        // retargets a click from the surrounding line box.  Only the image's
        // visible bounds may activate the image link.  Text-bearing links keep
        // their normal navigation behavior.
        if (link?.classList.contains('myrss-image-link')) {
          const linkedImage = link.querySelector('img');
          const targetIsImage = linkedImage && (target === linkedImage || linkedImage.contains(target));
          if (linkedImage && !targetIsImage) {
            const rect = linkedImage.getBoundingClientRect();
            const x = event.clientX, y = event.clientY;
            if (x < rect.left || x > rect.right || y < rect.top || y > rect.bottom) {
              event.preventDefault();
              event.stopImmediatePropagation();
              return;
            }
          }
        }
        if (!image || !window.webkit.messageHandlers.readerImage) return;
        event.preventDefault();
        event.stopImmediatePropagation();
        if (window.__myrssSuppressImageClick) return;
        // Pass the resource currently painted in the reader.  If it is a
        // placeholder, the native viewer can show its cached bytes immediately
        // while fetching data-full in the background.
        const source = image.getAttribute('src') || image.getAttribute('data-full') || image.src;
        const images = [...document.querySelectorAll('#content img[src^="myrss-image:"]')];
        const tap = window.__myrssImageTap?.(image, source) ?? {source};
        window.webkit.messageHandlers.readerImage.postMessage({
          ...tap, index: images.indexOf(image), sources: images.map(img => img.getAttribute('src'))
        });
      }, true);
    })();
    """#
}

/// Preserve the exact position of repeated images and the variant currently painted by WebKit.
package struct ReaderImageGallery {
    package let sources: [String]
    package private(set) var index: Int
    package var source: String { sources[index] }

    package init?(message: [String: Any]) {
        guard let sources = message["sources"] as? [String], let index = message["index"] as? Int,
              sources.indices.contains(index), sources[index] == message["source"] as? String else { return nil }
        self.sources = sources
        self.index = index
    }

    package mutating func move(by offset: Int) -> Bool {
        let next = index + offset
        guard sources.indices.contains(next), ReaderImageActions.resolveSource(sources[next]) != nil else { return false }
        index = next
        return true
    }
}
