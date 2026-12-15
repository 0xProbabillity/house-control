import { incoming, post } from '../bridge.js';

/** Sends the placement of visible slots. Pictures are rendered only by native HomeKit. */
export function appleHomePreview() {
  const slots = new Map();
  let frame = 0;
  let timer = 0;
  let shown = false;

  function radiusFor(element) {
    const r = parseFloat(getComputedStyle(element).borderTopLeftRadius)
      || (element.parentElement ? parseFloat(getComputedStyle(element.parentElement).borderTopLeftRadius) : 0);
    return Number.isFinite(r) && r >= 0 ? Math.min(24, Math.round(r)) : 14;
  }

  function publish() {
    const visible = [];
    if (!document.hidden) {
      const toasts = [...document.querySelectorAll('.panel-toast.show')].map((el) => el.getBoundingClientRect());
      const ordered = [...slots].sort((a, b) => Number(b[1].detail) - Number(a[1].detail));
      for (const [element, { id, detail }] of ordered) {
        if (!element.isConnected || element.closest('.hidden, [inert]')) continue;
        const { x, y, width, height, right, bottom } = element.getBoundingClientRect();
        const ix = x + 4;
        const iy = y + 4;
        const iw = width - 8;
        const ih = height - 8;
        const ir = right - 4;
        const ib = bottom - 4;
        if (iw < 40 || ih < 24 || ix < 0 || iy < 0 || ir > innerWidth || ib > innerHeight) continue;
        if (toasts.some((r) => ix < r.right && ir > r.left && iy < r.bottom && ib > r.top)) continue;
        // Probe inside the exact sent overlay rect so scroll headers/edges never overlap the video.
        const points = [[ix + 2, iy + 2], [ir - 2, iy + 2], [ix + 2, ib - 2], [ir - 2, ib - 2],
          [x + width / 2, y + height / 2]];
        if (!points.every(([px, py]) => element.contains(document.elementFromPoint(px, py)))) continue;
        if (visible.some((slot) => slot.id === id)) continue;
        visible.push({ id, x: ix, y: iy, width: iw, height: ih, radius: radiusFor(element) });
        if (detail) break;
      }
    }
    if (visible.length || shown) post('camera.appleHome.preview', { slots: visible });
    shown = visible.length > 0;
  }

  function schedule() {
    if (!frame) frame = requestAnimationFrame(() => { frame = 0; publish(); });
  }
  function visibility() {
    if (document.hidden) publish(); else schedule();
  }
  document.addEventListener('visibilitychange', visibility);
  window.addEventListener('scroll', schedule, true);
  window.addEventListener('resize', schedule);
  window.addEventListener('pagehide', () => {
    if (shown) post('camera.appleHome.preview', { slots: [] });
    shown = false;
  });
  incoming.refreshAppleHomePreview = schedule;

  function watch(element, id, detail) {
    slots.set(element, { id, detail });
    if (!timer) timer = setInterval(publish, 350);
    schedule();
    return () => {
      slots.delete(element);
      if (!slots.size) { clearInterval(timer); timer = 0; }
      schedule();
    };
  }
  return { watch, refresh: schedule };
}
