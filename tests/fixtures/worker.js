importScripts('lib.js'); onmessage = e => { const p = e.ports[0]; p.onmessage = m => p.postMessage('port:' + m.data + ':' + lib); };
