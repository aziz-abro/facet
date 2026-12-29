// A module worker: static and dynamic imports, and messages that were sent before it had loaded.
import { twice, here } from './dep.js';
let scripts = 'allowed'; try { importScripts('./dep.js'); } catch (e) { scripts = e.name; }
const later = await import('./dep.js');
const say = (p, d) => p.postMessage({ got: d, sum: twice(d) + later.twice(1), here, meta: import.meta.url.split('/').pop(), top: typeof this, scripts, name: self.name, kind: Object.prototype.toString.call(self) });
self.onmessage = e => say(self, e.data);
self.onconnect = e => { const p = e.ports[0]; p.onmessage = m => say(p, m.data); };
