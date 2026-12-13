import { incoming, post } from '../bridge.js';

/** Sends the placement of visible slots. Pictures are rendered only by native HomeKit. */
export function appleHomePreview() {
  const slots = new Map();
  let frame = 0;
  let timer = 0;
  let shown = false;

  function publish() {
    const visible = [];
    if (!document.hidden) {
      const ordered = [...slots].sort((a, b) => Number(b[1].detail) - Number(a[1].detail));
      for (const [element, { id, detail }] of ordered) {
        if (!element.isConnected || element.closest('.hidden, [inert]')) continue;
        const { x, y, width, height, right, bottom } = element.getBoundingClientRect();
        if (width < 40 || height < 24 || x < 0 || y < 0 || right > innerWidth || bottom > innerHeight) continue;
        // The whole slot must be on screen and unobstructed, including during scroll.
        const points = [[x + 8, y + 8], [right - 8, y + 8], [x + 8, bottom - 8], [right - 8, bottom - 8],
          [x + width / 2, y + height / 2]];
        if (!points.every(([px, py]) => element.contains(document.elementFromPoint(px, py)))) continue;
        if (visible.some(slot => slot.id === id)) continue;
        visible.push({ id, x: x + 4, y: y + 4, width: width - 8, height: height - 8 });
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
    if (shown) post('camera.appleHome.preview');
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
  return { watch };
}
