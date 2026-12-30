
// ================================================================ workers, ports, locks, IndexedDB, EC keys (native half: platform.mm)
// ---- structured values as text + buffers, so they can cross heaps and be stored
const VIEWS = { Int8Array, Uint8Array, Uint8ClampedArray, Int16Array, Uint16Array, Int32Array, Uint32Array, Float32Array, Float64Array, BigInt64Array, BigUint64Array, DataView }, ERRS = { Error, TypeError, RangeError, SyntaxError, ReferenceError, EvalError, URIError };
const dce = () => new DOMException('The object can not be cloned.', 'DataCloneError');
const packv = (root, xfer = [], persist = false) => {
  const T = [], B = [], seen = new Map(), ports = new Map(); for (const x of xfer) if (x instanceof MessagePort) ports.set(x, detachPort(x));
  const buf = b => { let i = seen.get(b); if (i === undefined) { i = B.push(b) - 1; seen.set(b, i); } return i; };
  const enc = v => {
    switch (typeof v) { case 'string': case 'boolean': return v; case 'undefined': return ['u']; case 'number': return Number.isFinite(v) && !Object.is(v, -0) ? v : ['n', Object.is(v, -0) ? '-0' : String(v)]; case 'bigint': return ['i', String(v)]; case 'function': case 'symbol': throw dce(); }
    if (v === null) return null; if (v instanceof ArrayBuffer) return ['r', 'b', buf(v)]; if (seen.has(v)) return ['r', seen.get(v)]; const i = T.push(0) - 1; seen.set(v, i); T[i] = body(v); return ['r', i];
  };
  const body = v => {
    if (v instanceof Node) throw dce(); if (Array.isArray(v)) { const l = new Array(v.length); for (let i = 0; i < v.length; i++) l[i] = i in v ? enc(v[i]) : ['h']; return ['a', l]; }
    if (ArrayBuffer.isView(v)) { const n = Object.prototype.toString.call(v).slice(8, -1), whole = v.byteLength === v.buffer.byteLength && v.buffer instanceof ArrayBuffer; return ['v', n, whole ? buf(v.buffer) : B.push(new Uint8Array(v.buffer, v.byteOffset, v.byteLength).slice().buffer) - 1]; }
    if (v instanceof Date) return ['d', enc(v.getTime())]; if (v instanceof RegExp) return ['x', v.source, v.flags]; if (v instanceof Map) return ['m', [...v].map(([k, x]) => [enc(k), enc(x)])]; if (v instanceof Set) return ['s', [...v].map(enc)];
    if (v instanceof MessagePort) { if (!ports.has(v)) throw dce(); return ['p', ports.get(v)]; } if (v instanceof File) return ['F', v.name, v.type, v.lastModified, B.push(exact(v._b)) - 1]; if (v instanceof Blob) return ['B', v.type, B.push(exact(v._b)) - 1];
    if (v instanceof CryptoKey) return ['K', enc({ type: v.type, extractable: v.extractable, usages: [...v.usages], algorithm: v.algorithm }), B.push(persist ? N.sealKey(exact(keyBytes(v))) : exact(keyBytes(v))) - 1]; if (v instanceof ImageData) return ['I', v.width, v.height, B.push(exact(v.data)) - 1]; if (v instanceof DOMException) return ['D', v.message, v.name]; if (v instanceof Error) return ['e', ERRS[v.name] ? v.name : 'Error', String(v.message), String(v.stack || '')];
    const p = typeof v.valueOf === 'function' ? v.valueOf() : v; if (typeof p !== 'object' && typeof p !== 'function') return ['w', enc(p)]; if (typeof SharedArrayBuffer !== 'undefined' && v instanceof SharedArrayBuffer || v instanceof NP || v instanceof WeakMap || v instanceof WeakSet || v instanceof EventTarget) throw dce();
    return ['o', Object.keys(v).map(k => [k, enc(v[k])])];
  };
  const r = enc(root); return [JSON.stringify([r, T, [...ports.values()]]), B.map(b => exact(new Uint8Array(b)))];
};
const unpack = (s, B, persist = false) => {
  const [root, T, pl] = JSON.parse(s), done = new Array(T.length), ports = pl.map(attachPort);
  const dec = v => { if (!Array.isArray(v)) return v; switch (v[0]) { case 'u': return undefined; case 'n': return v[1] === '-0' ? -0 : Number(v[1]); case 'i': return BigInt(v[1]); case 'r': return v[1] === 'b' ? B[v[2]] : obj(v[1]); } };
  const obj = i => {
    if (done[i] !== undefined) return done[i]; const t = T[i]; let r;
    switch (t[0]) {
      case 'a': r = done[i] = new Array(t[1].length); t[1].forEach((x, k) => { if (!(Array.isArray(x) && x[0] === 'h')) r[k] = dec(x); }); return r;
      case 'o': r = done[i] = {}; for (const [k, x] of t[1]) k === '__proto__' ? Object.defineProperty(r, k, { value: dec(x), writable: true, enumerable: true, configurable: true }) : r[k] = dec(x); return r;
      case 'm': r = done[i] = new Map(); for (const [k, x] of t[1]) r.set(dec(k), dec(x)); return r; case 's': r = done[i] = new Set(); for (const x of t[1]) r.add(dec(x)); return r;
      case 'v': r = new VIEWS[t[1]](B[t[2]]); break; case 'd': r = new Date(dec(t[1])); break; case 'x': r = new RegExp(t[1], t[2]); break; case 'p': r = ports[pl.indexOf(t[1])]; break; case 'w': r = Object(dec(t[1])); break;
      case 'F': r = new File([B[t[4]]], t[1], { type: t[2], lastModified: t[3] }); break; case 'B': r = new Blob([B[t[2]]], { type: t[1] }); break; case 'K': { const m = dec(t[1]); let rawBuf = t.length > 2 ? B[t[2]] : null; if (persist && rawBuf) { rawBuf = N.openKey(rawBuf); if (rawBuf === null) throw new DOMException('Stored key could not be decrypted.', 'OperationError'); } const raw = rawBuf ? new Uint8Array(rawBuf) : m && m._k ? bytesOf(m._k).slice() : new Uint8Array(0); if (m && '_k' in m) delete m._k; r = mkKey(m, raw); break; } case 'I': r = new ImageData(new Uint8ClampedArray(B[t[3]]), t[1], t[2]); break;
      case 'D': r = new DOMException(t[1], t[2]); break; case 'e': r = new ERRS[t[1]](t[2]); def(r, 'stack', t[3]); break;
    }
    return done[i] = r;
  };
  return { data: dec(root), ports };
};

// ---- ports: same-heap channels stay in script; a port sent to another heap becomes a native channel
let heldPort = 0; const portMap = new Map(), peer = id => id % 2 ? id - 1 : id + 1;
const attachPort = id => { const p = new MessagePort(); p._id = id; portMap.set(id, p); N.portOwn(id, true); return p; };
const detachPort = p => {
  let id = p._id; if (id) { portMap.delete(id); N.portOwn(id, false); } else { const o = p._o, a = N.portNew(); id = a + 1; if (o) { o._id = a; o._o = null; portMap.set(a, o); N.portOwn(a, true); } p._fwd = a; }
  for (const [d, t] of p._bq || []) N.portPost(peer(id), ...packv(d, t)); p._bq = null; p._x = true; return id;
};
{ const P = MessagePort.prototype, post = P.postMessage, del = P._deliver, close = P.close, list = t => Array.isArray(t) ? t : t && t.transfer || [];
  P.postMessage = function (d, t) { t = list(t); if (this._x) return; if (this._id) N.portPost(this._id, ...packv(d, t)); else post.call(this, d, t); };
  P._deliver = function (d, t) { if (this._x && this._fwd) N.portPost(this._fwd, ...packv(d, t)); else del.call(this, d, t); };
  P.close = function () { if (this._id) { N.portClose(this._id); portMap.delete(this._id); } close.call(this); };
  const bp = BroadcastChannel.prototype.postMessage; BroadcastChannel.prototype.postMessage = function (d) { bp.call(this, d); N.bcast(this.name, ...packv(d)); }; }

class Worker extends EventTarget { constructor(u, o = {}) { super(); u = N.resolve(String(u)); const a = N.portNew(); this._p = attachPort(a); this._p._deliver = (data, ports) => fire(this, 'message', { data, ports }, MessageEvent); this._w = N.workerNew(u, String(o.name || ''), a + 1, false, o.type === 'module'); workers.set(this._w, [this]); } postMessage(d, t) { if (this._p) this._p.postMessage(d, t); } terminate() { if (!this._w) return; N.workerEnd(this._w); this._p.close(); workers.delete(this._w); this._w = 0; } }
class SharedWorker extends EventTarget { constructor(u, o = {}) { super(); u = N.resolve(String(u)); const a = N.portNew(); this.port = attachPort(a); const id = N.workerNew(u, String(typeof o === 'string' ? o : o.name || ''), a + 1, true, !!o && o.type === 'module'); workers.has(id) ? workers.get(id).push(this) : workers.set(id, [this]); } }
const workers = new Map(); handlers(Worker.prototype, ['message', 'messageerror', 'error']); handlers(SharedWorker.prototype, ['error']);

// ---- locks shared with workers
class LockManager {
  request(name, o, f) {
    if (typeof o === 'function') { f = o; o = {}; } const mode = o.mode || 'exclusive', sig = o.signal; name = String(name); if (sig && sig.aborted) return pNo(sig.reason);
    return new NP((ok, no) => { let got = false; const id = N.lock(name, mode !== 'shared', !!o.ifAvailable, !!o.steal, k => { got = true; if (sig) sig.removeEventListener('abort', stop); pOk().then(() => f(k ? { name, mode } : null)).then(ok, no).finally(() => { if (k) N.unlock(k); }); }), stop = () => { if (!got) { N.unlock(id); no(sig.reason); } }; if (sig) sig.addEventListener('abort', stop); });
  }
  query() { const r = { held: [], pending: [] }; for (const [name, x, h] of N.locks()) r[h ? 'held' : 'pending'].push({ name, mode: x ? 'exclusive' : 'shared', clientId: '' }); return pOk(r); }
}
navigator.locks = new LockManager();

// ---- IndexedDB. Keys become hex strings whose text order equals IndexedDB key order.
const hx = (n, w) => n.toString(16).padStart(w, '0'), badKey = () => new DOMException('The parameter is not a valid key.', 'DataError'), F64 = new DataView(new ArrayBuffer(8));
const num2 = v => { F64.setFloat64(0, v || 0); let h = F64.getUint32(0), l = F64.getUint32(4); if (h >>> 31) { h = ~h >>> 0; l = ~l >>> 0; } else h = (h | 0x80000000) >>> 0; return hx(h, 8) + hx(l, 8); };
const keyOf = (v, up = []) => {
  if (typeof v === 'number') { if (v !== v) throw badKey(); return '10' + num2(v); } if (v instanceof Date) { const t = v.getTime(); if (t !== t) throw badKey(); return '20' + num2(t); }
  if (typeof v === 'string') { let s = '30'; for (let i = 0; i < v.length; i++) { const c = v.charCodeAt(i); s += c < 0x7f ? hx(c + 1, 2) : 'c' + hx(c, 4); } return s + '00'; }
  if (v instanceof ArrayBuffer || ArrayBuffer.isView(v)) { let s = '40'; for (const b of bytesOf(v)) s += hx(b + 1, 3); return s + '000'; }
  if (Array.isArray(v) && !up.includes(v)) { let s = '50'; for (let i = 0; i < v.length; i++) s += keyOf(v[i], [...up, v]); return s + '00'; } throw badKey();
};
const unkey = s => {
  let i = 0; const n = w => parseInt(s.slice(i, i += w), 16), f = () => { let h = n(8), l = n(8); if (h >>> 31) h = (h & 0x7fffffff) >>> 0; else { h = ~h >>> 0; l = ~l >>> 0; } F64.setUint32(0, h); F64.setUint32(4, l); return F64.getFloat64(0); };
  const rd = () => { switch (s.slice(i, i += 2)) { case '10': return f(); case '20': return new Date(f()); case '30': { const o = []; for (;;) { if (s[i] === 'c') { i++; o.push(n(4)); } else { const c = n(2); if (!c) break; o.push(c - 1); } } let r = ''; for (let k = 0; k < o.length; k += 8192) r += String.fromCharCode(...o.slice(k, k + 8192)); return r; } case '40': { const o = []; for (let c; (c = n(3));) o.push(c - 1); return new Uint8Array(o).buffer; } case '50': { const o = []; while (s.slice(i, i + 2) !== '00') o.push(rd()); i += 2; return o; } } }; return rd();
};
const atPath = (v, p) => { if (p === '') return v; for (const k of p.split('.')) { if (v === null || v === undefined || (typeof v === 'object' || typeof v === 'string' ? v[k] === undefined : true)) return undefined; v = v[k]; } return v; };
const pathKey = (v, p) => { if (Array.isArray(p)) { const r = p.map(q => atPath(v, q)); return r.includes(undefined) ? undefined : r; } return atPath(v, p); };
class IDBKeyRange {
  constructor(l, u, lo, uo) { this.lower = l; this.upper = u; this.lowerOpen = !!lo; this.upperOpen = !!uo; this._l = l === undefined ? '' : keyOf(l) + (lo ? '~' : ''); this._u = u === undefined ? '~' : keyOf(u); if (uo && u !== undefined) this._u = this._u.slice(0, -1) + (this._u.endsWith('0') ? '/~' : String.fromCharCode(this._u.charCodeAt(this._u.length - 1) - 1) + '~'); }
  static only(v) { return new IDBKeyRange(v, v); } static lowerBound(v, o) { keyOf(v); return new IDBKeyRange(v, undefined, o, true); } static upperBound(v, o) { keyOf(v); return new IDBKeyRange(undefined, v, true, o); } static bound(a, b, x, y) { const c = indexedDB.cmp(a, b); if (c > 0 || (c === 0 && (x || y))) throw badKey(); return new IDBKeyRange(a, b, x, y); }
  includes(v) { const k = keyOf(v); return k >= this._l && k <= this._u; }
}
const idbWrite = (...args) => { if (!N.idb(...args)) throw new DOMException('The data could not be saved.', 'QuotaExceededError'); };
const ALLK = { _l: '', _u: '~' }, rng = q => q === undefined || q === null ? ALLK : q instanceof IDBKeyRange ? q : IDBKeyRange.only(q), dead = m => new DOMException(m, 'TransactionInactiveError'), names = a => { const l = [...a].sort(); l.contains = n => l.includes(String(n)); l.item = i => l[i] ?? null; return l; };
class IDBRequest extends EventTarget { constructor(src, tx) { super(); this.source = src; this.transaction = tx; this.readyState = 'pending'; this._e = null; } get result() { if (this.readyState === 'pending') throw new DOMException('The request has not finished.', 'InvalidStateError'); return this._r; } get error() { if (this.readyState === 'pending') throw new DOMException('The request has not finished.', 'InvalidStateError'); return this._e; } }
class IDBOpenDBRequest extends IDBRequest {} class IDBVersionChangeEvent extends Event { constructor(t, o = {}) { super(t, o); this.oldVersion = o.oldVersion || 0; this.newVersion = o.newVersion ?? null; } }
class IDBTransaction extends EventTarget {
  constructor(db, scope, mode, dur) { super(); this.db = db; this._s = scope; this.mode = mode; this.durability = dur || 'default'; this.error = null; this._q = []; this._st = 0; this._on = true; this._stores = new Map(); db._t.add(this); }
  get objectStoreNames() { return this.mode === 'versionchange' ? this.db.objectStoreNames : names(this._s); }
  objectStore(n) { n = String(n); if (this._st === 2) throw new DOMException('The transaction has finished.', 'InvalidStateError'); const m = this.db._m.stores[n]; if (!m || (this.mode !== 'versionchange' && !this._s.includes(n))) throw new DOMException('No objectStore named ' + n + ' in this transaction', 'NotFoundError'); let s = this._stores.get(m.id); if (!s) this._stores.set(m.id, s = new IDBObjectStore(this, m, n)); return s; }
  _start(have) { const go = k => { if (this._st === 2) { if (k) N.unlock(k); return; } this._k = k; if (this.mode !== 'readonly' && !N.idb('begin')) { this._fail(new DOMException('The transaction could not be started.', 'UnknownError')); return; } this._st = 1; this._step(); }; if (have) go(have); else N.lock('', this.mode !== 'readonly', false, false, go); }
  _req(src, f, r) { if (!this._on || this._st === 2) throw dead('The transaction is not active.'); r = r || new IDBRequest(src, this); r.readyState = 'pending'; this._q.push([r, f]); if (this._idle) { this._idle = false; N.task(() => this._step()); } return r; }
  _step() {
    if (this._st !== 1) return; const j = this._q.shift(); if (!j) { this._end(true); return; } const [r, f] = j; let bad = null; try { r._r = f(); r._e = null; } catch (e) { bad = e; r._r = undefined; r._e = e; } r.readyState = 'done'; this._on = true;
    const e = new Event(bad ? 'error' : 'success', { bubbles: !!bad, cancelable: !!bad }); e._up = [this, this.db]; dispatchUp(r, e); if (bad && !e.defaultPrevented) { this._fail(bad); return; } N.task(() => this._step());
  }
  _end(ok) { if (this._st === 2) return; const began = this._st === 1; this._st = 2; this._on = false; if (began && this.mode !== 'readonly') { if (ok && !N.idb('commit')) { ok = false; this.error = new DOMException('The data could not be saved.', 'QuotaExceededError'); } else if (!ok) N.idb('rollback'); } if (!ok) this.db._m = this._m0 || this.db._m; const k = this._k; this._k = 0; if (k) N.unlock(k); this.db._t.delete(this); N.task(() => { const e = new Event(ok ? 'complete' : 'abort', { bubbles: !ok }); e._up = [this.db]; dispatchUp(this, e); if (this._after) this._after(ok); this.db._idle(); }); }
  _fail(err) { if (this._st === 2) return; this.error = err; const l = this._q; this._q = []; this._end(false); for (const [r] of l) { r.readyState = 'done'; r._r = undefined; r._e = new DOMException('The transaction was aborted.', 'AbortError'); N.task(() => { const e = new Event('error', { bubbles: true, cancelable: true }); e._up = [this, this.db]; dispatchUp(r, e); }); } }
  abort() { if (this._st === 2) throw new DOMException('The transaction has finished.', 'InvalidStateError'); this._fail(null); } commit() { this._on = false; }
}
// Requests bubble to their transaction and database, which are not DOM nodes.
const dispatchUp = (t, e) => { const ups = e._up; t.dispatchEvent(e); if (e.bubbles) for (const u of ups) { if (e._s) break; u.dispatchEvent(e); } };
const ixKeys = (ix, v) => { let k; try { k = pathKey(v, ix.path); } catch (_) { return []; } if (k === undefined) return []; if (ix.multi && Array.isArray(k)) { const s = new Set(); for (const x of k) try { s.add(keyOf(x)); } catch (_) {} return [...s]; } try { return [keyOf(k)]; } catch (_) { return []; } };
const scan = (id, ix, r, o = {}) => N.idb('scan', id, ix, r._l, r._u, !!o.rev, o.lim || 0, !!o.val, o.k || '', o.p || '', o.mode || 0, o.off || 0, !!o.uniq, o.store || 0), val = x => unpack(x[0], x[1], true).data;
class IDBObjectStore {
  constructor(t, m, n) { this.transaction = t; this._m = m; this._n = n; this._ix = new Map(); } get name() { return this._n; } get keyPath() { return this._m.path; } get autoIncrement() { return !!this._m.auto; } get indexNames() { return names(Object.keys(this._m.ix)); }
  _w() { if (this.transaction.mode === 'readonly') throw new DOMException('The transaction is read-only.', 'ReadOnlyError'); }
  _put(v, k, add) {
    this._w(); const m = this._m, t = this.transaction; if (!t._on || t._st === 2) throw dead('The transaction is not active.'); v = clone(v); let key; if (m.path !== null) { if (k !== undefined) throw badKey(); const q = pathKey(v, m.path); if (q !== undefined) key = keyOf(q); else if (!m.auto) throw badKey(); } else if (k !== undefined) key = keyOf(k); else if (!m.auto) throw badKey(); const data = key !== undefined || m.path === null ? packv(v, [], true) : null;
    return t._req(this, () => {
      let kk = key, d = data; if (kk === undefined) { const g = (m.gen || 0) + 1; m.gen = g; t.db._save(); kk = keyOf(g); if (m.path !== null) { const ps = m.path.split('.'); let o = v; for (const p of ps.slice(0, -1)) o = o[p] = o[p] === undefined ? {} : o[p]; o[ps[ps.length - 1]] = g; d = packv(v, [], true); } } else if (m.auto && kk.startsWith('10')) { const g = Math.floor(unkey(kk)); if (g > (m.gen || 0)) { m.gen = g; t.db._save(); } }
      const one = { _l: kk, _u: kk }; if (add && N.idb('count', m.id, false, kk, kk)) throw new DOMException('The key already exists.', 'ConstraintError'); const all = Object.values(m.ix).map(i => [i, ixKeys(i, v)]); for (const [i, ks] of all) if (i.uniq) for (const x of ks) if (scan(i.id, true, { _l: x, _u: x }).some(e => e[1] !== kk)) throw new DOMException('A unique index already has this key.', 'ConstraintError');
      for (const [i, ks] of all) { idbWrite('ixDel', i.id, kk, kk); for (const x of ks) idbWrite('ixPut', i.id, x, kk); } if (!N.idb('put', m.id, kk, ...d)) throw new DOMException('The data could not be saved.', 'QuotaExceededError'); return unkey(kk); });
  }
  put(v, k) { return this._put(v, k, false); } add(v, k) { return this._put(v, k, true); }
  delete(q) { this._w(); const r = rng(q); if (r === ALLK) throw badKey(); return this.transaction._req(this, () => this._del(r)); } clear() { this._w(); return this.transaction._req(this, () => this._del(ALLK)); } _del(r) { for (const i of Object.values(this._m.ix)) idbWrite('ixDel', i.id, r._l, r._u); idbWrite('del', this._m.id, r._l, r._u); }
  _all(q, n, o, f) { const r = rng(q); return this.transaction._req(this, () => scan(this._id(), this._isIx(), r, { lim: n, store: this._sid(), ...o }).map(f)); } _id() { return this._m.id; } _isIx() { return false; } _sid() { return this._m.id; }
  get(q) { const r = rng(q); if (r === ALLK) throw badKey(); return this.transaction._req(this, () => { const l = scan(this._id(), this._isIx(), r, { lim: 1, val: true, store: this._sid() }); return l.length ? val(l[0][2]) : undefined; }); } getKey(q) { const r = rng(q); if (r === ALLK) throw badKey(); return this.transaction._req(this, () => { const l = scan(this._id(), this._isIx(), r, { lim: 1 }); return l.length ? unkey(l[0][1]) : undefined; }); }
  getAll(q, n) { return this._all(q, n, { val: true }, e => val(e[2])); } getAllKeys(q, n) { return this._all(q, n, {}, e => unkey(e[1])); } count(q) { const r = rng(q); return this.transaction._req(this, () => N.idb('count', this._id(), this._isIx(), r._l, r._u)); }
  _cur(q, dir = 'next', v) { const c = new (v ? IDBCursorWithValue : IDBCursor)(this, rng(q), dir, v); c.request = this.transaction._req(this, () => c._go({})); return c.request; } openCursor(q, d) { return this._cur(q, d, true); } openKeyCursor(q, d) { return this._cur(q, d, false); }
  index(n) { n = String(n); const m = this._m.ix[n]; if (!m) throw new DOMException('No index named ' + n, 'NotFoundError'); let i = this._ix.get(m.id); if (!i) this._ix.set(m.id, i = new IDBIndex(this, m, n)); return i; }
  createIndex(n, path, o = {}) { const t = this.transaction; if (t.mode !== 'versionchange') throw new DOMException('Not a version change transaction', 'InvalidStateError'); n = String(n); if (this._m.ix[n]) throw new DOMException('The index already exists', 'ConstraintError'); const m = this._m.ix[n] = { id: t.db._nid(), path: Array.isArray(path) ? path.map(String) : String(path), uniq: !!o.unique, multi: !!o.multiEntry }; t.db._save(); t._req(this, () => { for (const e of scan(this._m.id, false, ALLK, { val: true })) for (const k of ixKeys(m, val(e[2]))) { if (m.uniq && N.idb('count', m.id, true, k, k)) throw new DOMException('A unique index has duplicate keys.', 'ConstraintError'); idbWrite('ixPut', m.id, k, e[1]); } }, new IDBRequest(this, t)); return this.index(n); }
  deleteIndex(n) { const m = this._m.ix[n]; if (!m) throw new DOMException('No index named ' + n, 'NotFoundError'); delete this._m.ix[n]; this.transaction.db._save(); this.transaction._req(this, () => idbWrite('ixDel', m.id, '', '~')); }
}
class IDBIndex { constructor(s, m, n) { this.objectStore = s; this.transaction = s.transaction; this._m = m; this.name = n; } get keyPath() { return this._m.path; } get unique() { return this._m.uniq; } get multiEntry() { return this._m.multi; } _id() { return this._m.id; } _isIx() { return true; } _sid() { return this.objectStore._m.id; } }
for (const k of ['get', 'getKey', 'getAll', 'getAllKeys', 'count', 'openCursor', 'openKeyCursor', '_all', '_cur']) def(IDBIndex.prototype, k, IDBObjectStore.prototype[k]);
class IDBCursor {
  constructor(src, r, dir, v) { this.source = src; this.direction = dir; this._g = r; this._v = v; this._got = false; }
  _go(o) { const s = this.source, rev = this.direction.startsWith('prev'), uniq = this.direction.endsWith('unique'); let g = this._g, m = { rev, uniq, lim: 1, val: this._v, store: s._sid(), off: o.n ? o.n - 1 : 0 }; if (this._k !== undefined) { m.mode = uniq ? 2 : 1; m.k = this._k; m.p = this._p; if (o.key !== undefined) { if (rev ? o.key >= this._k && !o.pk : o.key <= this._k && !o.pk) throw badKey(); g = rev ? { _l: g._l, _u: o.key < g._u ? o.key : g._u } : { _l: o.key > g._l ? o.key : g._l, _u: g._u }; } }
    let l = scan(s._id(), s._isIx(), g, m); if (o.pk !== undefined) { m.lim = 0; l = scan(s._id(), s._isIx(), g, m).filter(e => e[0] !== o.key || (rev ? e[1] <= o.pk : e[1] >= o.pk)); } if (!l.length) { this._got = false; return null; } const e = l[0]; this._k = e[0]; this._p = e[1]; this.key = unkey(e[0]); this.primaryKey = unkey(e[1]); if (this._v) this.value = val(e[2]); this._got = true; return this; }
  _next(o) { if (!this._got) throw new DOMException('The cursor is not on a record.', 'InvalidStateError'); this._got = false; this.source.transaction._req(this.source, () => this._go(o), this.request); }
  continue(k) { this._next(k === undefined ? {} : { key: keyOf(k) }); } advance(n) { if (!(n > 0)) throw new TypeError('advance needs a positive count'); this._next({ n }); } continuePrimaryKey(k, p) { this._next({ key: keyOf(k), pk: keyOf(p) }); } _st() { return this.source.objectStore || this.source; } update(v) { const s = this._st(); return s.keyPath === null ? s.put(v, this.primaryKey) : s.put(v); } delete() { return this._st().delete(this.primaryKey); }
}
class IDBCursorWithValue extends IDBCursor {}
const openDbs = new Set();
class IDBDatabase extends EventTarget {
  constructor(n, m) { super(); this.name = n; this._m = m; this._t = new Set(); openDbs.add(this); } get version() { return this._m.version; } get objectStoreNames() { return names(Object.keys(this._m.stores)); } _writeMeta(n, v) { if (N.idb('setMeta', n, v)) return; const e = new DOMException('The database metadata could not be saved.', 'QuotaExceededError'); if (this._vc) this._vc._fail(e); throw e; } _save() { this._writeMeta(this.name, JSON.stringify(this._m)); } _nid() { const g = JSON.parse(N.idb('meta', '\u0001ids') || '1'); this._writeMeta('\u0001ids', String(g + 1)); return g; }
  transaction(s, mode = 'readonly', o = {}) { if (this._c) throw new DOMException('The database connection is closing.', 'InvalidStateError'); if (this._vc) throw new DOMException('A version change is running.', 'InvalidStateError'); s = typeof s === 'string' ? [s] : [...new Set([...s].map(String))]; for (const n of s) if (!this._m.stores[n]) throw new DOMException('No objectStore named ' + n, 'NotFoundError'); if (!s.length) throw new DOMException('No stores given', 'InvalidAccessError'); if (mode !== 'readonly' && mode !== 'readwrite') throw new TypeError('Bad transaction mode'); const t = new IDBTransaction(this, s, mode, o.durability); if (mode !== 'readonly') t._fresh = true; t._start(); return t; }
  createObjectStore(n, o = {}) { const t = this._vc; if (!t) throw new DOMException('Not a version change transaction', 'InvalidStateError'); n = String(n); if (this._m.stores[n]) throw new DOMException('The object store already exists', 'ConstraintError'); const p = o && o.keyPath; this._m.stores[n] = { id: this._nid(), path: p === undefined || p === null ? null : Array.isArray(p) ? p.map(String) : String(p), auto: !!(o && o.autoIncrement), gen: 0, ix: {} }; this._save(); return t.objectStore(n); }
  deleteObjectStore(n) { const t = this._vc, m = this._m.stores[n]; if (!t) throw new DOMException('Not a version change transaction', 'InvalidStateError'); if (!m) throw new DOMException('No objectStore named ' + n, 'NotFoundError'); try { new IDBObjectStore(t, m, n)._del(ALLK); } catch (e) { t._fail(e); throw e; } delete this._m.stores[n]; this._save(); }
  close() { this._c = true; this._idle(); } _idle() { if (this._c && !this._t.size) { openDbs.delete(this); for (const f of [...idbWait]) f(); } }
}
const idbWait = new Set(), dbq = new Map(), rootTx = tx => { const m = N.idb('meta', tx.db.name); if (m) tx.db._m = JSON.parse(m); };
// Stores' definitions (including auto-increment counters) are re-read when a write starts, because a worker may have changed them.
{ const start = IDBTransaction.prototype._start; IDBTransaction.prototype._start = function (h) { if (!h && this._fresh) { const step = this._step; this._step = function () { this._step = step; const m = JSON.parse(N.idb('meta', this.db.name) || 'null'); if (m) for (const n in m.stores) if (this.db._m.stores[n]) this.db._m.stores[n].gen = m.stores[n].gen; step.call(this); }; } start.call(this, h); }; }
const idbOpen = (name, ver, del) => {
  const r = new IDBOpenDBRequest(null, null), fin = (ok, v, type, init) => { r.readyState = 'done'; if (ok) { r._r = v; r._e = null; } else { r._r = undefined; r._e = v; } r.dispatchEvent(type ? new IDBVersionChangeEvent(type, init) : new Event(ok ? 'success' : 'error', { bubbles: !ok, cancelable: !ok })); };
  const run = next => N.lock('', true, false, false, k => {
    const raw = N.idb('meta', name), m = raw ? JSON.parse(raw) : { version: 0, stores: {} }, old = m.version, to = del ? null : ver === undefined ? old || 1 : ver;
    if (!del && to < old) { N.unlock(k); fin(false, new DOMException(`The requested version (${to}) is less than the existing version (${old}).`, 'VersionError')); next(); return; } if (!del && to === old) { N.unlock(k); fin(true, new IDBDatabase(name, m)); next(); return; }
    const others = () => [...openDbs].filter(d => d.name === name); N.unlock(k); for (const d of others()) if (!d._c) d.dispatchEvent(new IDBVersionChangeEvent('versionchange', { oldVersion: old, newVersion: to }));
    const go = () => { if (others().length) return; idbWait.delete(go); N.lock('', true, false, false, k2 => {
      if (del) {
        const began = N.idb('begin'); let ok = began;
        if (began) {
          for (const s of Object.values(m.stores)) {
            for (const i of Object.values(s.ix)) if (!N.idb('ixDel', i.id, '', '~')) ok = false;
            if (!N.idb('del', s.id, '', '~')) ok = false;
          }
          if (!N.idb('dropMeta', name)) ok = false;
          if (ok) ok = !!N.idb('commit'); else N.idb('rollback');
        }
        N.unlock(k2);
        if (ok) fin(true, undefined, 'success', { oldVersion: old, newVersion: null });
        else fin(false, new DOMException('The database could not be deleted.', 'UnknownError'));
        next(); return;
      }
      if (!N.idb('begin')) { N.unlock(k2); fin(false, new DOMException('The upgrade could not be started.', 'UnknownError')); next(); return; }
      const db = new IDBDatabase(name, m), t = db._vc = new IDBTransaction(db, [], 'versionchange'); t._m0 = JSON.parse(JSON.stringify(m)); r.transaction = t; r._r = db; r.readyState = 'done'; t._k = k2; t._st = 1; t._after = ok => { db._vc = null; r.transaction = null; if (ok && !db._c) fin(true, db); else { db.close(); fin(false, t.error || new DOMException('The upgrade was aborted.', 'AbortError')); } next(); }; m.version = to; try { db._save(); } catch (_) { return; }
      r.dispatchEvent(new IDBVersionChangeEvent('upgradeneeded', { oldVersion: old, newVersion: to })); if (t._st === 1) N.task(() => t._step()); }); };
    if (others().length) { idbWait.add(go); N.task(() => { if (idbWait.has(go) && others().length) r.dispatchEvent(new IDBVersionChangeEvent('blocked', { oldVersion: old, newVersion: to })); }); } go(); });
  const q = dbq.get(name) || []; dbq.set(name, q); const next = () => { q.shift(); if (q.length) q[0](); else dbq.delete(name); }; q.push(() => run(next)); if (q.length === 1) run(next); return r;
};
class IDBFactory { open(n, v) { if (v !== undefined) { v = Math.floor(Number(v)); if (!(v >= 1)) throw new TypeError('The version must be a positive integer'); } return idbOpen(String(n), v, false); } deleteDatabase(n) { return idbOpen(String(n), undefined, true); } databases() { return pOk(N.idb('names').filter(x => x[0] !== '\u0001ids').map(([name, m]) => ({ name, version: JSON.parse(m).version }))); } cmp(a, b) { a = keyOf(a); b = keyOf(b); return a < b ? -1 : a > b ? 1 : 0; } }
const indexedDB = new IDBFactory(); handlers(IDBRequest.prototype, ['success', 'error']); handlers(IDBOpenDBRequest.prototype, ['blocked', 'upgradeneeded']); handlers(IDBTransaction.prototype, ['complete', 'abort', 'error']); handlers(IDBDatabase.prototype, ['abort', 'close', 'error', 'versionchange']);

// ---- ECDH and ECDSA on the NIST curves
{ const CV = { 'P-256': 256, 'P-384': 384, 'P-521': 521 }, OID = { 256: '06082a8648ce3d030107', 384: '06052b81040022', 521: '06052b81040023' }, len = b => Math.ceil(b / 8), isEc = a => /^(ECDH|ECDSA)$/.test(ALG(a)), hex = s => Uint8Array.from(s.match(/../g), x => parseInt(x, 16)), cat = (...l) => { const r = new Uint8Array(l.reduce((n, x) => n + x.length, 0)); let k = 0; for (const x of l) { r.set(x, k); k += x.length; } return r; };
  const der = (t, ...l) => { const b = cat(...l), n = b.length; return cat(n < 128 ? [t, n] : n < 256 ? [t, 0x81, n] : [t, 0x82, n >> 8, n & 255], b); }, algId = b => der(0x30, hex('06072a8648ce3d0201'), hex(OID[b])), key = (type, a, k, x, u) => mkKey({ type, extractable: type === 'public' || !!x, usages: [...u], algorithm: { name: ALG(a), namedCurve: a.namedCurve } }, k), bits = a => CV[a.namedCurve] || unsup('curve ' + a.namedCurve), pub = k => keyBytes(k).slice(0, 1 + 2 * len(CV[k.algorithm.namedCurve])), bad = () => new DOMException('The key data is not valid.', 'DataError'), o = { ...subtle };
  const check = (b, k, priv) => { if (k.length !== 1 + (priv ? 3 : 2) * len(b) || k[0] !== 4 || !(priv ? N.ec('ecdh', b, exact(k), exact(k.slice(0, 1 + 2 * len(b)))) : N.ec('check', b, exact(k)))) throw bad(); return k; };
  subtle.generateKey = guard(async (a, x, u) => { if (!isEc(a)) return o.generateKey(a, x, u); const b = bits(a), k = new Uint8Array(N.ec('gen', b)), ec = ALG(a) === 'ECDH'; return { publicKey: key('public', a, k.slice(0, 1 + 2 * len(b)), true, u.filter(q => q === 'verify')), privateKey: key('private', a, k, x, u.filter(q => ec ? q.startsWith('derive') : q === 'sign')) }; });
  subtle.importKey = guard(async (f, k, a, x, u) => { if (!isEc(a)) return o.importKey(f, k, a, x, u); const b = bits(a), L = len(b); if (f === 'raw') return key('public', a, check(b, bytesOf(k).slice()), x, u); if (f === 'jwk') { const p = s => { const v = unb64u(s); if (v.length !== L) throw bad(); return v; }, q = cat([4], p(k.x), p(k.y)); return k.d ? key('private', a, check(b, cat(q, p(k.d)), true), x, u) : key('public', a, check(b, q), x, u); }
    const d = bytesOf(k); if (f === 'spki') return key('public', a, check(b, d.slice(d.length - 1 - 2 * L)), x, u); if (f === 'pkcs8') { const mark = cat([2, 1, 1, 4, L]); for (let i = 0; i + mark.length + L <= d.length; i++) if (mark.every((v, j) => d[i + j] === v)) { const s = d.slice(i + mark.length, i + mark.length + L), rest = d.slice(i + mark.length + L); if (rest.length < 1 + 2 * L) break; return key('private', a, check(b, cat(rest.slice(rest.length - 1 - 2 * L), s), true), x, u); } unsup('importKey pkcs8 without a public key'); } unsup('importKey ' + f); });
  subtle.exportKey = guard(async (f, k) => { if (!isEc(k.algorithm)) return o.exportKey(f, k); if (!k.extractable) throw new DOMException('Key is not extractable', 'InvalidAccessError'); const b = CV[k.algorithm.namedCurve], L = len(b), p = pub(k); if (f === 'raw' && k.type === 'public') return exact(p); if (f === 'jwk') { const j = { kty: 'EC', crv: k.algorithm.namedCurve, x: b64u(p.slice(1, 1 + L)), y: b64u(p.slice(1 + L)), ext: true, key_ops: k.usages }; if (k.type === 'private') j.d = b64u(keyBytes(k).slice(1 + 2 * L)); return j; } if (f === 'spki' && k.type === 'public') return exact(der(0x30, algId(b), der(3, [0], p))); if (f === 'pkcs8' && k.type === 'private') return exact(der(0x30, [2, 1, 0], algId(b), der(4, der(0x30, [2, 1, 1], der(4, keyBytes(k).slice(1 + 2 * L)), der(0xa1, der(3, [0], p)))))); throw new DOMException('Unsupported export', 'InvalidAccessError'); });
  subtle.deriveBits = guard(async (a, k, n) => { if (ALG(a) !== 'ECDH') return o.deriveBits(a, k, n); const r = N.ec('ecdh', CV[k.algorithm.namedCurve], exact(keyBytes(k)), exact(keyBytes(a.public))); if (!r) throw new DOMException('Key agreement failed', 'OperationError'); if (n && n > r.byteLength * 8) throw new DOMException('Too many bits requested', 'OperationError'); return n ? r.slice(0, n / 8) : r; });
  subtle.sign = guard(async (a, k, d) => ALG(a) === 'ECDSA' ? N.ec('sign', CV[k.algorithm.namedCurve], exact(keyBytes(k)), hashOf(a), exact(bytesOf(d))) ?? (() => { throw new Error('Signing failed'); })() : o.sign(a, k, d)); subtle.verify = guard(async (a, k, s, d) => ALG(a) === 'ECDSA' ? N.ec('verify', CV[k.algorithm.namedCurve], exact(keyBytes(k)), hashOf(a), exact(bytesOf(d)), exact(bytesOf(s))) === true : o.verify(a, k, s, d)); }

expose({ Worker, SharedWorker, LockManager, indexedDB, IDBFactory, IDBKeyRange, IDBRequest, IDBOpenDBRequest, IDBVersionChangeEvent, IDBTransaction, IDBObjectStore, IDBIndex, IDBCursor, IDBCursorWithValue, IDBDatabase });
N.hooks({
  port(id, s, b) { const p = portMap.get(id); if (!p) return; const { data, ports } = unpack(s, b); p._deliver(data, ports); }, bcast(name, s, b) { for (const c of bcs.get(name) || []) fire(c, 'message', { data: unpack(s, b).data, origin: G.location.origin }, MessageEvent); },
  workerError(id, message, fatal) { const list = workers.get(id) || []; if (fatal) { workers.delete(id); for (const w of list) { if (w instanceof Worker) { w._p.close(); w._w = 0; } else w.port.close(); } } for (const w of list) fire(w, 'error', { message, cancelable: true }, ErrorEvent); }, workerStart() { if (heldPort) N.portOwn(heldPort, true); heldPort = 0; }, connect(id) { const p = attachPort(id); fire(G, 'connect', { ports: [p], source: p, data: '' }, MessageEvent); },
});
if (N.worker) {  // this heap belongs to a worker: replace the window surface with a worker one
  const [url, name, port, shared, module] = N.worker, keep = ['Node', 'EventTarget'];
  for (const k of Object.getOwnPropertyNames(G)) if (/^(HTML|SVG|CSSStyle|DOMParser|XMLSerializer|Element|Text$|Comment|DocumentFragment|DocumentType|Document|Selection|Range$|StaticRange|AbstractRange|Image$|Audio|MutationObserver|WebKitMutationObserver|IntersectionObserver|ResizeObserver|Storage$|StorageEvent|History|MediaQueryList|TreeWalker|NodeList|SharedWorker)/.test(k)) delete G[k];
  for (const k of ['Node', 'Window', 'window', 'document', 'parent', 'top', 'frames', 'localStorage', 'sessionStorage', 'history', 'getComputedStyle', 'getSelection', 'matchMedia', 'alert', 'confirm', 'prompt', 'open', 'scrollTo', 'scrollBy', 'scroll', 'customElements', 'innerWidth', 'innerHeight', 'outerWidth', 'outerHeight', 'scrollX', 'scrollY', 'pageXOffset', 'pageYOffset', 'screen', 'visualViewport']) delete G[k];
  const loc = new URL(url); def(G, 'location', { href: loc.href, origin: loc.origin === 'null' ? new URL(N.url()).origin : loc.origin, protocol: loc.protocol, host: loc.host, hostname: loc.hostname, port: loc.port, pathname: loc.pathname, search: loc.search, hash: loc.hash, toString: () => loc.href });
  class WorkerGlobalScope extends EventTarget { static [Symbol.hasInstance](o) { return o === G; } } const Kind = shared ? class SharedWorkerGlobalScope extends WorkerGlobalScope {} : class DedicatedWorkerGlobalScope extends WorkerGlobalScope {}; def(G, 'WorkerGlobalScope', WorkerGlobalScope); def(G, Kind.name, Kind); Object.defineProperty(G, Symbol.toStringTag, { value: Kind.name, configurable: true });
  def(G, 'self', G); def(G, 'name', name); def(G, 'WorkerNavigator', G.Navigator); delete G.Navigator; def(G, 'close', () => N.workerEnd(0)); def(G, 'importScripts', (...l) => { if (module) throw new TypeError('Module workers use import instead of importScripts.'); for (const u of l) if (!N.importScript(String(u))) throw new DOMException('Could not load ' + u, 'NetworkError'); });
  const rep = G.reportError; def(G, 'reportError', e => { rep(e); N.workerError(e && e.message ? String(e.message) : String(e)); }); handlers(G, ['message', 'messageerror', 'connect', 'error', 'unhandledrejection']);
  if (!shared) { let p; if (module) { p = new MessagePort(); p._id = heldPort = port; portMap.set(port, p); } else p = attachPort(port); p._deliver = (data, ports) => fire(G, 'message', { data, ports }, MessageEvent); def(G, 'postMessage', (d, t) => p.postMessage(d, t)); }
}
})
