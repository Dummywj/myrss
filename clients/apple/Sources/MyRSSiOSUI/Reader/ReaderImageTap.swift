import CoreGraphics

/// The isolated-world script holds the exact IMG, including when several use the same URL.
struct ReaderImageTap {
    let token: Double
    let paintedSource: String?
    let rect: CGRect
    let visualPageOrigin: CGPoint
    let visualOffset: CGPoint
    let imageSize: CGSize?

    init?(_ body: [String: Any]) {
        guard let token = body["token"] as? Double,
              let rect = body["rect"] as? [Double], rect.count == 4,
              let viewport = body["viewport"] as? [Double], viewport.count == 4 else { return nil }
        self.token = token
        paintedSource = body["painted"] as? String
        self.rect = CGRect(x: rect[0], y: rect[1], width: rect[2], height: rect[3])
        visualPageOrigin = CGPoint(x: viewport[0], y: viewport[1])
        visualOffset = CGPoint(x: viewport[2], y: viewport[3])
        if let size = body["size"] as? [Double], size.count == 2, size[0] > 0, size[1] > 0 {
            imageSize = CGSize(width: size[0], height: size[1])
        } else {
            imageSize = nil
        }
    }

    static let install = #"""
    (() => {
      if (window.__myrssImageTap) return;
      let tapped, token = 0;
      const measure = (image, source) => {
        const r = image.getBoundingClientRect(), v = window.visualViewport;
        return {
          token, source, owner: document.documentElement.dataset.readerOwner,
          painted: image.currentSrc || image.src,
          rect: [r.x, r.y, r.width, r.height],
          viewport: [v?.pageLeft ?? scrollX, v?.pageTop ?? scrollY, v?.offsetLeft ?? 0, v?.offsetTop ?? 0],
          size: [image.naturalWidth, image.naturalHeight]
        };
      };
      window.__myrssImageTap = (image, source) => {
        tapped = image;
        ++token;
        return measure(image, source);
      };
      window.__myrssMeasureTappedImage = id => id === token && tapped?.isConnected ? measure(tapped, '') : null;
    })();
    """#
}
