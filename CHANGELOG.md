# Changelog

What changed in each release of House Control. The Mac app is on
[Releases](https://github.com/0xProbabillity/house-control/releases); the iPhone app is on the App Store and TestFlight.

## Unreleased

### Air quality (Airthings)

- **Airthings monitors in the panel.** A tile shows CO₂, radon, VOC, particles, humidity, temperature and pressure
  as your monitor measures them, each with a dot for good, fair or poor; the line under the name says what is
  wrong. Tap it for every reading, when it was measured and the battery.
- **Choose what the tile shows** with the button at the top of its sheet: two layouts (**Readings** or
  **Compact**), up to three readings and the large value. **Always show what needs attention** brings a poor or
  fair reading forward until it is good again. The island in the notch follows the same choice.
- **An Air Quality widget** for the Mac's desktop, small, medium and large.
- **A notification** when a reading turns poor, with what to do about it.
- **Connections → Airthings** (Mac) takes an API client from the Airthings dashboard and reads every five minutes.

## 1.10.0 — 2026-12-01

### TVs

- **A TV in the 3D model**, on its cabinet or on the wall. Switched on, its screen shows the app in that app's
  colours — YouTube red, Netflix black and red, a home screen of tiles — moving while something plays, and throws
  its light into the room.
- **In the panel** a tile says what is on and how loud, with a power button. Its sheet is a remote: a touch pad
  (tap the edges or the middle, or swipe; hold an arrow to repeat it), back, home, menu, play and pause, rewind and
  fast forward, the volume with mute, channels, the apps to open, the inputs, and typing into the TV's search.
- **Connections → TVs** finds the TVs on your Wi-Fi and pairs them, no account needed:
  - **Android TV and Google TV** — TCL, Xiaomi Mi TV and TV Stick, Sony, Philips, Hisense, Chromecast with Google
    TV and the rest: type the code the TV shows. Power, volume, mute, the app on screen, every remote key, apps
    and typing; with its Chromecast, the title of what plays.
  - **Samsung** (Tizen) and **LG** (webOS): allow House Control on the TV once. Power (on through Wake-on-LAN),
    volume, keys and apps; on LG the inputs and the app on screen too.
  - **Roku** and **Google Cast**, with nothing to confirm.
  - Paired TVs travel to the iPhones and Macs you paired, like the other connections.
- **Home Assistant** media players and **Homebridge** / **Apple Home** televisions are TVs too.
- **TVs without a network, through a Smart Life IR blaster.** A TV, set-top box, TV box or projector remote you
  added in Smart Life (from its library of brands) is a TV in House Control: power, volume, mute, channels and the
  channel number pad, arrows and OK, back, home, menu, input, info. For a remote whose keys the blaster learned,
  link each key to a Smart Life Tap-to-Run that sends it (the editor lists them); learned keys also fill in what a
  library remote lacks. Infrared goes one way, so on/off and the volume are the app's guess, and the remote says so.
- **+ TV** in the editor adds one; a TV cabinet you drew before becomes a real TV with **Make it a smart TV**.
  Older apps keep seeing the cabinet.
- **Demo TVs.** Each demo home has one that plays by itself, and the *Movie* scene switches it on. Scenes can
  switch TVs on and off and set their volume. AI Access can switch TVs, set their volume, open apps and press keys.

## 1.9.2 — 2026-11-27

### Christmas mode, lighter

- **No more stutter on phones.** What stands outside — the snowy ground, the trees, the snowman and Santa — is lit by the
  moon and the sky only, so it no longer works out every lamp in the home for each pixel of snow, and the trees
  and the snowman are drawn in one go. Christmas mode now adds about a tenth to each frame instead of nearly half,
  and no longer stalls when the trees finish growing.

## 1.9.1 — 2026-11-27

### Christmas mode, cosier

- **The snow really falls now**, past the walls and settling on their tops, over a snowy ground that glints. With
  **Reduce Motion** on it still falls, slower and straight down (it used to stand still in the air then), and the
  lights stay steady.
- **Snowy fir trees** round the home, a few of them lit, and **a snowman**: they come up out of the snow when
  Christmas mode is switched on. The lights along the walls are bigger and brighter.
- **Now and then Santa flies over** on his sleigh, four reindeer in front (Rudolph's nose glowing), trailing sparks:
  a few seconds after Christmas mode is switched on, then every minute or two.
- In a home of several floors the snow, the garden and Santa follow the floor on show.

## 1.9.0 — 2026-11-26

### Robot vacuums

- **A robot vacuum in the 3D model**, at its dock against a wall. While it cleans it drives lanes up and down its
  rooms, nearest first, through the doors between them; then it goes home and charges. Its light shows what it is
  doing (blue cleaning, amber paused, green docked, red when it needs help).
- **In the panel** a tile says what it is doing and how much battery is left, with a button to start or pause it.
  Its sheet: **Clean** (everywhere, or only the rooms you pick), **Pause** / **Carry on**, **Go home**, **Stop**,
  a button that makes it beep, suction power and mopping water, and the area and time of its clean.
- **Roborock**: a new connection. Sign in with the email of your Roborock app account and the code it is sent;
  vacuums of the S, Q, Qrevo and Saros series show up with their own rooms. The session travels to paired iPhones.
- **Home Assistant vacuums** (`vacuum.*`: Xiaomi, Roborock, Ecovacs, iRobot, Dreame and the rest) and **Smart Life
  / Tuya robot vacuums**.
- **Demo vacuums.** One that is not linked cleans the 3D model by itself. Each demo home has one; **+ Vacuum** in
  the editor adds more. AI Access can start, pause and send home a vacuum.

### Christmas

- **Christmas trees and garlands.** A smart plug (or a smart string of lights) can be **Shown as** a Christmas tree
  or a garland, or added with **+ Tree** and **+ Garland**. A tree comes in four styles (classic, slim, full, a
  spiral of lights), any height and width, six needle colours (green, blue spruce, snowy, white, silver, gold),
  baubles in five sets, a star or a snowflake on top and presents under it. A garland is draped, straight or a
  curtain of lights under the ceiling.
- **Its lights in the panel**: eight colours (multicolour, warm white, cool white, blue, icy, red, green, purple) and
  four effects (steady, twinkle, chase, fade), played by every bulb in the 3D model. A smart string of lights that
  takes a colour is sent it too.
- **The Christmas button** after the scenes dresses the home: snow falling round it, a snowy ground, lights along
  the tops of its walls and round its windows — and switches every tree and garland on, and off again.
- The demo homes put up a tree for the season. AI Access can switch Christmas mode and change the lights.
- In all ten languages.

## 1.8.0 — 2026-11-25 (TestFlight, team only)

### Cameras

- **Cameras in the panel.** A camera tile shows its live picture beside its name, its room and what it saw last
  ("Motion · 2 min ago"). Its sheet plays the camera live, with full screen (double-click or the button), a
  snapshot (to Photos through the share sheet on the iPhone, to `~/Pictures/House Control` on the Mac), arrows for
  a camera that pans and tilts, and its switches: night vision (auto, on, off), motion detection, recording, flip
  image, status light, and privacy mode on the power button.
- **In the 3D model** a camera hangs on its wall with a status light (red while it records); open it and the
  model shows the cone of what it sees. In privacy mode it tucks its lens away.
- **Home Assistant cameras** (`camera.*`): the live stream when the camera has one, otherwise its snapshots;
  on/off and motion detection. **Smart Life / Tuya cameras**: the live stream from Tuya's cloud, privacy, night
  vision, motion, recording, flip, status light and pan/tilt. **Any IP camera** by its own address: an HLS
  playlist, an MJPEG stream or a JPEG snapshot.
- **Demo cameras.** A camera that is not linked films the 3D model from where it hangs — in night vision when its
  room is dark — and notices the lamps and ACs switched in its room. Each demo home has one; **+ Camera** in the
  editor adds more, with **Turn**, **Tilt down** and **Angle of view** to aim it and a wedge on the plan.
- In all ten languages.

## 1.7.0 — 2026-11-24 (TestFlight, team only)

### Homebridge, and plugs that look like outlets

- **Homebridge.** A fifth way to connect real devices: **Connections → Homebridge** signs in to the Homebridge UI on
  your network (found by itself, or by its address) with the user name and password of its web page, and every
  lamp, plug, switch, air conditioner, thermostat and thermometer its plugins bring can be linked — Govee, Xiaomi,
  Nest, Sonoff, TP-Link and hundreds more, without going through Apple Home, and on the Mac too. Changes made
  elsewhere show up at once; sessions that run out are renewed by themselves (two-factor accounts are asked to
  sign in again). The connection travels between a Mac and its iPhones like Home Assistant's and Hue's. On the
  iPhone it is in **Settings → Homebridge**. If Homebridge does not allow controlling accessories, House Control
  says where to switch it on. See [docs/connections.md](docs/connections.md#homebridge).
- **Outlets.** A lamp can be **Shown as** an outlet: a socket icon in the panel, the widgets and the island, a plug
  on the nearest wall in the 3D model whose ring glows green while it is on, and on/off only. **+ Outlet** in the
  editor adds one. Lamps on smart plugs keep looking like lamps (they no longer turn into a plug icon because
  they only switch on and off). Devices named as a socket ("Kettle plug", "Розетка") become outlets when added to a
  room. AI assistants know outlets too (`outlet` in `edit_floor_plan`).
- **Lab:** `tools/lab/homebridge.sh` runs a real Homebridge with pretend devices for testing without hardware.

## 1.6.1 — 2026-11-20 (TestFlight, team only)

### Fixes from a test pass on every screen size

- **A colour light on an iPhone held sideways.** The light's sheet now fits beside the model, so there is nothing
  to scroll and a swipe meant to scroll can no longer change the lamp's colour. Where a sheet still has to scroll
  (the smallest iPhones), a swipe up or down that starts on a slider or the colour field scrolls it; sideways, or a
  tap, sets the value.
- **Mac: the air conditioner's sheet opened with empty tiles.** Mode, Fan speed, Sleep and Airflow showed their
  icons only until something else changed, and a tile's name could be left half drawn after closing a sheet. Both
  came from 1.6.0 and are fixed.
- **Mac: the editor asks before it throws edits away.** Closing its window or quitting with unsaved changes now
  offers Save, Discard or Cancel, and undoing everything clears "unsaved changes" again.

## 1.6.0 — 2026-11-19 (TestFlight, team only)

### iPad, ten languages and an AC that switches itself off

- **iPad.** House Control runs on the iPad at full size, any way up: held upright the model sits above the controls
  with four tiles to a row, held sideways they sit side by side. Split View and Slide Over work too. The iPhone can
  now be turned sideways as well.
- **Ten languages.** The app, its widgets and Control Center buttons speak English, Japanese, French, Spanish,
  German, Italian, Greek, Turkish, Traditional Chinese and Russian, and follow the iPhone's language. Pick another one
  under **Settings → Language**. The demo homes are translated too; your own home keeps its names.
- **Auto-off timer for air conditioners.** In an AC's sheet, **Timer** switches it off by itself after 30 minutes to
  8 hours; the tile counts down. On the Mac it runs in the menu bar; on the iPhone a notification comes when it runs
  out, and its **Switch Off** button switches the AC off without opening the app (opening the app does it too).
  AI assistants can set it as well (`timer_minutes` in `set_air_conditioners`). Thanks to Andy Oliveira for the idea
  and the first version (house-control-windows#2).
- **Colour lights fit on the screen** ([#25](https://github.com/0xProbabillity/house-control/issues/25)): on most
  iPhones the colour swatches were cut off under a colour light's controls. The 3D model now makes room for the
  sheet, and on a small screen the sheet scrolls.
- **Mac: Smart Life sign-in expired.** When Smart Life stops accepting the Mac's sign-in, Settings says
  **Sign-in expired**, the menu bar icon's menu offers **Smart Life Sign-In Expired — Reconnect…**, and the
  editor's Smart Life page shows a new QR login with the User Code filled in.

## 1.5.3 — 2026-11-17 (TestFlight, team only)

### Smart Life no longer gets stuck on "sign invalid"

- When Smart Life refused the iPhone's sign-in (**sign invalid, code -9999999**), every light command failed from
  then on. Now the app first picks up a sign-in the widgets or Control Center buttons renewed meanwhile, or renews
  it itself, and tries again.
- The app and its widgets no longer renew the sign-in at the same time (that could leave one of them holding a
  sign-in Smart Life had already replaced), and commands sent together wait for one renewal instead of racing it.
- If Smart Life really has dropped the sign-in, the error says so, and **Settings → Smart Life** shows
  **Sign-in expired** with **Reconnect Smart Life**: the QR login opens with your User Code filled in, and the
  floor plan and its links stay as they are.

## 1.5.2 — 2026-11-13

### Fixes from TestFlight feedback

- **iPhone Duo:** the buttons at the top (Save in the editor, the panel's top-right buttons) no longer sit under
  the status bar in the screen's top corner, on the outer and the inner screen alike. The app asks the system which
  corners are covered and keeps its buttons clear of them.
- **The iPhone app on a Mac** no longer quits when a sheet opens (the welcome screen, Settings, New home and the
  editor's connections).
- The editor says how to turn a door or a window: drag it onto a wall that runs the other way.

## 1.5.1 — in TestFlight (beta, testers on the team only)

### Room buttons, and a home that cannot be lost

- **On/off scenes.** Tick **On/off button** on a scene in the editor and it becomes a room button: a tap turns its
  lights on, the next tap (while any of them is on) turns them off. It shows as on while its lights are lit, in the
  panel, the island and the widgets.
- **Earlier homes.** Before a scan, a file, the editor or a paired Mac or phone replaces the home, the one there is
  kept. **Settings → Home → Earlier homes** on the iPhone and **Earlier Homes** in the Mac's menu bring one back,
  on both devices.
- Saving a scan in place of your home now says the old one is kept, and where.
- **Learned IR lights** (a Smart Life DIY remote key) switch through their Smart Life ON and OFF Tap-to-Run scenes,
  so they no longer fail with error 2008 on the iPhone.

## 1.5.0 — in TestFlight

### Scan your home with LiDAR

- **Walk through the home with the iPhone's LiDAR camera** and House Control draws it: rooms, walls, doors,
  windows and furniture, squared up and lined up with each other, ready in 3D. On iPhone Pro models, from
  **New home** or **Settings → Scan with LiDAR**.
- **One room at a time.** Tap **Next room** in the doorway; every room lands in the same plan. An L-shaped room
  becomes two rooms open to each other, and two rooms scanned apart meet in the middle of the wall between them.
- **Pin your lamps and air conditioners as you go.** Point the circle at one and tap +: a pin stays on it as you
  walk, and a half-height list beside the camera offers the matching devices of Smart Life, Home Assistant, Hue and
  Apple Home, or "link later". A lamp on the ceiling becomes a ceiling lamp, one at shoulder height a floor lamp; an
  AC goes on its wall.
- **See it before it is saved:** the plan from above, rooms to rename, pins to drop, and whether it becomes the
  home or another floor of the home you have. **Save and fine-tune** opens the editor on it.
- The phone keeps the screen awake while scanning, and finishes the scan itself if it gets too warm.

## 1.4.0 — in TestFlight

### Get to everything in the 3D model

- **Turn the home all the way round** with one finger, and tilt it from nearly level with the floor to straight down.
  The outer walls on your side sink out of the way as you go, whichever side that is.
- **Two fingers move the home** up, down, left and right, and pinch to zoom, closer than before. What is under your
  fingers stays under them.
- **On the Mac:** drag to turn. Two fingers on the trackpad move the home and a pinch zooms; with a mouse the wheel
  zooms, and the right or middle button or Shift-drag moves it.
- **A button puts the view back.** It shows beside the model only while the view has been changed.
- Your view stays where you left it: a room is framed from your angle, and leaving a room or a device returns to it.
- The shadows redraw when the model stops moving, so turning it does not stutter.

## 1.3.0 — in TestFlight

### Homes on several floors

- **Floors.** A house can have as many floors as it needs, each with its own name and ceiling height (a basement
  too). The 3D model shows one floor at a time, standing on the floors under it; buttons under the model switch
  floors, and picking a room, a lamp or an AC goes to its floor by itself. The panel lists devices floor by floor,
  starting with the one on show, and remembers which floor you last looked at.
- **Stairs**, as a piece of furniture that climbs to the floor above.
- A new demo, **House**, on two floors, in the plan menu, the iPhone's Settings and **New home**.
- Widgets draw the floor with the most lamps on. The phone's Devices screen names each room's floor.
- AI Access can read and build homes on several floors (`add_floor`, `"level"` on rooms, furniture and openings).
- A home on one floor looks and works as before; its plan file does not change.

### The floor plan editor

- **Floor tabs over the plan**, with **+ Floor**. A new floor copies the rooms of the one below (its windows and
  inner doors too), or starts as one room as big as it; the floor below shows faintly under the one being edited,
  with its stairs, so walls and landings line up. A floor's settings: name, ceiling height, order, remove.
- **Resize a room from any corner or side**, not only the bottom-right corner. Edges snap to the walls of the
  rooms around them (and of the floor below), with a guide line; hold ⌥ not to.
- **Doors and windows slide along the walls** and jump to the nearest one; drag the dots at their ends to make
  them wider. A new window goes on a far wall, where the 3D model shows it.
- **Split in two** divides a room, moves its lamps and ACs to the half they stand in and puts a door between.
- **Duplicate** (⌘D) and **turn** (R, ⇧R) on the Mac; buttons for both on the phone.
- **Zoom and move around on the Mac:** scroll, pinch or ⌘-scroll, drag the empty plan or hold Space; zoom
  buttons and ⌘0 to see the whole floor.
- **An add bar under the plan** (Mac): room, lamp, AC, door, window, stairs, furniture. On the phone, **Add** has
  windows, stairs and floors too.
- A list of shortcuts under Home settings.
- **Fixed:** in Chrome-based web views (Android) the editor did not fill its window.
- **Fixed (phone):** a sheet sliding away could still catch a tap.

## 1.2.0 — 2026-10-28

### iPhone

- **iPhone Duo.** Open, the app fills the inner display (not a phone-sized column in the middle of it): the home in 3D on one half, scenes, rooms and
  devices on the other. Half-folded like a book it breaks exactly at the fold; standing like a laptop, the model
  is on the upper half and the controls on the lower one. Held upright and flat, tiles go three to a row. Opening
  the phone plays the camera sweep and the lights coming on. See [iPhone Duo](README.md#iphone-duo).
- **The floor plan editor on a wide screen** keeps the plan on the left and the details of what is picked on the
  right; **Add** and **Items** open as cards in the middle.
- **Settings, connections and the welcome screen** keep a readable width on a wide screen. On a short screen (the
  Duo's outer one) the welcome screen tightens up, and scrolls where even that does not fit.

## 1.1.0 — 2026-10-22

### iPhone

- **Fixed: the app quit at the first touch on iOS 17.** It made its web view before it had a window; it now makes
  it when it first goes on screen.
- **Phone editor:** a tap on what is already selected brings up its details.
- **House Control in Control Center:** a button that opens the app, for Control Center, the Lock Screen and the
  Action button (iOS 18). It opens on the home in 3D and, made wide, says how the home is ("6 on · AC 23°"); tap it
  while editing Control Center to have it open the floor plan editor or settings instead. **Open House Control** is
  in Shortcuts too.

### Mac

- **Settings window** (⌘,): General (Open at Login, the island), Home (floor plans, the editor, plan files),
  Connections (Smart Life, Home Assistant, Hue and Apple Home, each a click away from its setup), iPhone (pairing
  and who is connected), AI Access and About. It is in the menu bar icon's right-click menu and the panel's gear
  menu too ([#6](https://github.com/0xProbabillity/house-control/issues/6)).
- **Open at Login**, in the menu bar icon's right-click menu and in the panel's gear menu: House Control starts with
  your Mac. It is the app's entry under System Settings → General → Login Items, so it can be switched off there too.
  Run from the disk image, the app asks to be moved to Applications first; moved there later, the login item follows it.

### 3D

- **Floor plans with many lamps no longer render black.** Every lamp that casts a shadow costs the 3D view a texture
  unit, and a real home with more than about 15 lamps ran out of them. Up to 8 lamps keep their shadow now (one per
  room first, ceiling lights and pendants before the rest); all of them still light their room. Thanks,
  [@wzpan](https://github.com/wzpan) ([#13](https://github.com/0xProbabillity/house-control/pull/13)).
- **An AC or heater low on the wall blows along the floor** instead of through it. Thanks,
  [@sidun-av](https://github.com/sidun-av) ([#10](https://github.com/0xProbabillity/house-control/pull/10)).

### Home Assistant

- **A thermostat that is on but not running shows as idle.** When the room is already warm (or cool) enough, Home
  Assistant reports `hvac_action: idle`; the 3D unit then stops blowing air and its tile and island chip are outlined
  with "Idle" instead of lit as if it were heating. Thanks, [@sidun-av](https://github.com/sidun-av)
  ([#14](https://github.com/0xProbabillity/house-control/pull/14)).

## 1.0.0 — 2026-10-15

### Widgets, controls and quick actions

- **Widgets** for the iPhone's Home Screen, Lock Screen and StandBy, and for the Mac's desktop: Home in 3D,
  Scenes, Light, Room, Climate and Home Status.
- **Control Center controls** on the iPhone: All Lights, a Light, a Scene and an Air Conditioner.
- **Quick actions** on the iPhone's app icon, chosen in Settings.
- Every widget is live: tap a lamp, a scene or an AC and it switches without opening the app. On the Mac the app in
  the menu bar carries it out; on the iPhone the widget talks to Home Assistant, Hue and Smart Life itself.
  See [docs/widgets.md](https://github.com/0xProbabillity/house-control/blob/main/docs/widgets.md).

### An iPhone app that needs no Mac

- **Floor plan editor on the phone:** the Mac's editor laid out for a finger — tap to select, drag what is selected,
  pan, pinch to zoom, details in a sheet from the bottom. **New home** starts from one room or a demo layout.
- **Home Assistant and Philips Hue** screens on the phone; servers and bridges on the Wi-Fi are found by themselves.
- **Devices:** link each lamp and AC to a real device from one searchable list, or add several devices to a room
  already linked.
- **Smart Life on a single phone:** save the sign-in code to Photos and scan it from the Smart Life app.
- **Sync both ways.** A paired Mac is optional. Plans edited on either side reach the other, and so do Home Assistant
  and Hue connections (the newest wins, a disconnect included). If both changed the plan while apart, the phone
  asks which one to keep.

### Two iPhone editions

- **App Store edition:** Home Assistant, Philips Hue and Apple Home.
- **Smart Life edition:** all of that plus Smart Life / Tuya, for TestFlight and your own phone.
- Smart Life now lives in its own module (`HouseSmartLife`), linked only by the Mac app and the Smart Life
  edition. The two editions are separate apps and can sit on one phone.

### Also

- **About** links (website, privacy policy, support, source) on the iPhone and in the Mac's menu.
- The editor only offers the platforms the app has.
- A privacy manifest for the widgets.
- From this release on, every Mac disk image carries a build provenance attestation:
  `gh attestation verify HouseControl-1.0.0.dmg --repo 0xProbabillity/house-control`
  ([#5](https://github.com/0xProbabillity/house-control/issues/5)).

### Fixed

- The iPhone never found Hue Bridges or Home Assistant servers on the network: iOS only browses the Bonjour types an
  app declares, and those two were missing.
- Widgets could jump back to an older state when the app started with widget taps still queued.

## 0.1.0 — 2026-10-14

The first public release: the home as a live 3D model in the Mac menu bar and on the iPhone, the island under the
notch, the floor plan editor, AI Access, and Smart Life, Home Assistant, Philips Hue and Apple Home.

This image was built while the repository was still private, so it has no build provenance attestation — only its
SHA-256 can be checked.
