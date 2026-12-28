#!/usr/bin/env bash
# web tests — the search/fetch feat. Network is `env curl`, so a stub `curl`
# first on PATH makes every case hermetic (no socket is opened) and lets the
# stub log its argv, which is how the query encoding and the backend template
# are checked. What is pinned is the observable contract of each verb: fetch
# strips tags / decodes entities / honours ZISH_WEB_MAX and its truncation
# notice / treats a non-zero curl exit as a failure (exit 1, no stdout) rather
# than an empty page; search queries documented Wikimedia REST API by default
# (and supports -l <lang>, ZISH_WEB_SEARCH JSON/HTML, empty-result exit 1);
# usage errors exit 2; and a dead stdout reader kills the process with SIGPIPE (141).
set -u
cd "$(dirname "$0")/.."

T=$(mktemp -d /tmp/web-test-XXXXXX)
trap 'rm -rf "$T"' EXIT
mkdir -p "$T/home" "$T/stub"

FEAT_BIN=${FEAT_BIN:-$(cd "$(dirname "$0")/.." && pwd)/zig-out/share/zish/feats/standard}
cp "$FEAT_BIN/web/bin/web" "$T/web" || { echo "FAIL: $FEAT_BIN/web not built — run: zig build -Dfeats=all"; exit 1; }

pass=0; fail=0
ok()  { pass=$((pass+1)); printf '  \033[32mPASS\033[0m %s\n' "$1"; }
bad() { fail=$((fail+1)); printf '  \033[31mFAIL\033[0m %s\n' "$1"; }

STUB_LOG="$T/curl.log"; : > "$STUB_LOG"; export STUB_LOG
gone() { : > "$STUB_LOG"; }

cat > "$T/stub/curl" <<'SH'
#!/bin/sh
printf '%s\n' "$*" >> "${STUB_LOG:?}"
for a in "$@"; do url="$a"; done
case "$url" in
  *big*)          yes 'lorem ipsum dolor sit amet consectetur adipiscing elit' | head -c 131072 ;;
  *fail*)         printf '<html><body><h1>Partial</h1><p>cut off mid' ; exit 7 ;;
  *searx*)        printf '{"results":[{"title":"SearX Hit","url":"https://example.org/s","content":"From <b>SearX</b>"}]}\n' ;;
  *api.wikimedia.org*|*api.duckduckgo.com*) cat "${STUB_BODY:?}" ;;
  *)              printf '<html><body><h1>Title</h1><p>Hello &amp; goodbye &mdash; ok</p><script>var x=1;</script></body></html>\n' ;;
esac
exit 0
SH
chmod +x "$T/stub/curl"

cat > "$T/wiki.json" <<'JSON'
{"pages":[
  {"id":1,"key":"Example_Title","title":"Example Title","description":"Demo page","excerpt":"A <span class=\"searchmatch\">snippet</span> about it."},
  {"id":2,"key":"Other_Co","title":"Other & Co","description":"","excerpt":"Another snippet."}
]}
JSON
STUB_BODY="$T/wiki.json"; export STUB_BODY

W() { PATH="$T/stub:/usr/bin:/bin" HOME="$T/home" "$T/web" "$@"; }

PAGE_TEXT=$(printf 'Title\nHello & goodbye — ok')

echo "== usage (exit 2, nothing fetched) =="
o=$(W 2>&1); rc=$?
[ "$rc" -eq 2 ] && ok "no verb -> exit 2" || bad "no verb exit $rc"
case "$o" in *"usage: web search <query> | web fetch <url>"*) ok "no verb prints the usage line" ;; *) bad "no usage: $o" ;; esac
gone
o=$(W --help 2>&1); rc=$?
[ "$rc" -eq 0 ] && ok "--help -> exit 0" || bad "--help exit $rc"
W fetch >/dev/null 2>&1; rc=$?
[ "$rc" -eq 2 ] && ok "fetch without a URL -> exit 2" || bad "fetch without URL exit $rc"
W search >/dev/null 2>&1; rc=$?
[ "$rc" -eq 2 ] && ok "search without a query -> exit 2" || bad "search without query exit $rc"
[ ! -s "$STUB_LOG" ] && ok "usage errors fetch nothing" || bad "usage error still ran curl: $(cat "$STUB_LOG")"

echo "== fetch: readable text, not markup =="
o=$(W fetch http://stub/page); rc=$?
[ "$rc" -eq 0 ] && ok "fetch exits 0" || bad "fetch exit $rc"
[ "$o" = "$PAGE_TEXT" ] && ok "tags stripped, <script> dropped, entities decoded" || bad "fetch text: <$o>"
o=$(W get http://stub/page)
[ "$o" = "$PAGE_TEXT" ] && ok "'web get' is the same fetcher" || bad "get: <$o>"

echo "== fetch: ZISH_WEB_MAX bounds the output =="
o=$(ZISH_WEB_MAX=10 W fetch http://stub/page); rc=$?
[ "$rc" -eq 0 ] && ok "bounded fetch still exits 0" || bad "bounded fetch exit $rc"
case "$o" in *"[truncated"*) ok "over the bound -> truncation notice" ;; *) bad "no notice: <$o>" ;; esac
case "$o" in *goodbye*) bad "text past the bound leaked: <$o>" ;; *) ok "nothing past the bound is emitted" ;; esac

echo "== fetch: a non-zero curl is a failure, not an empty page =="
gone
o=$(W fetch http://stub/fail 2>"$T/fail.err"); rc=$?
[ "$rc" -eq 1 ] && ok "curl exits non-zero -> fetch exits 1" || bad "failed fetch exit $rc: <$o>"
[ -z "$o" ] && ok "failed fetch emits nothing on stdout (partial body dropped)" \
    || bad "failed fetch printed a partial page: <$o>"
case "$(cat "$T/fail.err")" in
    *"fetch failed"*) ok "failed fetch says why on stderr" ;;
    *) bad "no failure diagnostic: <$(cat "$T/fail.err")>" ;;
esac

echo "== search: Wikimedia REST API parsed (default backend) =="
gone
o=$(W search zish shell); rc=$?
[ "$rc" -eq 0 ] && ok "search exits 0" || bad "search exit $rc: $o"
case "$o" in *"1. Example Title"*) ok "title parsed" ;; *) bad "no first title: <$o>" ;; esac
case "$o" in *"https://en.wikipedia.org/wiki/Example_Title"*) ok "wikimedia URL built from key" ;; *) bad "bad url: <$o>" ;; esac
case "$o" in *"Demo page — A snippet about it."*) ok "description + html-stripped excerpt parsed" ;; *) bad "no snippet: <$o>" ;; esac
case "$o" in *"2. Other & Co"*) ok "second result numbered" ;; *) bad "no second result: <$o>" ;; esac
grep -q 'api.wikimedia.org/core/v1/wikipedia/en/search/page?q=zish%20shell' "$STUB_LOG" \
    && ok "multi-word query percent-encoded into Wikimedia search URL" \
    || bad "search URL: $(cat "$STUB_LOG")"

gone
W search -l fi risto ryti >/dev/null 2>&1
grep -q 'api.wikimedia.org/core/v1/wikipedia/fi/search/page?q=risto%20ryti' "$STUB_LOG" \
    && ok "-l fi selects Finnish Wikipedia" \
    || bad "-l fi URL: $(cat "$STUB_LOG")"

gone
W s hi >/dev/null 2>&1
grep -q 'api.wikimedia.org/core/v1/wikipedia/en/search/page?q=hi' "$STUB_LOG" && ok "'s' is an alias for search" || bad "s alias: $(cat "$STUB_LOG")"

gone
o=$(W zish 2>&1 | head -1)
case "$o" in *"Example Title"*) ok "bare 'web <query>' searches (verb is the query)" ;; *) bad "bare search: <$o>" ;; esac

echo "== search: custom backend template, SearXNG JSON, and empty results =="
gone
o=$(ZISH_WEB_SEARCH='http://stub/search?q={q}&format=json' W search 'a/b c' 2>&1); rc=$?
[ "$rc" -eq 0 ] && ok "custom backend exits 0" || bad "custom backend exit $rc: $o"
grep -q 'http://stub/search?q=a%2Fb%20c&format=json' "$STUB_LOG" \
    && ok "template filled with the percent-encoded query" \
    || bad "backend URL: $(cat "$STUB_LOG")"

o=$(ZISH_WEB_SEARCH='http://stub/searx?q={q}&format=json' W search 'test' 2>&1); rc=$?
[ "$rc" -eq 0 ] && ok "SearXNG JSON backend exits 0" || bad "SearXNG exit $rc: $o"
case "$o" in *"1. SearX Hit"*) ok "SearXNG JSON title formatted" ;; *) bad "SearXNG output: <$o>" ;; esac
case "$o" in *"https://example.org/s"*) ok "SearXNG JSON URL formatted" ;; *) bad "SearXNG url: <$o>" ;; esac

printf '{"pages":[]}\n' > "$T/none.json"
o=$(STUB_BODY="$T/none.json" W search zish 2>&1); rc=$?
[ "$rc" -eq 1 ] && ok "no parseable results -> exit 1" || bad "no-results exit $rc: $o"
case "$o" in *"no results parsed"*) ok "no-results says why on stderr" ;; *) bad "diagnostic missing: <$o>" ;; esac

echo "== SIGPIPE: a closed stdout kills web (141), not a quiet 0 =="
ZISH_WEB_MAX=1000000 W fetch http://stub/big 2>/dev/null | head -c1 >/dev/null
rc=${PIPESTATUS[0]}
[ "$rc" -eq 141 ] && ok "web fetch, stdout reader gone -> exit 141 (SIGPIPE)" \
    || bad "web fetch over a closed stdout -> exit $rc (want 141)"

echo
total=$((pass+fail))
if [ "$fail" -eq 0 ]; then
    printf '\033[32mALL GREEN\033[0m — %d passed\n' "$pass"; exit 0
fi
printf '\033[31mRED\033[0m — %d/%d failed\n' "$fail" "$total"; exit 1
