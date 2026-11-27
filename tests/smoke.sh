#!/bin/sh
# smoke.sh — exercises gauge.sh's --help and every `unknown` branch that can be
# reached without touching your real login: each case runs in a sandbox with a
# fresh $HOME and $TMPDIR (cold cache) and, where needed, fake credentials or
# command shims, so your stored token is never read, sent, or refreshed.
#
#   tests/smoke.sh          sandboxed branches only (case 4 needs network)
#   tests/smoke.sh --live   additionally one real reading with your login
#                           (may spend ~6 Haiku tokens if your stored token
#                           happens to be expired — the documented self-heal)
#
# Not covered, by design: "jq/curl not installed" — a trivial guard, and a
# PATH without jq breaks the test harness itself.
#
# Cases 5–11 run against a `curl` shim that serves recorded response shapes
# and HTTP codes: they test parsing, error mapping and caching, not the
# endpoint itself.
set -u

GAUGE="$(cd "$(dirname "$0")/../skills/budget-gauge" && pwd)/gauge.sh"
FAILS=0

check() { # $1 name, $2 expected status, $3 required reason substring, $4 output
    status=$(printf '%s' "$4" | jq -r '.status // empty' 2>/dev/null)
    reason=$(printf '%s' "$4" | jq -r '.reason // empty' 2>/dev/null)
    if [ "$status" = "$2" ] && { [ -z "$3" ] || printf '%s' "$reason" | grep -q "$3"; }; then
        printf 'PASS  %s\n' "$1"
    else
        printf 'FAIL  %s\n      got: %s\n' "$1" "$4"
        FAILS=$((FAILS + 1))
    fi
}

sandbox() { # fresh HOME + TMPDIR + shim dir; nothing of the real login leaks in
    SB=$(mktemp -d)
    mkdir -p "$SB/home/.claude" "$SB/tmp" "$SB/bin"
}

fake_creds() { # $1 = expiresAt in epoch milliseconds
    printf '{"claudeAiOauth":{"accessToken":"sk-ant-fake-smoke-test","expiresAt":%s}}' "$1" \
        > "$SB/home/.claude/.credentials.json"
}

# --help prints the contract and exits 0
if "$GAUGE" --help | grep -q '"status":"unknown"'; then
    printf 'PASS  --help\n'
else
    printf 'FAIL  --help\n'; FAILS=$((FAILS + 1))
fi

# an unrecognized argument is a human error → non-zero exit, nothing on stdout
if "$GAUGE" --bogus >/dev/null 2>&1; then
    printf 'FAIL  bad argument should exit non-zero\n'; FAILS=$((FAILS + 1))
else
    printf 'PASS  bad argument rejected\n'
fi

# 1. no login: empty HOME, and a failing `security` shim so the macOS keychain
#    is never consulted
sandbox
printf '#!/bin/sh\nexit 1\n' > "$SB/bin/security"; chmod +x "$SB/bin/security"
out=$(HOME="$SB/home" TMPDIR="$SB/tmp" PATH="$SB/bin:$PATH" "$GAUGE")
check "no login → unknown" unknown "no Claude Code OAuth token" "$out"

# 2. expired token, refresh fails: expired fake creds + a `claude` shim that
#    fails, so the self-heal path runs (against the shim) and comes up empty
sandbox
fake_creds 1
printf '#!/bin/sh\nexit 1\n' > "$SB/bin/claude"; chmod +x "$SB/bin/claude"
out=$(HOME="$SB/home" TMPDIR="$SB/tmp" PATH="$SB/bin:$PATH" "$GAUGE")
check "expired + failed refresh → unknown" unknown "expired and auto-refresh failed" "$out"

# 3. endpoint unreachable: unexpired fake creds, curl forced through a dead
#    proxy — the TLS handshake never completes, so not even the fake token
#    leaves this machine
sandbox
fake_creds "$(( ($(date +%s) + 3600) * 1000 ))"
out=$(HOME="$SB/home" TMPDIR="$SB/tmp" \
      https_proxy=http://127.0.0.1:9 HTTPS_PROXY=http://127.0.0.1:9 "$GAUGE")
check "unreachable endpoint → unknown" unknown "endpoint unreachable" "$out"

# 4. endpoint rejects the token: same unexpired fake creds against the real
#    endpoint (needs network; sends only the obviously-fake token)
sandbox
fake_creds "$(( ($(date +%s) + 3600) * 1000 ))"
out=$(HOME="$SB/home" TMPDIR="$SB/tmp" "$GAUGE")
check "rejected token → unknown" unknown "rejected the stored OAuth token" "$out"

# 5–11. a curl shim: discards the config on stdin (the fake token), counts
#       its calls, waits $DELAY s, prints a canned body plus the HTTP code the
#       way `-w '\n%{http_code}'` would. No network, fake creds only.
shim() { # $1 body, $2 HTTP code (default 200), $3 delay in s (default 0)
    sandbox
    fake_creds "$(( ($(date +%s) + 3600) * 1000 ))"
    printf '%s' "$1" > "$SB/body"
    cat > "$SB/bin/curl" <<EOF
#!/bin/sh
cat >/dev/null
echo call >> "$SB/calls"
sleep ${3:-0}
cat "$SB/body"; printf '\n%s' "${2:-200}"
EOF
    chmod +x "$SB/bin/curl"
}
run() { HOME="$SB/home" TMPDIR="$SB/tmp" PATH="$SB/bin:$PATH" "$GAUGE"; }
calls() { wc -l < "$SB/calls" 2>/dev/null | tr -d ' ' || echo 0; }
serve() { shim "$@"; run; }
expect() { # $1 name, $2 jq predicate over the output, $3 output
    if printf '%s' "$3" | jq -e "$2" >/dev/null 2>&1; then
        printf 'PASS  %s\n' "$1"
    else
        printf 'FAIL  %s\n      got: %s\n' "$1" "$3"; FAILS=$((FAILS + 1))
    fi
}

# 5. Pro/Max shape: both windows present
out=$(serve '{"five_hour":{"utilization":11.0,"resets_at":"2026-07-15T22:49:59+00:00"},
  "seven_day":{"utilization":56.0,"resets_at":"2026-07-19T05:59:59+00:00"},
  "limits":[{"kind":"weekly_scoped","percent":85,"severity":"warning",
             "scope":{"model":{"display_name":"Opus"}}}]}')
check "both windows → ok" ok "" "$out"
expect "both windows → fields mapped" \
    '[.five_hour_pct,.seven_day_pct,.warnings[0].model] == [11,56,"Opus"]' "$out"

# 6. Ultra shape: no session window ("five_hour": null), weekly only
out=$(serve '{"five_hour":null,
  "seven_day":{"utilization":2.0,"resets_at":"2026-11-22T06:00:00+00:00"},
  "limits":[{"kind":"weekly_all","percent":2,"severity":"normal","scope":null}]}')
check "no session window → ok" ok "" "$out"
expect "no session window → five_hour_pct null" \
    '[.five_hour_pct,.five_hour_resets_at,.seven_day_pct,.warnings] == [null,null,2,[]]' "$out"

# 6b. Ultra shape with a scoped Fable cap: listed in weekly_scoped even when
#     its severity is normal (so not in warnings)
out=$(serve '{"five_hour":null,"seven_day":{"utilization":2.0,"resets_at":"x"},
  "limits":[{"kind":"weekly_all","percent":2,"severity":"normal","scope":null},
            {"kind":"weekly_scoped","percent":7,"severity":"normal","resets_at":"y",
             "scope":{"model":{"display_name":"Fable"}},"is_active":false}]}')
expect "scoped cap → weekly_scoped" \
    '.weekly_scoped == [{"model":"Fable","pct":7,"resets_at":"y","active":false}] and .warnings == []' "$out"

# 7. neither window → schema change
out=$(serve '{"five_hour":null,"seven_day":null}')
check "no windows → unknown" unknown "unexpected response schema" "$out"

# 8. HTTP 429 → rate-limited
out=$(serve '{"error":{"type":"rate_limit_error"}}' 429)
check "HTTP 429 → rate-limited" unknown "rate-limited" "$out"

# 9. server error page → reported as HTTP status, not as a schema change
out=$(serve '<html>Bad Gateway</html>' 502)
check "HTTP 502 → unknown with status" unknown "HTTP 502" "$out"

# 10. caching: ok and unknown readings are both served from cache
shim '{"seven_day":{"utilization":2.0,"resets_at":"x"}}'
run >/dev/null; out=$(run)
check "ok reading cached" ok "" "$out"
[ "$(calls)" = 1 ] && printf 'PASS  ok reading → one endpoint call\n' \
    || { printf 'FAIL  ok reading → %s endpoint calls\n' "$(calls)"; FAILS=$((FAILS + 1)); }
shim '<html></html>' 503
run >/dev/null; run >/dev/null
[ "$(calls)" = 1 ] && printf 'PASS  unknown reading → one endpoint call\n' \
    || { printf 'FAIL  unknown reading → %s endpoint calls\n' "$(calls)"; FAILS=$((FAILS + 1)); }

# 11. single flight: 5 concurrent callers on a cold cache → one endpoint call
shim '{"seven_day":{"utilization":2.0,"resets_at":"x"}}' 200 2
for i in 1 2 3 4 5; do run > "$SB/out.$i" & done; wait
ok=$(cat "$SB"/out.* | grep -c '"status":"ok"')
[ "$(calls)" = 1 ] && [ "$ok" = 5 ] && printf 'PASS  5 concurrent callers → one endpoint call\n' \
    || { printf 'FAIL  5 concurrent callers → %s calls, %s ok\n' "$(calls)" "$ok"; FAILS=$((FAILS + 1)); }

# --live: one real reading with the real login
if [ "${1:-}" = "--live" ]; then
    out=$("$GAUGE")
    status=$(printf '%s' "$out" | jq -r '.status // empty' 2>/dev/null)
    case $status in
        ok|unknown) printf 'PASS  live reading (%s)\n      %s\n' "$status" "$out" ;;
        *) printf 'FAIL  live reading\n      got: %s\n' "$out"; FAILS=$((FAILS + 1)) ;;
    esac
fi

[ "$FAILS" -eq 0 ] && printf 'all passed\n'
exit $((FAILS > 0))
