import {
  createElement, Power, Sun, Sofa, Film, Moon, DoorOpen, LampCeiling, LampFloor, LampDesk, Lightbulb,
  Snowflake, Flame, Droplets, Fan, Wind, Leaf, ChevronDown, ChevronLeft, Plus, Minus, Thermometer,
  SlidersHorizontal, Check, House, Settings2, AirVent, Sparkles, FolderOpen, Plug, Lamp, SunDim, SunMedium,
  Tv, BedDouble, Palette, RefreshCw, X,
  ShieldCheck, Link2, Copy, MessageSquareText, BookOpen, Terminal, RotateCcw, Globe, Laptop, Clock, Box, Download,
  Undo2, Activity, KeyRound, ArrowUpRight, Camera, Square,
  HouseWifi, Smartphone, Radar, CircleCheck, CircleAlert, ChevronRight, Unlink, LoaderCircle, Router,
  List, Trash2, Scan, Redo2, Map as MapIcon, DoorClosed, Armchair,
  EyeOff, WifiOff, Maximize2, Aperture, ChevronUp, PersonStanding, CircleDot, FlipVertical2, Cctv,
  Layers, Waypoints, Timer, ChevronsUp, RotateCw, ZoomIn, ZoomOut, SquareSplitHorizontal, CopyPlus, AppWindow, SquareDashed,
  TreePine, Sparkle, Waves, Gift, Star, Play, Pause, Locate, BatteryCharging, BatteryFull, BatteryMedium, BatteryLow, BatteryWarning,
  HousePlug, Droplet, Pencil,
  Volume2, VolumeX, Volume1, ArrowLeft, Menu, Rewind, FastForward, SkipBack, SkipForward, Keyboard, Info, HdmiPort, LayoutGrid, TriangleAlert,
} from 'lucide';

// Shapes lucide does not have, drawn on its 24-pixel grid in its style.
// A string of fairy lights: a sagging wire with bulbs hanging off it.
const Garland = [
  ['path', { d: 'M2 5c3 4 7 4 10 0s7-4 10 0' }],
  ['path', { d: 'M5 7.6v2.4' }], ['circle', { cx: 5, cy: 12.2, r: 2 }],
  ['path', { d: 'M12 5v4' }], ['circle', { cx: 12, cy: 11.2, r: 2 }],
  ['path', { d: 'M19 7.6v2.4' }], ['circle', { cx: 19, cy: 12.2, r: 2 }],
  ['path', { d: 'M8.5 17.5h7' }],
];
// A robot vacuum seen from above: the body, its laser turret and the bumper in front.
const Vacuum = [
  ['circle', { cx: 12, cy: 12, r: 9 }],
  ['circle', { cx: 12, cy: 9.5, r: 2.6 }],
  ['path', { d: 'M7 17.2a7 7 0 0 0 10 0' }],
];

const ICONS = {
  power: Power, sun: Sun, sofa: Sofa, film: Film, moon: Moon, door: DoorOpen,
  ceiling: LampCeiling, pendant: Lamp, spots: Lightbulb, floor: LampFloor, table: LampDesk, strip: Sparkles,
  cool: Snowflake, heat: Flame, dry: Droplets, fan: Fan, auto: RefreshCw, wind: Wind, leaf: Leaf,
  down: ChevronDown, back: ChevronLeft, plus: Plus, minus: Minus, thermo: Thermometer,
  sliders: SlidersHorizontal, check: Check, home: House, settings: Settings2, ac: AirVent,
  folder: FolderOpen, plug: Plug, dim: SunDim, bright: SunMedium, tv: Tv, bed: BedDouble,
  palette: Palette, sparkles: Sparkles, close: X,
  shield: ShieldCheck, link: Link2, copy: Copy, chat: MessageSquareText, book: BookOpen, terminal: Terminal,
  rotate: RotateCcw, globe: Globe, laptop: Laptop, clock: Clock, box: Box, download: Download, undo: Undo2,
  activity: Activity, key: KeyRound, external: ArrowUpRight, camera: Camera, stop: Square,
  homeassistant: HouseWifi, phone: Smartphone, radar: Radar, ok: CircleCheck, alert: CircleAlert,
  next: ChevronRight, unlink: Unlink, spinner: LoaderCircle, bridge: Router, bulb: Lightbulb,
  list: List, trash: Trash2, fit: Scan, redo: Redo2, map: MapIcon, opening: DoorClosed, furniture: Armchair,
  timer: Timer, layers: Layers, stairs: ChevronsUp, rotateCw: RotateCw, zoomIn: ZoomIn, zoomOut: ZoomOut,
  eyeOff: EyeOff, wifiOff: WifiOff, expand: Maximize2, aperture: Aperture, up: ChevronUp,
  motion: PersonStanding, record: CircleDot, flip: FlipVertical2, cctv: Cctv,
  homebridge: Waypoints, split: SquareSplitHorizontal, duplicate: CopyPlus, window: AppWindow, room: SquareDashed,
  tree: TreePine, garland: Garland, sparkle: Sparkle, waves: Waves, gift: Gift, star: Star, snowflake: Snowflake,
  vacuum: Vacuum, play: Play, pause: Pause, locate: Locate, dock: HousePlug, droplet: Droplet, edit: Pencil,
  volume: Volume2, volumeLow: Volume1, mute: VolumeX, arrowBack: ArrowLeft, menu: Menu, rewind: Rewind, forward: FastForward,
  previous: SkipBack, skip: SkipForward, keyboard: Keyboard, info: Info, input: HdmiPort, apps: LayoutGrid,
  batteryCharging: BatteryCharging, batteryFull: BatteryFull, batteryMedium: BatteryMedium, batteryLow: BatteryLow, batteryWarning: BatteryWarning,
  warning: TriangleAlert,
};

export function icon(name, size = 18, stroke = 1.8) {
  const el = createElement(ICONS[name] || ICONS.sparkles);
  el.setAttribute('width', size);
  el.setAttribute('height', size);
  el.setAttribute('stroke-width', stroke);
  el.classList.add('icon');
  return el;
}
