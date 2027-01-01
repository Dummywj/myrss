(() => {
  function layoutPairs(root) {
    for (const pair of root.querySelectorAll('figure[data-layout="image-pair"]')) {
      const images = pair.querySelectorAll(':scope > figure[data-layout="image-pair-item"] > img');
      if (images.length !== 2) continue;
      const update = () => {
        const ratios = Array.from(images, image => {
          if (image.complete && image.naturalWidth && image.naturalHeight) {
            return image.naturalWidth / image.naturalHeight;
          }
          const width = Number(image.getAttribute('width'));
          const height = Number(image.getAttribute('height'));
          return width > 0 && height > 0 ? width / height : 1;
        });
        // Flex leaves free space if grow factors sum to less than one (two tall portraits).
        const scale = Math.min(...ratios);
        images.forEach((image, i) => { image.parentElement.style.flexGrow = ratios[i] / scale; });
      };
      images.forEach(image => image.addEventListener('load', update));
      update();
    }
  }

  function typeset(tex, displayMode) {
    if (!tex.trim()) return null;
    try {
      const template = document.createElement('template');
      template.innerHTML = katex.renderToString(tex, {
        output: 'mathml', displayMode, throwOnError: true, trust: false,
        maxSize: 20, maxExpand: 500, strict: 'ignore'
      });
      const math = template.content.querySelector('math');
      if (!math) return null;
      const wrapper = document.createElement('span');
      wrapper.className = displayMode ? 'reader-equation' : 'reader-inline-math';
      wrapper.append(math);
      return wrapper;
    } catch {
      return null;
    }
  }

  const endings = { '$': '$', '$$': '$$', '\\[': '\\]', '\\(': '\\)' };

  // A backslash escapes the next character, including a literal dollar sign.
  function findEnd(text, start, token) {
    const end = endings[token];
    for (let i = start; i < text.length && i - start <= 8192; ++i) {
      if (text.startsWith(end, i)) {
        if (token === '$' && text[i + 1] === '$') return -1;
        return i;
      }
      if (token === '$' && /[\r\n]/.test(text[i])) return -1;
      if (text[i] === '\\') {
        if (token === '$' && /[\r\n[(]/.test(text[i + 1])) return -1;
        ++i;
      }
    }
    return -1;
  }

  function renderText(node) {
    const text = node.data;
    const open = /\$\$?|\\./g;
    let start = 0, fragment, match;
    while ((match = open.exec(text))) {
      const token = match[0];
      if (!endings[token]) continue;
      const end = findEnd(text, open.lastIndex, token);
      if (end < 0) continue;
      let tex = text.slice(open.lastIndex, end);
      if (token === '$') {
        if (/^latex[ \t]+/.test(tex)) tex = tex.replace(/^latex[ \t]+/, '');
        else if (/^\s|\s$/.test(tex) || !/\\[a-zA-Z]+|[\^_]/.test(tex)) continue;
      }
      open.lastIndex = end + endings[token].length;
      const rendered = typeset(tex, token === '$$' || token === '\\[');
      if (!rendered) continue;
      fragment ??= document.createDocumentFragment();
      fragment.append(text.slice(start, match.index), rendered);
      start = open.lastIndex;
    }
    if (fragment) {
      fragment.append(text.slice(start));
      node.replaceWith(fragment);
    }
  }

  window.myrssRenderContent = () => {
    const root = document.getElementById('content');
    if (!root) return;
    const markUnavailable = image => {
      if (image.matches('img[src]')) image.toggleAttribute('data-reader-unavailable', !image.naturalWidth);
    };
    for (const image of root.querySelectorAll('img[src]')) {
      if (image.complete) markUnavailable(image);
    }
    root.addEventListener('error', event => markUnavailable(event.target), true);
    root.addEventListener('load', event => markUnavailable(event.target), true);
    layoutPairs(root);
    if (!window.katex) return;
    const walker = document.createTreeWalker(root, NodeFilter.SHOW_TEXT);
    const nodes = [];
    while (walker.nextNode()) {
      const node = walker.currentNode;
      if (/[$\\]/.test(node.data) && !node.parentElement.closest('pre,code,kbd,samp,math,script,style')) {
        nodes.push(node);
      }
    }
    nodes.forEach(renderText);
  };
  window.myrssRenderContent();
})();
