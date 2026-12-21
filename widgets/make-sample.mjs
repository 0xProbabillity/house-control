// Writes Resources/sample-home.json: the demo apartment in its "Cozy" scene, which the
// widgets show until the app has written the real home (the widget gallery, a fresh install).
//   node widgets/make-sample.mjs
import { readFileSync, writeFileSync } from 'node:fs';
import { fileURLToPath } from 'node:url';

globalThis.window = globalThis;
globalThis.location = { search: '' };
globalThis.localStorage = { getItem: () => null, setItem() {} };

const web = fileURLToPath(new URL('../web/', import.meta.url));
const { normalize } = await import(`${web}src/config.js`);
const { createStore } = await import(`${web}src/store.js`);
const { widgetSnapshot } = await import(`${web}src/widgets.js`);

const config = normalize(JSON.parse(readFileSync(`${web}public/plans/home.json`, 'utf8')));
const store = createStore(config);
store.applyScene('cozy');
store.setAC(config.acs[0].id, { on: true, target: 23 });
for (const ac of Object.values(store.state.acs)) ac.roomTemp = 25.4;
// A demo air quality monitor, in the shape of AirMonitor (core/…/AirQuality.swift). It has no
// time of measuring: the widget shows the demo home as measured just now.
const sensor = (id, name, value, text, unit, level = 'good') => ({ id, name, value, text, unit, level });
const air = [{
  id: 'demo.air', name: 'Living Room', room: 'living', online: true, battery: 86, level: 'good',
  sensors: [
    sensor('co2', 'CO₂', 612, '612', 'ppm'),
    sensor('temp', 'Temperature', 22.4, '22.4', '°C'),
    sensor('humidity', 'Humidity', 46, '46', '%'),
    sensor('voc', 'VOC', 118, '118', 'ppb'),
    sensor('radon', 'Radon', 38, '38', 'Bq/m³'),
    sensor('pm25', 'PM2.5', 4, '4', 'µg/m³'),
    sensor('pm1', 'PM1', 2, '2', 'µg/m³'),
    sensor('pressure', 'Pressure', 1013, '1013', 'hPa', 'none'),
  ],
}];
const snapshot = { ...widgetSnapshot(config, store, 'home'), air, updated: 0 };
writeFileSync(new URL('Resources/sample-home.json', import.meta.url), `${JSON.stringify(snapshot)}\n`);
process.exit(0); // the store's simulation timer would keep node running
