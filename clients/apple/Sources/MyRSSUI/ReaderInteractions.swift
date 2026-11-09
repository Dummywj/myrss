import Foundation
import MyRSSKit

/// Injected in the isolated client world; never enables source article scripts.
enum ReaderInteractions {
    static let install = #"""
    (() => {
      if (window.myrssInteractions) return;
      const root = () => document.getElementById('content');
      const post = value => window.webkit.messageHandlers.interactions.postMessage(value);
      let enabled = false, annotations = [], layer;
      const chars = s => Array.from(s);
      function resolve(a, text) {
        const t = chars(text), q = chars(a.quote);
        if (!q.length) return null;
        if (a.start >= 0 && a.end > a.start && a.end <= t.length && t.slice(a.start,a.end).join('') === a.quote) return [a.start,a.end];
        let found = [];
        for (let i=0;i+q.length<=t.length;i++) {
          if (t.slice(i,i+q.length).join('') !== a.quote) continue;
          if (a.prefix && t.slice(Math.max(0,i-chars(a.prefix).length),i).join('') !== a.prefix) continue;
          if (a.suffix && t.slice(i+q.length,i+q.length+chars(a.suffix).length).join('') !== a.suffix) continue;
          found.push([i,i+q.length]);
        }
        return found.length === 1 ? found[0] : null;
      }
      function rangeFor(a) {
        const body=root(); if (!body) return null;
        const offsets=resolve(a,body.textContent); if (!offsets) return null;
        // DOM Range uses UTF-16; the wire contract uses Unicode characters.
        const full=chars(body.textContent), start=full.slice(0,offsets[0]).join('').length, end=full.slice(0,offsets[1]).join('').length;
        const walk=document.createTreeWalker(body,NodeFilter.SHOW_TEXT); let n,pos=0,r=document.createRange(),begun=false;
        while(n=walk.nextNode()) {
          if (!begun && start<=pos+n.length) { r.setStart(n,start-pos); begun=true; }
          if (begun && end<=pos+n.length) { r.setEnd(n,end-pos); return r; }
          pos+=n.length;
        }
        return null;
      }
      function draw() {
        if(layer) layer.remove();
        layer=document.createElement('div'); layer.id='myrss-annotation-layer'; layer.style.cssText='position:absolute;left:0;top:0;width:100%;height:0;overflow:visible;pointer-events:none;z-index:1'; document.body.appendChild(layer);
        if(!enabled) return;
        for(const a of annotations) {
          if(a.orphaned) continue;
          const r=rangeFor(a.anchor); if(!r) continue;
          for(const box of r.getClientRects()) {
            const el=document.createElement('div');
            el.setAttribute('role','button');el.setAttribute('aria-label','标注：'+a.anchor.quote);
            el.style.cssText=`position:absolute;pointer-events:auto;cursor:pointer;left:${box.left+scrollX}px;top:${box.top+scrollY}px;width:${box.width}px;height:${box.height}px;` + (a.style==='underline' ? 'border-bottom:2px solid #ef4444' : 'background:rgba(250,204,21,.32)');
            el.onclick=e=>{e.preventDefault();e.stopPropagation();post({kind:'annotation',id:a.id});}; layer.appendChild(el);
          }
        }
      }
      document.addEventListener('click',e=>{
        const image=e.target.closest && e.target.closest('img'); if(!image || !root()?.contains(image)) return;
        e.preventDefault();e.stopImmediatePropagation();post({kind:'image',source:image.getAttribute('data-full') || image.src});
      },true);
      document.addEventListener('selectionchange',()=>{
        if(!enabled) return;
        const s=getSelection(),body=root();
        if(!s || !s.rangeCount || s.isCollapsed || !body?.contains(s.anchorNode) || !body.contains(s.focusNode)) {post({kind:'selection'});return;}
        const r=s.getRangeAt(0),before=document.createRange(); before.selectNodeContents(body);before.setEnd(r.startContainer,r.startOffset);
        const start=chars(before.toString()).length, quote=r.toString(),end=start+chars(quote).length,t=chars(body.textContent);
        if(!quote || chars(quote).length>1000) {post({kind:'selection'});return;}
        post({kind:'selection',anchor:{quote,prefix:t.slice(Math.max(0,start-32),start).join(''),suffix:t.slice(end,end+32).join(''),start,end}});
      });
      window.addEventListener('resize',draw);document.addEventListener('load',draw,true);
      window.myrssInteractions={update:(on,items)=>{enabled=on;annotations=items;draw();},jump:a=>{const r=rangeFor(a);if(r){const box=r.getBoundingClientRect();window.scrollTo(0,Math.max(0,box.top+scrollY-100));return true;}return false;}};
    })();
    """#
}
