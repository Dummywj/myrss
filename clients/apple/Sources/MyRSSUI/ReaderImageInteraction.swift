/// Injected in the isolated client world; source article scripts stay disabled.
/// Delegation survives article body swaps and leaves text selection and ordinary links to WebKit.
enum ReaderImageInteraction {
    static let install = #"""
    (() => {
      if (window.myrssImageClickInstalled) return;
      window.myrssImageClickInstalled = true;
      document.addEventListener('click', event => {
        const image = event.target.closest && event.target.closest('img');
        if (!image || !document.getElementById('content')?.contains(image)) return;
        event.preventDefault();
        event.stopImmediatePropagation();
        window.webkit.messageHandlers.readerImage.postMessage(image.getAttribute('data-full') || image.src);
      }, true);
    })();
    """#
}
