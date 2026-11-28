#!/usr/bin/env bash
# Smoke test of a deployed portal (Phase 8). Read-only unless SMOKE_WRITE=1.
#
#   ops/deploy/smoke.sh https://portal.example.com
#
# Environment:
#   SMOKE_HTTP_URL       plain-http URL of the same site: must answer a redirect to https (checked when set)
#   SMOKE_EMAIL / SMOKE_PASSWORD   a CUSTOMER account: adds login, catalog, orders, quotes, invoices and the first invoice PDF
#   SMOKE_WRITE=1        also creates one quote request (and, with SMOKE_ORDER=1, one order) as that customer: use staging only
#   SMOKE_CACERT=file    trust this CA/self-signed certificate (the local rig); SMOKE_INSECURE=1 skips verification entirely (avoid)
#   SMOKE_EXPECT_HSTS=1  HSTS must be present (set once the HSTS ramp is on); otherwise it is checked only when present
#   SMOKE_REQUIRE_PDF=1  fail (instead of skip) when the smoke customer has no invoice to download
# Exit 0 = every check passed. Nothing secret is printed: the password only goes to the login request.
set -uo pipefail

base="${1:?usage: smoke.sh <base-url>}"; base="${base%/}"
curlopt=(-sS --max-time 30); [ "${SMOKE_INSECURE:-0}" = "1" ] && curlopt+=(-k); [ -z "${SMOKE_CACERT:-}" ] || curlopt+=(--cacert "$SMOKE_CACERT")
jar="$(mktemp)"; body="$(mktemp)"; hdr="$(mktemp)"
trap 'rm -f "$jar" "$body" "$hdr" "${csrfhdr:-}" "${login:-}"' EXIT
fail=0
pass() { echo "  ok    $1"; }
bad()  { echo "  FAIL  $1"; fail=1; }
check() { local name="$1"; shift; if "$@"; then pass "$name"; else bad "$name"; fi; }

# req <method> <path> [curl args...] -> sets $code; body in $body, headers in $hdr
req() { local m="$1" p="$2"; shift 2; code="$(curl "${curlopt[@]}" -X "$m" -b "$jar" -c "$jar" -o "$body" -D "$hdr" -w '%{http_code}' -H 'Accept: application/json' -H "Origin: $base" -H "Referer: $base/" "$@" "$base$p" 2>/dev/null)"; }
header() { grep -i "^$1:" "$hdr" | tail -1 | tr -d '\r' | cut -d: -f2- | sed 's/^ *//'; }
xsrf() { awk '$6=="XSRF-TOKEN"{print $7}' "$jar" | tail -1 | sed 's/%3D/=/g; s/%2B/+/g; s/%2F/\//g'; }
jsonget() { python3 -c "import sys,json; d=json.load(open(sys.argv[1])); print(eval('d'+sys.argv[2]))" "$body" "$1" 2>/dev/null || python -c "import sys,json; d=json.load(open(sys.argv[1])); print(eval('d'+sys.argv[2]))" "$body" "$1" 2>/dev/null; }

echo "== public: $base"
if [ -n "${SMOKE_HTTP_URL:-}" ]; then
  c="$(curl "${curlopt[@]}" -o /dev/null -D "$hdr" -w '%{http_code}' "${SMOKE_HTTP_URL%/}/" 2>/dev/null)"
  check "http redirects to https ($c)" test "$c" = "301" -o "$c" = "308" && check "redirect target is https" grep -qi '^location: https://' "$hdr"
fi
req GET /api/v1/health/ready;      check "health/ready is 200 (database, migrations, cache, storage)" test "$code" = 200
req GET /api/v1/health;            check "health is 200" test "$code" = 200
req GET /;                         check "SPA entry is 200" test "$code" = 200
check "SPA sends a Content-Security-Policy" test -n "$(header content-security-policy)"
check "SPA sends nosniff" test "$(header x-content-type-options)" = "nosniff"
req GET /login;                    check "client route /login serves the SPA (200)" test "$code" = 200
req GET /api/v1/me;                check "API without a session is 401, not data" test "$code" = 401
check "API errors carry a request id" test -n "$(header x-request-id)"
check "API sends nosniff + referrer policy" test "$(header x-content-type-options)" = "nosniff" -a -n "$(header referrer-policy)"
case "$base" in https://*)
  hsts="$(header strict-transport-security)"
  if [ "${SMOKE_EXPECT_HSTS:-0}" = "1" ]; then check "HSTS is sent over https" test -n "$hsts"; else echo "  skip  HSTS (set SMOKE_EXPECT_HSTS=1 once the ramp is on)"; fi ;;
esac
req GET /; check "SPA entry is never cached (no-cache)" bash -c 'grep -i "^cache-control:" "$0" | grep -qi "no-cache"' "$hdr"
check "SPA denies framing" test -n "$(header x-frame-options)"
check "no X-Powered-By header" test -z "$(header x-powered-by)"
check "Server header carries no version" bash -c '! grep -i "^server:" "$0" | grep -Eq "[0-9]+\.[0-9]+"' "$hdr"
req GET /api/v1/definitely-not-a-route; check "unknown API route is 404" test "$code" = 404
check "404 leaks no stack trace" bash -c '! grep -Eqi "stack|vendor/|laravel/framework|\.php" "$0"' "$body"
h="$(curl "${curlopt[@]}" -o /dev/null -w '%{http_code}' -H "Host: not-this-site.invalid" "$base/api/v1/health" 2>/dev/null || true)"
check "a foreign Host header never reaches the app (got ${h:-no response})" bash -c 'test "$0" != 200 -a "$0" != 401' "${h:-000}"
big="$(mktemp)"; head -c 13000000 /dev/zero > "$big"
req POST /api/v1/auth/login -H "Content-Type: application/octet-stream" --data-binary "@$big"; rm -f "$big"
check "a 13 MB body is refused with 413 (JSON), never accepted" bash -c 'test "$1" = 413 && grep -q "\"message\"" "$0"' "$body" "$code"
req GET /.env;                     check "/.env is not served as a file" bash -c '! grep -q "APP_KEY" "$0"' "$body"
req GET /.git/config;              check "/.git is not served" bash -c '! grep -q "\[core\]" "$0"' "$body"
req POST /api/v1/auth/login -H 'Content-Type: application/json' --data '{"email":"x","password":"y"}'
check "login without a CSRF token is refused (419/422), never 500" test "$code" = 419 -o "$code" = 422 -o "$code" = 401

if [ -n "${SMOKE_EMAIL:-}" ] && [ -n "${SMOKE_PASSWORD:-}" ]; then
  echo "== signed in as the smoke customer"
  req GET /sanctum/csrf-cookie;    check "csrf cookie is issued (204)" test "$code" = 204
  csrfhdr="$(mktemp)"; cp "$hdr" "$csrfhdr"
  tok="$(xsrf)"
  # The password is sent through stdin-like JSON file, never on the command line (process list).
  login="$(mktemp)"; ( umask 077; python3 -c 'import json,os,sys; sys.stdout.write(json.dumps({"email": os.environ["SMOKE_EMAIL"], "password": os.environ["SMOKE_PASSWORD"]}))' > "$login" )
  req POST /api/v1/auth/login -H 'Content-Type: application/json' -H "X-XSRF-TOKEN: $tok" --data "@$login"; rm -f "$login"
  check "login works (200/204)" test "$code" = 200 -o "$code" = 204
  case "$base" in https://*) check "XSRF cookie is Secure (set by /sanctum/csrf-cookie)" bash -c 'grep -i "^set-cookie: XSRF-TOKEN" "$0" | grep -qi "secure"' "$csrfhdr" ;; esac
  case "$base" in https://*) check "session cookie is Secure + HttpOnly + __Host- prefixed" bash -c 'grep -i "^set-cookie: __Host-" "$0" | grep -qi "secure" && grep -i "^set-cookie: __Host-" "$0" | grep -qi "httponly"' "$hdr" ;; esac
  req GET /api/v1/me;              check "/me is 200 for a customer" test "$code" = 200
  req GET '/api/v1/products?per_page=5'; check "catalog search is 200" test "$code" = 200
  pid="$(jsonget "['data'][0]['id']")"
  req GET /api/v1/orders;          check "order history is 200" test "$code" = 200
  req GET /api/v1/quotes;          check "quotes list is 200" test "$code" = 200
  req GET /api/v1/invoices;        check "invoices list is 200" test "$code" = 200
  inv="$(jsonget "['data'][0]['id']")"
  if [ -n "$inv" ]; then
    req GET "/api/v1/invoices/$inv/pdf"
    check "invoice PDF downloads (200, application/pdf)" bash -c 'test "$1" = 200 && head -c 4 "$0" | grep -q "%PDF"' "$body" "$code"
  else
    if [ "${SMOKE_REQUIRE_PDF:-0}" = "1" ]; then bad "invoice PDF (this customer has no invoice, SMOKE_REQUIRE_PDF=1)"; else echo "  skip  invoice PDF (this customer has no invoice yet)"; fi
  fi
  if [ "${SMOKE_WRITE:-0}" = "1" ]; then
    echo "== writes (SMOKE_WRITE=1)"
    tok="$(xsrf)"
    req POST /api/v1/quotes -H 'Content-Type: application/json' -H "X-XSRF-TOKEN: $tok" --data '{"customer_note":"SMOKE TEST - safe to delete","lines":[{"description":"Smoke test part","quantity":1}]}'
    check "quote request is created (201)" test "$code" = 201
    if [ "${SMOKE_ORDER:-0}" = "1" ] && [ -n "$pid" ]; then
      req POST /api/v1/cart/items -H 'Content-Type: application/json' -H "X-XSRF-TOKEN: $tok" --data "{\"product_id\":$pid,\"quantity\":1}"
      check "cart add (200/201)" test "$code" = 200 -o "$code" = 201
      req POST /api/v1/orders -H 'Content-Type: application/json' -H "X-XSRF-TOKEN: $tok" --data '{}'
      check "order is placed (201)" test "$code" = 201
    fi
  fi
  tok="$(xsrf)"; req POST /api/v1/auth/logout -H "X-XSRF-TOKEN: $tok"; check "logout (200/204)" test "$code" = 200 -o "$code" = 204
else
  echo "== signed-in checks skipped (set SMOKE_EMAIL and SMOKE_PASSWORD of a customer account)"
fi

[ "$fail" = "0" ] && echo "SMOKE OK" || { echo "SMOKE FAILED"; exit 1; }
