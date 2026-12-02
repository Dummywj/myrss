enum ReaderPaginationScript {
    static let install = #"""
    (() => {
        const viewport = document.getElementById('reader-page-viewport');
        const flow = document.getElementById('reader-page-flow');
        if (!viewport || !flow || globalThis.myrssPages) return true;
        const end = document.createElement('div');
        end.style.cssText = 'width:1px;height:0;margin:0;padding:0';
        end.setAttribute('aria-hidden', 'true');
        flow.append(end);

        let width = 0, columns = 1, total = 1, index = 0, progress = 0;
        let ready = false, frame = 0;
        function report(action, value) {
            window.webkit.messageHandlers.readerPages.postMessage({
                owner: document.documentElement.dataset.readerOwner, action, value
            });
        }
        function lastSpread() { return Math.floor((total - 1) / columns); }
        function place(target) {
            index = Math.max(0, Math.min(lastSpread(), target));
            flow.style.setProperty('--page-shift', (-index * width) + 'px');
            const state = [total, columns, index];
            report('layout', state);
            return state;
        }
        function layout() {
            if (!ready) return null;
            width = viewport.getBoundingClientRect().width;
            if (width <= 0 || viewport.clientHeight <= 0) return null;
            columns = Number(viewport.dataset.columns);
            const left = end.getBoundingClientRect().left - flow.getBoundingClientRect().left;
            total = Math.max(1, 1 + Math.floor((left + 0.5) / (width / columns)));
            return place(Math.round(progress * lastSpread()));
        }
        function refresh() {
            cancelAnimationFrame(frame);
            frame = requestAnimationFrame(layout);
        }
        function restore(fraction) {
            progress = Math.max(0, Math.min(1, fraction));
            ready = true;
            return layout();
        }
        function go(target) {
            const state = place(target);
            progress = lastSpread() > 0 ? index / lastSpread() : 1;
            report('moved', state);
            return state;
        }
        function reveal(element) {
            layout();
            if (!width) return null;
            const rect = element.getClientRects()[0];
            if (!rect) return null;
            return go(Math.floor((rect.left - viewport.getBoundingClientRect().left) / width) + index);
        }
        function configure(count) {
            viewport.dataset.columns = count;
            return layout();
        }

        addEventListener('resize', refresh);
        document.addEventListener('load', refresh, true);
        document.addEventListener('error', refresh, true);
        document.fonts.ready.then(refresh);

        const interactive = 'a,img,picture,button,input,textarea,select,summary,video,iframe,pre,table,[contenteditable]';
        const mayTurn = target => !target.closest?.(interactive) && !window.getSelection()?.toString();
        function tap(x) {
            if (!width) return;
            const ratio = (x - viewport.getBoundingClientRect().left) / width;
            if (ratio <= 0.22) report('turn', -1);
            else if (ratio >= 0.78) report('turn', 1);
            else report('chrome', 0);
        }
        let touch, lastTouch = -Infinity;
        viewport.addEventListener('touchstart', event => {
            touch = null;
            if (event.touches.length !== 1 || !mayTurn(event.target)) return;
            const start = event.touches[0];
            touch = {x: start.clientX, y: start.clientY, time: performance.now()};
        }, {passive: true});
        viewport.addEventListener('touchcancel', () => { touch = null; });
        viewport.addEventListener('touchend', event => {
            const start = touch;
            touch = null;
            if (!start || !mayTurn(event.target) || performance.now() - start.time > 650) return;
            const endTouch = event.changedTouches[0];
            const x = endTouch.clientX - start.x, y = endTouch.clientY - start.y;
            lastTouch = performance.now();
            if (Math.hypot(x, y) < 10 && lastTouch - start.time < 350) {
                tap(endTouch.clientX);
                return;
            }
            if (Math.abs(x) < 36 || Math.abs(x) < Math.abs(y) * 1.35) return;
            report('turn', x < 0 ? 1 : -1);
        }, {passive: true});
        viewport.addEventListener('click', event => {
            if (!event.detail || !mayTurn(event.target) || performance.now() - lastTouch < 650) return;
            tap(event.clientX);
        });
        let lastWheel = -Infinity, wheelDistance = 0, turned = false;
        viewport.addEventListener('wheel', event => {
            const now = performance.now();
            if (now - lastWheel > 170) { wheelDistance = 0; turned = false; }
            lastWheel = now;
            if (turned || !mayTurn(event.target) || Math.abs(event.deltaX) <= Math.abs(event.deltaY)) return;
            wheelDistance += event.deltaX;
            if (Math.abs(wheelDistance) < 22) return;
            turned = true;
            report('turn', wheelDistance > 0 ? 1 : -1);
        }, {passive: true});

        globalThis.myrssPages = {restore, configure, go, reveal, layout};
        return true;
    })()
    """#
}
