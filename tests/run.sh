#!/bin/zsh
# Runs independent checks in parallel. Usage: tests/run.sh [--live]   (--live also loads public, signed-out Facebook pages)
cd "${0:a:h}/.." || exit 1
# Respect make's exit status even when the linker or code signer fails without printing “error”.
make -j8 > /dev/null || exit 1
PIDS=(); OUT=$(mktemp -d); PORT=$((20000 + RANDOM % 20000)); python3 tests/server.py $PORT >/dev/null 2>&1 & SRV=($!); python3 tests/server.py $((PORT + 9)) >/dev/null 2>&1 & SRV+=($!)  # the second one counts as another site
python3 tests/cookie-server.py $((PORT+11)) > $OUT/cookie-server 2>&1 & SRV+=($!)
trap 'kill $SRV 2>/dev/null; rm -rf "$OUT"' EXIT; sleep 0.6
U=http://127.0.0.1:$PORT; O=http://127.0.0.1:$((PORT + 9)); R="Object.entries(results).map(x => x.join(': ')).join(String.fromCharCode(10))"
t() { local n=$1 want=$2; shift 2; ( timeout ${LIMIT:-55} ${FACET_SHELL:-./build/facet-shell} "$@" --quiet > $OUT/$n.log 2>&1; c=$?; if [ $c -eq 0 ] && grep -qE -- "$want" $OUT/$n.log && ! grep -q FAIL $OUT/$n.log; then echo "pass  $n"; else echo $n >> $OUT/failed; echo "FAIL  $n (exit $c)"; { grep -E "FAIL|stale" $OUT/$n.log || tail -4 $OUT/$n.log; } | cut -c1-300; fi ) & PIDS+=($!); }
# A failing action must fail the run even if earlier output matched a check.
( cli_exit() {
    local want=$1; shift
    FACET_SLOW=0.02 timeout 8 ${FACET_SHELL:-./build/facet-shell} tests/fixtures/navigation.html --quiet --wait 0 "$@" >>$OUT/cli.log 2>&1
    [[ $? == $want ]]
  }
  if cli_exit 2 --size invalid && cli_exit 2 --expect missing &&
     cli_exit 1 --js "throw new Error('expected')" && cli_exit 1 --expect negative false &&
     cli_exit 1 --until false && cli_exit 0 --expect positive true; then echo "pass  cli-status"
  else echo cli-status >> $OUT/failed; echo "FAIL  cli-status"; tail -8 $OUT/cli.log; fi ) & PIDS+=($!)
scroll=(); for k in {1..30}; do scroll+=(--scroll 900 --wait 60); done
t accessibility-media 'cssAndJS: ok' $U/accessibility-media.html --until 'window.done' --js "$R"
t scroll-motion 'scroll motion: ok' $U/scroll-motion.html --size 500x400 --until "window.result !== 'running'" --js 'window.result'
t script-modes 'ok script modes' "$U/script-modes.html?other=$O" --wait 450 --expect 'script modes' "window.outcome === 'true,true,false,true,false,3' || window.outcome"
t image-modes 'image-modes: ok' "$U/image-modes.html?other=$O" --until 'window.done' --js "Object.keys(results).length === 4 && Object.values(results).every(x => x === 'ok') ? 'image-modes: ok' : 'FAIL ' + JSON.stringify(results)"
t geometry 'geometry: ok' $U/geometry.html --size 500x400 --wait 200 --js 'testGeometry()'
t observers 'xhr reopen cancels old timeout: ok' $U/observers.html --until 'window.done' --js "$R"
t worker-lifecycle 'ok end' $U/worker-lifecycle.html --until 'window.done' --expect lifecycle 'results.worker === true && results.transaction === true || JSON.stringify(results)' --expect end true
t mse-lifecycle 'lifecycle ok' $U/mse-lifecycle.html --until "document.getElementById('out')?.textContent !== 'running'" --js "document.getElementById('out').textContent"
t edit-history 'ok end' $U/edit-history.html --wait 300 --click '#field' --paste 'a😀x' --expect 'maxlength preserves emoji' "field.value === 'a😀'" --js 'field.setSelectionRange(1,3); 1' --paste 'é' --js 'cancelUndo = true; 1' --cmd undo --expect 'canceled undo' "field.value === 'aé'" --cmd undo --expect 'undo restores selection' "field.value === 'a😀' && field.selectionStart === 1 && field.selectionEnd === 3" --cmd redo --expect redo "field.value === 'aé'" --cmd undo --compose '中' --compose '中文' --commit '中文' --expect composition "field.value === 'a中文'" --cmd undo --expect 'composition grouped' "field.value === 'a😀'" --click '#other' --cmd undo --expect 'focus isolates history' "other.value === '' && field.value === 'a😀'" --expect end true
t cookies 'cookies: ok' "http://localhost:$((PORT+11))/cookies.html" --until 'window.done' --expect 'same-site cookies' 'Object.values(results).every(Boolean) && Object.keys(results).length === 5' --js "location.href='http://127.0.0.1:$((PORT+11))/cookies.html?stage=other';1" --until 'typeof window.received === "string"' --js "(!window.received.includes('strict=') && window.received.includes('lax=two') && window.received.includes('default=three') && new URLSearchParams(location.search).get('cross') === '') ? 'cookies: ok' : 'FAIL ' + window.received"
# Abandon an active parser, then exercise same-document and cross-document history.
t interrupted 'ok new document' $U/slow-script.html --until "document.title === 'Waiting'" --js "location.href='/navigation.html'; 1" --expect 'new document' "document.title === 'Navigation' && document.readyState === 'complete' && !window.finished"
t referrer 'ok end' "$U/navigation.html?tab=chat#last%20post" --size 500x400 --wait 250 \
  --expect 'initial anchor' "scrollY === 1000 && !events.length && !document.referrer" \
  --js "Promise.all([fetch('/echo'),fetch('$O/echo')].map(async r=>(await (await r).json()).referer)).then(a=>window.refs=a);1" \
  --expect 'referrer scope' "refs[0] === '$U/navigation.html?tab=chat' && refs[1] === '$U/'" \
  --js "location.href='/navigation.html?next';1" --expect 'same origin' "document.referrer === '$U/navigation.html?tab=chat'" \
  --js "location.href='$O/navigation.html?next';1" --expect 'cross origin' "location.origin === '$O' && document.referrer === '$U/'" --expect end true
t history 'ok end' $U/navigation.html --size 500x400 --wait 200 \
  --click '#jump' --expect 'decoded anchor' 'scrollY === 1000 && events[0][3] && events[0][1].endsWith("/navigation.html") && events[0][2] === location.href' \
  --js "location.hash='last%20post';1" --expect 'same fragment' 'history.length === 2 && events.length === 1' \
  --back --expect 'back event order' "events.map(e=>e[0]).join() === 'hashchange,popstate,hashchange' && scrollY === 0" \
  --js "history.scrollRestoration='manual'; history.replaceState({page:1},''); history.state.page=2; history.pushState({},'', '?thread'); scrollTo(0,380); history.back(); 1" \
  --expect 'manual restoration' 'history.state.page === 1 && scrollY === 380' \
  --js "location.href='/say?code=204'; 1" --wait 400 --expect 'no content keeps document' "document.title === 'Navigation' && history.length === 2" --expect end true
t interrupted-back 'ok end' "$U/say?wait=0.55&body=first" --until "document.body?.innerText === 'first'" \
  --js "location.href='/navigation.html';1" --until "document.title === 'Navigation'" \
  --js "history.back(); setTimeout(() => location.href='/bar.html', 80);1" --until "location.pathname === '/bar.html'" \
  --back --expect 'canceled traversal keeps history' "document.title === 'Navigation' && history.length === 3" --expect end true
t platform 'fetch.stream: ok' $U/web.html --wait 4000 --js "$R"
t storage 'speed check: ok' $U/store.html --wait 4500 --js "$R"
t storage-restart 'later: ok' $U/store.html --profile $OUT/p --wait 4000 --js "location.reload();1" --wait 4500 --js "'later: ' + (results.keptKeyFrom === 'an earlier run' ? 'ok' : 'FAIL')"
t sturdy 'many children: ok' $U/sturdy.html --size 600x500 --until "window.done" --js "$R" --js "location.reload()" --wait 1000 --expect "still here after a reload" "document.title === 'sturdy'"
for k in 62 124; do t churn-$k "churn: ok" "$U/churn.html?$k" --size 500x500 --verify --until "window.done" --js "bad ? 'FAIL ' + bad : 'churn: ok'"; done
# Lists that scroll by themselves (chats, side lists): random changes in and around them, between turns of the wheel.
for k in 3 5 25 43 53; do RANDOM=$k; a=(); for ((n = 0; n < 40; n++)); do case $((RANDOM % 4)) in 0) p=120,300;; 1|2) p=840,560;; 3) p=450,400;; esac; for ((q = RANDOM % 4; q >= 0; q--)); do a+=(--wheel $p,$((RANDOM % 500 - 250))); done; a+=(--js "for(let i=$((RANDOM % 3));i>=0;i--)step();1"); ((RANDOM % 3)) || a+=(--wait 30); done
  t lists-$k '0 stale, [1-9][0-9]+ with a list' "$U/lists.html?$k" --size 1000x700 --verify --wait 200 "${a[@]}"; done
t endless-feed 'feed: ok' $U/feed.html --size 1000x800 --wait 400 "${scroll[@]}" --wait 500 --js "stats.posts > 60 && stats.live < 20 && stats.plays > 3 && stats.pauses >= stats.plays - 1 ? 'feed: ok' : 'FAIL ' + JSON.stringify(stats)"
t video 'video: ok' $U/feed.html --size 1000x800 --wait 400 --js "document.querySelector('#p3').scrollIntoView();1" --wait 1800 --js "(v => !v.paused && v.currentTime > .3 ? 'video: ok' : 'FAIL ' + v.currentTime)(document.querySelector('#p3 video'))"
t video-held-rate 'playing@0 moved' $U/feed.html --wait 300 --js "(()=>{const v=document.createElement('video');v.muted=true;v.src='clip.mp4';document.body.prepend(v);v.playbackRate=0;v.onplaying=()=>{window.L=window.L||'playing@'+v.playbackRate;v.playbackRate=1};v.play();window.V=v;return 1})()" --wait 1800 --js "L + (V.currentTime > .3 ? ' moved' : ' FAIL')"
t editing '\["heXllo","a\\nb","note ok",' $U/edit.html --wait 200 --click 60,25 --type hello --key ArrowLeft --key ArrowLeft --key ArrowLeft --type X --click 60,70 --type a --key Enter --type b --click 60,150 --type "note no" --key Backspace --key Backspace --type ok --wait 60 --js "state()"

t handlers 'ok end' $U/handlers.html --size 300x300 --until "L.includes('imgerr') && L.includes('load')" --click "#b" --click "#a" --click "#p" --js "doc.getElementById('p').setAttribute('onclick','L.push(1)');1" --click "#p" --expect "markup handlers" "L.join() === 'load,imgerr,b object,submit b,old,1' || L" --expect end true
t repaint 'ok end' $U/repaint.html --size 300x160 --verify --until "document.readyState === 'complete'" --wait 100 --js "globalThis.g=i=>document.getElementById(i);g('a').style.background='#ff0';g('b').style.transform='scaleX(1)';g('c').style.transform='translateX(100px)';1" --expect "boxes follow style" "[...'abc'].map(i => g(i).getBoundingClientRect()).map(r => r.x + ' ' + r.width).join() === '0 100,0 100,100 100'" --expect end true

SITES=(--size 400x220 --verify --wait 300 --expect modules "L.join('/') === 'classic/a/inline A1 true true/dynamic DA/missing' || L.join('/')" --expect "grid and flex sizes" "(s => s === 'gh 0,60,400,20|gs 0,80,100,50|gm 100,80,300,50|h 0,165,60,50|hl 0,165,60,50|fa 80,165,60,20|fb 80,185,60,19' || s)('gh gs gm h hl fa fb'.split(' ').map(i => i + ' ' + box(i)).join('|'))" --expect "autoplay picks a playable source" "(v => !v.paused && v.currentTime > .3)(document.querySelector('video'))")
t sites 'pixels: ok' $U/sites.html "${SITES[@]}" --png $OUT/sites.png --js "'pixels: ok'"
t window 'ok selecting' $U/window.html --size 300x200 --verify --wait 200 --expect "columns shrink" "q('c2').getBoundingClientRect().right === 300 || q('c2').getBoundingClientRect().right" --expect "page height" "document.documentElement.scrollHeight === 1200 || document.documentElement.scrollHeight" --scroll 300 --wait 100 --expect scrolls "scrollY === 300" --js "scrollTo(0,0);1" --wait 80 --click "#b" --expect "selecting in an editor gives it focus" "document.activeElement === q('ed')"
t codecs 'ok wrapped key' $U/bar.html --wait 100 --js "(async () => { const b = new TextEncoder().encode('hello '.repeat(500)), pipe = (x, s) => new Response(new Blob([x]).stream().pipeThrough(s)), z = await pipe(b, new CompressionStream('gzip')).arrayBuffer(); globalThis.gz = z.byteLength < 200 && await pipe(z, new DecompressionStream('gzip')).text() === 'hello '.repeat(500); const S = crypto.subtle, kek = await S.importKey('raw', Uint8Array.from({ length: 16 }, (_, i) => i), 'AES-KW', false, ['wrapKey', 'unwrapKey']), k = await S.importKey('raw', Uint8Array.from({ length: 16 }, (_, i) => i * 17), 'AES-GCM', true, ['encrypt']), w = await S.wrapKey('raw', k, kek, 'AES-KW'), u = await S.exportKey('raw', await S.unwrapKey('raw', w, kek, 'AES-KW', 'AES-GCM', true, ['encrypt'])); globalThis.kw = [...new Uint8Array(w)].map(x => x.toString(16).padStart(2, '0')).join('') + ' ' + new Uint8Array(u)[15] })().catch(e => globalThis.kw = String(e)); 1" --until "globalThis.kw" --expect compression "gz === true" --expect "wrapped key" "kw === '1fa68b0a8112b447aef34bd8fb5a7b829d3e862371d2cfe5 255' || kw"
t embedded-video 'ok data' $U/bar.html --wait 200 --js "window.go=(k,u)=>{const v=document.createElement('video');v.muted=true;v.id=k;v.src=u;document.body.append(v);v.play()};fetch('clip.mp4').then(r=>r.blob()).then(b=>{go('blob',URL.createObjectURL(b));const f=new FileReader();f.onload=()=>go('data',f.result);f.readAsDataURL(b)});1" --expect blob "document.getElementById('blob')?.currentTime > .3" --expect data "document.getElementById('data')?.currentTime > .3"
t mse 'all ok' $U/mse.html --size 360x280 --until "document.getElementById('out')?.textContent !== 'running'" --js "document.getElementById('out').textContent"
t scrollbar 'ok end' $U/bar.html --size 300x200 --verify --wait 200 --js "grow.style.height='900px';1" --wait 200 --js "grow.style.height='2000px';1" --wait 200 --expect end "document.documentElement.scrollHeight === 2000"

# What one site may learn from another, scripts in markup, leaving a page with unsaved work, saving a file.
t guard 'ok storage comes back' "$U/guard.html?other=$O" --until "window.done" --js "$R" --click '#copy' --expect "copy after a click" "window.copied === 'yes' || String(window.copied)" --click '#file' --js "location.href = '$O/guard.html?other=$U'; 1" --until "location.port === '$((PORT + 9))' && window.done" --expect "other site has its own storage" "localStorage.getItem('asked') === null" --back --until "location.port === '$PORT' && window.done" --expect "storage comes back" "+localStorage.getItem('asked') >= 1 || localStorage.getItem('asked')"
t kinds 'after: /pic.png' "$U/say?body=plain+%3Cb%3Etext&type=text/plain" --expect "plain text" "document.body.innerText.trim() === 'plain <b>text' || document.body.innerText" --js "location.href = '/pic.png'; 1" --wait 500 --expect "a picture" "document.querySelector('img').naturalWidth === 320" --js "location.href = '/say?body=hello&h.Content-Disposition=attachment%3B+filename%3D%22a.txt%22'; 1" --wait 500 --expect "a download leaves the page alone" "location.pathname === '/pic.png'" --js "location.href = 'http://127.0.0.1:1/'; 1" --wait 700 --expect "error page" "document.body.innerText.includes('Try Again')" --back --wait 400 --js "'after: ' + location.pathname"
t iframe-check '\[external\] https://example.com/checkpoint/captcha' "$U/say?type=text/html&body=%3Ciframe+id%3Dchk+width%3D320+height%3D160+src%3Dhttps%3A%2F%2Fexample.com%2Fcheckpoint%2Fcaptcha%3E%3C%2Fiframe%3E" --size 400x240 --wait 400 --click '#chk' --wait 100 --expect "reported" "document.querySelector('#chk').width === '320'"
t view 'ok selecting past the edge scrolls' $U/view.html --size 400x300 --verify --wait 200 --click '#player' --expect "full screen fills the window" "box('player') === '0,0,400,300' || box('player')" --click 390,10 --expect "nothing above it" "L.join() === 'player:true' || L.join()" --key Escape --expect "escape leaves" "L.join() === 'player:true,player:false' || L.join()" --expect "back in place" "box('wrap') === '70,35,100,50' || box('wrap')" --key Meta+ArrowDown --expect "to the end" "scrollY + innerHeight >= document.documentElement.scrollHeight - 1" --key Meta+ArrowUp --js "scrollTo(80, 0); 1" --expect "a script ends the glide" "scrollX === 80 && scrollY === 0 || [scrollX, scrollY]" --js "scrollTo(0, 0); 1" --drag 5,115,60,297 --expect "selecting past the edge scrolls" "q('list').scrollTop > 0 || scrollY > 0"
s() { print -r -- "String(getSelection()) === '$1' || String(getSelection())"; }
t select 'ok inner bar drags' $U/select.html --size 600x400 --verify --until "document.readyState === 'complete'" --wait 100 --drag 1,10,200,10 --expect drag "$(s 'Hello, world. This is a parag')" --drag 10,10,10,10,2 --expect "a word" "$(s Hello)" --drag 10,10,150,10,2 --expect "word by word" "$(s 'Hello, world. This is a')" --drag 10,10,10,10,3 --expect "a paragraph" "$(s 'Hello, world. This is a paragraph with a link inside')" --drag 1,10,80,50 --expect "only what is seen, with its line breaks" "$(s 'Hello, world. This is a paragraph with a link inside\n\nSecond line\nafter break')" --js "q('i').focus(); q('i').setSelectionRange(7, 7); 1" --key Shift+ArrowRight --key Shift+ArrowRight --key Shift+ArrowRight --key Shift+ArrowLeft --expect "shift and arrows" "q('i').selectionStart + '-' + q('i').selectionEnd === '7-9'" --expect "text area size" "q('t').offsetHeight === 60 || q('t').offsetHeight" --click '#t' --js "q('t').value = Array(12).fill('line').join('\n'); 1" --type x --expect "text area follows the caret" "q('t').scrollHeight === 240 && q('t').scrollTop === 180 || [q('t').scrollHeight, q('t').scrollTop]" --js "q('l').scrollTop = 50; scrollTo(0, 30); 1" --wait 400 --expect "scroll and scrollend" "['wscroll', 'lscroll', 'wscrollend', 'lscrollend'].every(x => E.includes(x)) || E" --js "scrollTo(0, 0); q('l').scrollTop = 0; 1" --move 100,170 --drag 196,150,196,180 --expect "inner bar drags" "q('l').scrollTop > 60 || q('l').scrollTop"
t style 'ok focus ring follows the keys' $U/style.html --size 400x300 --wait 480 --expect "colours and sizes blend" "(c => c[0] > 20 && c[0] < 235 && c[2] > 20 && parseFloat(g('k', 'max-width')) < 95)(g('k', 'background-color').match(/\\d+/g).map(Number)) || g('k', 'background-color')" --expect "values are not blank" "['zoom', 'cursor', 'border-radius', 'box-shadow', 'flex-grow', 'transform-origin'].map(p => g('a', p)).join('|') === '1|auto|0px|none|0|50px 30px'" --expect "rtl logical properties" "['marginRight', 'marginLeft', 'paddingRight', 'paddingLeft', 'borderTopRightRadius', 'borderTopLeftRadius', 'cssFloat'].map(p => g('rtl', p)).join('|') === '12px|0px|5px|15px|8px|0px|right' || ['marginRight', 'marginLeft', 'paddingRight', 'paddingLeft', 'borderTopRightRadius', 'borderTopLeftRadius', 'cssFloat'].map(p => g('rtl', p)).join('|')" --click '#x' --key ArrowDown --expect "focus ring follows the keys" "q('y').matches(':focus-visible')"
FACET_SLOW=1 t motion 'ok end' $U/motion.html --size 300x300 --verify --until "document.readyState === 'complete'" --wait 150 --js "for (const i of ['fade', 'move', 'wide', 'ink', 'plain', 'gone']) q(i).classList.add(i === 'fade' ? 'off' : 'on'); 1" --wait 120 --expect "part way" "+cs('fade', 'opacity') > .1 && +cs('fade', 'opacity') < .95 || cs('fade', 'opacity')" --wait 600 --expect "arrived" "[cs('fade', 'opacity'), cs('wide', 'width'), cs('kid', 'color')].join() === '0,150px,rgb(255, 255, 255)' || [cs('fade', 'opacity'), cs('wide', 'width'), cs('kid', 'color')]" --expect "events" "['transitionend:fade:opacity', 'transitionend:move:transform', 'transitionend:wide:width', 'animationend:in:once'].every(x => E.includes(x)) || E" --expect "no transition, no event" "!E.some(x => x.includes(':plain:'))" --expect end true

# Things that must cost nothing while they are out of sight or standing still.
t workers-modules 'modules: ok' $U/modworker.html --until "R.own?.length===2&&R.shared&&R.shared2&&R.blob&&R.bad&&R.missing&&R.classic" --js "'modules: ok'"
t promises 'promises: ok' $U/promise.html --until "R.page&&R.worker" --js "(b => b.length ? 'FAIL ' + b : 'promises: ok')(['page','worker'].flatMap(w => Object.entries(R[w]).filter(x => x[1] !== true).map(x => w + ' ' + x.join(' '))))"
t rest 'observers still report: ok' $U/rest.html --size 600x500 --until "window.done" --js "$R"
t gif '\[verify\] [1-9][0-9] frames' $U/gif.html --size 300x200 --verify --wait 1800 --js "'moving'"

# ---- Mockbook: a made-up signed-in site (tests/mock). Every step uses real mouse, wheel and key input; --verify also checks that no stale pixels are left behind.
# Each scenario gets its own server, so they cannot see each other's messages; the two encrypted-chat users share one.
MOCKS=(); for k in {1..8} 10; do python3 tests/mock/server.py $((PORT + k)) > $OUT/mock-server.$k 2>&1 & MOCKS+=($!); done; trap 'kill $SRV $MOCKS 2>/dev/null; rm -rf "$OUT"' EXIT; sleep 1; MK=0
who() { print -r -- "document.querySelector('button[value=$1]')"; }
m() { local n=$1 u=$2 to=$3 M; shift 3; [[ $n == sealed-ada ]] || MK=$((MK + 1)); M=http://127.0.0.1:$((PORT + MK)); t mock-$n 'ok end' "$M/login?next=$to" --size 1280x900 --profile $OUT/${n%%.*} --verify --until "$(who $u)" --click "button[value=$u]" --until "window.mock" --wait 100 "$@" --expect "no script errors" "mock.errors.length === 0 || mock.errors" --expect end true; }
fast=(); for k in {1..14}; do fast+=(--scroll 900 --wait 150); done
m feed ada / --expect "first posts" "mock.posts >= 5" "${fast[@]}" --expect "more posts load" "mock.posts >= 20" --expect "media far away is dropped" "[...document.querySelectorAll('.posts > .card')].filter(c => !c.childNodes.length).length > 3" --js "window.Y = Math.round(scrollY); 1" --click ".tabs a:nth-child(3)" --expect "chat opens" "document.querySelectorAll('.m').length > 5" --back --expect "position restored" "Math.abs(scrollY - Y) < 3 || [scrollY, Y]"
m post ada / --files $PWD/tests/fixtures/pic.png --expect loaded "mock.posts >= 5" --click "#compose" --expect placeholder "getComputedStyle(document.querySelector('.edit'), '::before').content.includes('on your mind')" --type "Hello from Facet" --key Enter --type "line two" --click ".row .plain" --expect "photo preview" "document.querySelector('.prev img').naturalWidth > 0" --click ".row .primary" --expect "post appears" "document.querySelector('.posts > .card .clamp').textContent === 'Hello from Facet\nline two' || document.querySelector('.posts > .card .clamp').textContent" --expect "uploaded photo shows" "document.querySelector('.posts > .card .photos img').naturalWidth > 0" --expect "dialog closed" "!document.querySelector('.dialog') && document.body.style.overflow === ''" --expect "notified" "mock.notes.length === 1 && document.title.startsWith('(3)')" --click "[aria-label=Notifications]" --expect "badge clears" "document.title === 'Mockbook'"
m react ada / --expect loaded "mock.posts >= 5" --js "document.querySelector('#p1 .acts').scrollIntoView({block: 'center'}); 1" --wait 200 --hover "#p1 [aria-label=Like]" --expect "picker opens" "document.querySelectorAll('.pick button').length === 4 || 0" --click "#p1 .pick [aria-label=Love]" --expect "reaction set" "document.querySelector('#p1 .acts button').textContent.includes('Love')" --click "#p1 .acts > button" --expect "comments open" "document.querySelectorAll('#p1 .c').length === 6" --js "document.querySelector('#p3').scrollIntoView(); scrollBy(0, -80); 1" --wait 200 --click "#p3 .photos button" --expect "photo opens" "document.querySelector('.light img').naturalWidth > 0" --key ArrowRight --expect "next photo" "document.querySelector('.light img').src.endsWith('/photo/31.png')" --key Escape --expect "viewer closes" "!document.querySelector('.light')"
m video ada / --expect loaded "mock.posts >= 5" --js "document.querySelector('#p2 .vid').scrollIntoView({block: 'center'}); 1" --expect "plays in view" "(v => !v.paused && v.currentTime > .3)(document.querySelector('#p2 video'))" --click "#p2 .vid button" --expect "sound on" "document.querySelector('#p2 video').muted === false" --js "window.V = document.querySelector('#p2 video'); scrollBy(0, 1200); 1" --expect "pauses away" "V.paused"
m chat ada /messages/t/cleo --expect history "document.querySelectorAll('.m').length >= 20" --expect "starts at the end" "(l => l.scrollHeight - l.scrollTop - l.clientHeight < 2)(document.querySelector('.log'))" --click ".send .edit" --type "hello cleo" --key Enter --expect "sent and cleared" "document.querySelector('.send .edit').innerText.trim() === ''" --expect "reply arrives" "[...document.querySelectorAll('.m')].at(-1).textContent === 'You said: hello cleo'" --expect seen "document.querySelector('.st').textContent === 'Seen'" --js "emit({t: 'drop'}); 1" --expect reconnects "mock.connects === 2" --type "after drop" --key Enter --expect "reply after reconnect" "[...document.querySelectorAll('.m')].at(-1).textContent === 'You said: after drop'" --js "window.T = document.querySelectorAll('.m')[3]; 1" --scroll -500 --wait 250 --scroll -500 --expect "older messages load" "document.querySelectorAll('.m').length >= 44" --expect "place is kept" "(r => r.top > -200 && r.top < 900 || r.top)(T.getBoundingClientRect())"
m reels ada /reel/ --expect "first plays" "mock.reel === 'r0' && document.querySelector('#r0 video').currentTime > .3" --scroll 200 --expect "swipe moves one" "mock.reel === 'r1' && !document.querySelector('#r1 video').paused && document.querySelector('#r0 video').paused" --expect "lands exactly" "(b => b.scrollTop % b.clientHeight === 0)(document.querySelector('.reels'))" --scroll 3000 --expect "hard swipe moves one" "mock.reel === 'r2'" --key ArrowDown --expect "arrow key" "mock.reel === 'r3'" --scroll -300 --expect "back up" "mock.reel === 'r2'" --expect "progress bar" "document.querySelector('#r2 .bar').getBoundingClientRect().width > 5"
m theme ada / --expect loaded "mock.posts >= 5" --click "[aria-label=Account]" --click "#theme" --expect dark "getComputedStyle(document.body).backgroundColor === 'rgb(24, 25, 27)'" --js "emit({t: 'poke'}); 1" --expect "alert arrives" "mock.notes.length === 1" --js "window.OLD = 1; location.reload(); 1" --until "!window.OLD && window.mock && mock.posts >= 5" --expect "dark after reload" "document.documentElement.dataset.theme === 'dark'" --click "[aria-label=Account]" --click "#logout" --expect "signed out" "location.pathname === '/login'" --js "history.back(); 1" --wait 400 --expect "stays signed out" "location.pathname === '/login'" --js "window.mock = {errors: []}; 1"
m sealed-ben ben "/messages/t/ada%3Fbot=1" --expect "message opened" "[...document.querySelectorAll('.m')].some(x => x.textContent === 'secret one')" --expect "second one too" "[...document.querySelectorAll('.m')].some(x => x.textContent === 'secret two')" --wait 2500
m sealed-ada ada /messages/t/ben --expect ready "!!document.querySelector('.send .edit')" --click ".send .edit" --type "secret one" --key Enter --expect "first echo" "[...document.querySelectorAll('.m')].at(-1).textContent === 'Echo: secret one'" --type "secret two" --key Enter --expect "second echo" "[...document.querySelectorAll('.m')].at(-1).textContent === 'Echo: secret two'" --js "fetch('/debug/seen').then(r => r.text()).then(x => window.SEEN = x); 1" --expect "server cannot read it" "SEEN.includes('ct') && !SEEN.includes('secret')" --js "window.OLD = 1; location.reload(); 1" --until "!window.OLD && window.mock" --expect "history kept on this Mac" "document.querySelectorAll('.m').length === 4 || document.querySelectorAll('.m').length"
# Capturing the window must not stop it from redrawing (macOS can keep the captured buffer).
( FACET_PROFILE=@temp/app2 FACET_ALLOW_LOCAL=1 FACET_URL=$U/bar.html FACET_SNAPSHOT=@temp/cap-end.png FACET_WAIT=6 FACET_STEPS="2 shot @temp/cap.png
2.2 js let n = 0; setInterval(() => { document.querySelector('header').style.background = n++ % 2 ? 'red' : 'blue' }, 30); 1
5 state" timeout 30 ${FACET_APP:-Facet.app}/Contents/MacOS/Facet > $OUT/cap.log 2>&1
  if [ $? -eq 0 ] && grep -qE 'frames ([4-9][0-9]|[0-9]{3,}),' $OUT/cap.log; then echo "pass  app-capture"; else echo app-capture >> $OUT/failed; echo "FAIL  app-capture"; tail -4 $OUT/cap.log; fi ) & PIDS+=($!)
# The real Mac app, in its own window with a throwaway profile, signed in to the mock.
( MA=http://127.0.0.1:$((PORT + 8)); FACET_PROFILE=@temp/app FACET_ALLOW_LOCAL=1 FACET_URL="$MA/login?next=/messages/t/cleo" FACET_SNAPSHOT=${APP_SHOT:-@temp/app.png} FACET_WAIT=10 FACET_JS="document.querySelector('button[value=ada]').click();'clicked'" FACET_STEPS="6.6 js window.kept = true; 'chat '+location.pathname
6.9 menu Home
7.75 js 'home '+location.pathname+' '+window.kept
8.1 menu Messages
9.25 js 'messages '+location.pathname+' '+window.kept" timeout 40 ${FACET_APP:-Facet.app}/Contents/MacOS/Facet > $OUT/app.log 2>&1; c=$?
  if [ $c -eq 0 ] && grep -q '^chat /messages/t/cleo' $OUT/app.log && grep -q '^home / true$' $OUT/app.log && grep -q '^messages /messages/ true$' $OUT/app.log && grep -q "title.*Mockbook" $OUT/app.log && ! grep -q "choose a test user" $OUT/app.log; then echo "pass  mac-app"; else echo mac-app >> $OUT/failed; echo "FAIL  mac-app (exit $c)"; tail -4 $OUT/app.log | cut -c1-300; fi ) & PIDS+=($!)
# A page that is busy two thirds of the time must not hold up scrolling, no distance may get lost, and a chat scrolls inside the page.
( FACET_PROFILE=@temp/roll FACET_ALLOW_LOCAL=1 FACET_URL=$U/busy.html FACET_SNAPSHOT=@temp/roll.png FACET_WAIT=10 FACET_STEPS="2 roll 10 360
5.6 roll -10 120
7.4 js 'at ' + scrollY
7.5 js const b = document.createElement('div'); b.id = 'box'; b.style.cssText = 'position:fixed;left:100px;top:100px;width:300px;height:300px;overflow:auto;background:#fff'; b.innerHTML = '<div style=height:9000px>list</div>'; document.body.append(b); 1
7.8 roll 10 60 900 600
8.35 roll 10 120 200 200
9.8 js 'list ' + document.getElementById('box').scrollTop + ' page ' + scrollY" timeout 40 ${FACET_APP:-Facet.app}/Contents/MacOS/Facet > $OUT/roll.log 2>&1
  if [ $? -eq 0 ] && [ $(grep -cE 'moved ([4-9][0-9]|1[0-9][0-9]) times' $OUT/roll.log) -ge 2 ] && grep -q '^at 2400' $OUT/roll.log && grep -q '^list 1200 page 3000' $OUT/roll.log && ! grep -q 'wrong guesses [1-9]' $OUT/roll.log; then echo "pass  app-smooth"; else echo app-smooth >> $OUT/failed; echo "FAIL  app-smooth"; tail -5 $OUT/roll.log; fi ) & PIDS+=($!)
( FACET_PROFILE=@temp/roll2 FACET_ALLOW_LOCAL=1 FACET_URL="$U/chat.html?busy" FACET_SNAPSHOT=@temp/roll2.png FACET_WAIT=6 FACET_STEPS="1.4 js globalThis.box = document.getElementById('log'); globalThis.was = box.scrollTop
1.5 roll -10 300
5 js 'by ' + Math.round(was - box.scrollTop)" timeout 40 ${FACET_APP:-Facet.app}/Contents/MacOS/Facet > $OUT/roll2.log 2>&1
  if [ $? -eq 0 ] && grep -qE 'moved ([4-9][0-9]|1[0-9][0-9]) times' $OUT/roll2.log && ! grep -q 'wrong guesses [1-9]' $OUT/roll2.log && grep -q '^by 3000' $OUT/roll2.log; then echo "pass  app-chat"; else echo app-chat >> $OUT/failed; echo "FAIL  app-chat"; tail -5 $OUT/roll2.log; fi ) & PIDS+=($!)
# Past the ends things give way and spring back; keys and wheel clicks scroll smoothly and land exactly.
( FACET_PROFILE=@temp/ends FACET_ALLOW_LOCAL=1 FACET_URL=$U/chat.html FACET_SNAPSHOT=@temp/ends.png FACET_WAIT=6 FACET_STEPS="1.5 pull -60
1.9 pull 400
2.1 at held
2.2 pull 0!
3.1 at released
3.2 click-wheel -240
4.0 at clicked
4.1 js 'end ' + (l => Math.round(l.scrollHeight - l.clientHeight - l.scrollTop))(document.getElementById('log'))" timeout 40 ${FACET_APP:-Facet.app}/Contents/MacOS/Facet > $OUT/ends.log 2>&1
  if [ $? -eq 0 ] && grep -qE '^at held: [0-9]+, off by [1-9][0-9]+$' $OUT/ends.log && grep -qE '^at released: [0-9]+, off by -?0$' $OUT/ends.log && grep -qE '^at clicked: [0-9]+, off by -?0$' $OUT/ends.log && grep -q '^end 240$' $OUT/ends.log; then echo "pass  app-ends"; else echo app-ends >> $OUT/failed; echo "FAIL  app-ends"; tail -8 $OUT/ends.log; fi ) & PIDS+=($!)
# Real key events through the window: a code typed into a small box, a correction, Return.
( FACET_PROFILE=@temp/keys FACET_ALLOW_LOCAL=1 FACET_URL=$U/bar.html FACET_SNAPSHOT=@temp/keys.png FACET_WAIT=5 FACET_KEYS="120,120,12<3456|" FACET_STEPS="0.8 js const i = document.createElement('input'); i.id = 'pin'; i.inputMode = 'numeric'; i.maxLength = 6; i.style.cssText = 'position:fixed;left:100px;top:100px;width:200px;height:40px'; i.onkeydown = e => { if (e.key === 'Enter') globalThis.went = i.value }; document.body.append(i); 1
4 js 'typed ' + document.getElementById('pin').value + ' ' + globalThis.went + ' ' + (document.activeElement.id)" timeout 40 ${FACET_APP:-Facet.app}/Contents/MacOS/Facet > $OUT/keys.log 2>&1
  if [ $? -eq 0 ] && grep -q '^typed 13456 13456 pin' $OUT/keys.log; then echo "pass  app-keys"; else echo app-keys >> $OUT/failed; echo "FAIL  app-keys"; tail -5 $OUT/keys.log; fi ) & PIDS+=($!)
# Addresses that only look like Facebook must not open in the app; find in page; a covered window rests but still updates its badge.
app() { local n=$1 url=$2 secs=$3; shift 3; FACET_PROFILE=@temp/$n FACET_ALLOW_LOCAL=1 FACET_URL=$url FACET_SNAPSHOT=@temp/$n.png FACET_WAIT=$secs timeout 40 env "$@" ${FACET_APP:-Facet.app}/Contents/MacOS/Facet > $OUT/$n.log 2>&1; }
( app app-session $U/session.html 5 FACET_PROFILE=@temp FACET_STEPS="1.3 js 'stored '+save()
2.2 js 'permission '+window.permission
2.7 reset-test-profile
4.3 js 'cleared '+(window.clean && !window.previousDocument)"
  if [ $? -eq 0 ] && grep -q '^stored true$' $OUT/app-session.log && grep -q '^permission denied$' $OUT/app-session.log && grep -q '^cleared true$' $OUT/app-session.log; then
    echo "pass  app-session"
  else echo app-session >> $OUT/failed; echo "FAIL  app-session"; tail -8 $OUT/app-session.log; fi ) & PIDS+=($!)
( app app-address $U/select.html 5 FACET_STEPS="1 home https://www.facebook.com/x
1.05 home https://m.facebook.com/
1.1 home https://www.facebook.com:x@evil.example/
1.15 home https://www.facebook.com:443\\@evil.example/
1.2 home https://www.facebook.com.evil.example/
1.25 home https://evilfacebook.com/
1.3 home http://www.facebook.com:8080/
1.4 address /reel/456
1.45 address messenger.com/t/123
1.5 address https://facebook.com.example.org/
1.55 address http://facebook.com/
1.6 address https://facebook.com@outside.example/
1.65 place https://www.messenger.com/
1.7 place https://www.facebook.com/reels/123
1.75 place https://www.facebook.com/reelmaker
1.8 preview https://l.facebook.com/l.php?u=https%3A%2F%2Fexample.org%2Fpost%3Fid%3D123
2 find paragraph
2.5 menu Open Facebook Link…
3.15 edit-address https://example.org/
3.55 edit-address /reel/123
4 close-control"
  if [ $? -eq 0 ] && [ "$(grep -c '^home .*: yes' $OUT/app-address.log) $(grep -c '^home .*: no' $OUT/app-address.log)" = "2 5" ] &&
    [[ $(grep -c '^address rejected$' $OUT/app-address.log) = 3 ]] &&
    grep -q '^address https://www.facebook.com/reel/456$' $OUT/app-address.log &&
    grep -q '^address https://messenger.com/t/123$' $OUT/app-address.log &&
    [[ $(grep '^place ' $OUT/app-address.log | cut -d' ' -f2 | paste -sd, -) = '2,1,-1' ]] &&
    grep -q '^preview l.facebook.com → example.org$' $OUT/app-address.log &&
    grep -q '^link editor disabled$' $OUT/app-address.log && grep -q '^link editor ready$' $OUT/app-address.log &&
    grep -q '^find paragraph: 1 of 1' $OUT/app-address.log; then echo "pass  app-address"; else echo app-address >> $OUT/failed; echo "FAIL  app-address"; grep -E '^(home|address|place|preview|find)' $OUT/app-address.log; fi ) & PIDS+=($!)
( app app-covered "http://127.0.0.1:$((PORT + 10))/login?next=/" 8 FACET_COVERED=1 FACET_JS="document.querySelector('button[value=ada]').click();'clicked'" FACET_STEPS="5 js emit({t:'poke'}); 1
7 state"
  if [ $? -eq 0 ] && grep -qE 'window covered, (in)?active, frames 0,' $OUT/app-covered.log && grep -q '^badge 3 title Mockbook' $OUT/app-covered.log; then echo "pass  app-covered"; else echo app-covered >> $OUT/failed; echo "FAIL  app-covered"; tail -5 $OUT/app-covered.log; fi ) & PIDS+=($!)
if [ "$1" = --live ]; then
  t live-login 'login: ok' https://www.facebook.com/login/ --wait 8000 --js "document.querySelector('input[type=password]') ? 'login: ok' : 'FAIL'"
  t live-page 'page: ok' https://www.facebook.com/facebook --wait 11000 --js "document.querySelector('h1') && document.querySelectorAll('[role=tab],a[href*=about]').length ? 'page: ok' : 'FAIL'"
  t live-video 'video: ok' https://www.facebook.com/facebook/videos --size 1280x1000 --wait 13000 --js "(v => v && v.currentTime > 1 ? 'video: ok' : 'FAIL ' + (v && v.currentTime))(document.querySelector('video'))"
fi
wait $PIDS
# Stage Manager can hide other test windows while they are editing. Keep this one frontmost.
# Exercise the AppKit field editor at minimum width with display preferences enabled.
( app app-controls $U/native-controls.html 6.8 FACET_SIZE=560x410 FACET_REDUCE_MOTION=1 FACET_REDUCE_TRANSPARENCY=1 FACET_INCREASE_CONTRAST=1 FACET_STEPS="1 accessibility
1.3 js 'preferences '+['(prefers-reduced-motion: reduce)','(prefers-reduced-transparency: reduce)','(prefers-contrast: more)'].every(q=>matchMedia(q).matches)
1.6 find Frame
1.95 menu Find Next
2.2 control
2.5 close-control
2.65 js 'cleared '+getSelection().isCollapsed
2.8 menu Zoom In
3.3 control
3.6 reset-zoom
4.2 control
4.4 menu Open Facebook Link…
4.6 edit-address /reel/123
4.8 toolbar hide
5.3 control
5.45 toolbar show
6.0 control
6.2 close-control"
  code=$?; log=$OUT/app-controls.log
  if [ $code -eq 0 ] && grep -q '^roles button 1 link 1 secure 1 hidden 0$' "$log" &&
    grep -q '^preferences true$' "$log" && grep -q '^cleared true$' "$log" &&
    grep -q '^control find inline focused 1 zoom 100 history 00 2 of 2' "$log" &&
    grep -q '^control page inline focused 1 zoom 110 history 00' "$log" &&
    grep -q '^control page inline focused 1 zoom 100 history 00' "$log" &&
    grep -q '^control address floating focused 1 zoom 100 history 00 ready' "$log" &&
    grep -q '^control address inline focused 1 zoom 100 history 00 ready' "$log"; then echo "pass  app-controls"
  else echo app-controls >> $OUT/failed; echo "FAIL  app-controls"; tail -19 "$log"; fi )
python3 -c '
import glob, os, stat, sys
p = sys.argv[1]
kf = os.path.join(p, "keystore.key")
assert os.path.isfile(kf), "missing keystore.key"
assert stat.S_IMODE(os.stat(kf).st_mode) == 0o600, oct(os.stat(kf).st_mode)
sentinel = bytes(range(1, 33))
found_hdr = False
for f in glob.glob(os.path.join(p, "*.sqlite*")):
    d = open(f, "rb").read()
    assert sentinel not in d, f"raw key leaked in {f}"
    if b"FKF1" in d: found_hdr = True
assert found_hdr, "missing FKF1 wrapped key header in sqlite"
print("pass  keystore-wrap")
' "$OUT/p" || echo keystore-wrap >> $OUT/failed
python3 tests/px.py $OUT/sites.png 10,20=ff0000 30,20=ffffff 70,10=0000ff 70,30=ffffff 120,20=ff8080 170,20=008000 220,20=ff0000 270,20=008000 375,10=0000ff 180,185=008000 195,185=ffffff 198,185=0000ff || echo pixels >> $OUT/failed
if grep -q . $OUT/failed 2>/dev/null; then echo "some checks failed"; exit 1; fi; echo "all checks passed"
