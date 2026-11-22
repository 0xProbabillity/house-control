// The bulbs of a tree or a garland: each palette is the colours its bulbs take in turn.
export const PALETTE_COLORS = {
  multi: ['#ff3045', '#ffb21f', '#2fd85c', '#2f7bff', '#ff4fd2'],
  warm: ['#ffb056', '#ffc078', '#ffa645'],
  cool: ['#eef3ff', '#dfe8ff'],
  blue: ['#2f6dff', '#4f86ff'],
  icy: ['#eaf4ff', '#5aa8ff'],
  red: ['#ff2b3a', '#ff4250'],
  green: ['#22df5e', '#3ce872'],
  purple: ['#9d4dff', '#b56bff'],
};

// How long a demo vacuum takes over `rooms` (plan room ids), in seconds: a few seconds a m², a
// brisk version of a real robot's pace, so a demo clean is over in a few minutes. The 3D robot
// drives its lanes at whatever speed finishes them in this time.
export function vacuumJobLength(config, rooms) {
  const area = rooms.map((id) => config.rooms.find((r) => r.id === id)).filter(Boolean).reduce((a, r) => a + r.w * r.d, 0);
  return Math.max(20, area * 4.2);
}
