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
        if (!image || !window.webkit.messageHandlers.readerImage) return;
        event.preventDefault();
        event.stopImmediatePropagation();
        if (window.__myrssSuppressImageClick) return;
        const source = image.getAttribute('data-full') || image.src;
        window.webkit.messageHandlers.readerImage.postMessage(window.__myrssImageTap?.(image, source) ?? source);
      }, true);
    })();
    """#
}
