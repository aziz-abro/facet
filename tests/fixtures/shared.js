let n = 0; onconnect = e => { const p = e.ports[0]; p.postMessage(++n); };
