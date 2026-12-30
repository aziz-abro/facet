#!/bin/zsh
# Opens the made-up signed-in site in Facet with a throwaway profile. No account needed; quit Facet to stop.
cd "${0:a:h}/.." || exit 1
D=$(mktemp -d); python3 tests/mock/server.py 0 > $D/port 2>/dev/null & P=$!; trap 'kill $P 2>/dev/null; rm -rf "$D"' EXIT
for i in {1..50}; do [ -s $D/port ] && break; sleep 0.1; done
FACET_PROFILE=@temp/try-mock FACET_ALLOW_LOCAL=1 FACET_URL=http://127.0.0.1:$(<$D/port)/ Facet.app/Contents/MacOS/Facet
