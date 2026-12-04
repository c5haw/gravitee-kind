#!/usr/bin/env bash
# Wait for every Argo CD Application to be Synced/Healthy, then smoke-test.
# `ae` is not waited for when no licence secret exists -- it cannot start.
# DOMAIN is the one passed to `make bootstrap` (default: localhost).
set -euo pipefail

d="${DOMAIN:-localhost}"

timeout_s="${WAIT_TIMEOUT:-2400}"
deadline=$((SECONDS + timeout_s))
# Every Application: root, platform, routes, gravitee-data, apim, am,
# gravitee-apis and ae. Without a licence AE cannot start, and root takes its
# health from its children, so neither can ever be Healthy: wait for the
# other six instead.
skip="^$"
expect=8
if ! kubectl -n gravitee get secret gravitee-license >/dev/null 2>&1; then
  skip="^(ae|root) "
  expect=6
  echo "no gravitee-license secret: not waiting for Alert Engine (see README)"
fi

last=""
while :; do
  states=$(kubectl -n argocd get applications \
    -o jsonpath='{range .items[*]}{.metadata.name} {.status.sync.status}/{.status.health.status}{"\n"}{end}' \
    2>/dev/null | grep -Ev "$skip" || true)
  total=$(printf '%s\n' "$states" | grep -c . || true)
  ready=$(printf '%s\n' "$states" | grep -c ' Synced/Healthy$' || true)
  if [ "$total" -ge "$expect" ] && [ "$ready" = "$total" ]; then
    echo "all $total Applications Synced/Healthy (${SECONDS}s)"
    break
  fi
  if [ "$ready/$total" != "$last" ]; then
    echo "$ready/$total Applications Synced/Healthy (${SECONDS}s)"
    last="$ready/$total"
  fi
  if [ "$SECONDS" -ge "$deadline" ]; then
    echo "timed out after ${timeout_s}s -- the sync is probably still running." >&2
    echo "Raise WAIT_TIMEOUT, or watch: kubectl -n argocd get applications -w" >&2
    kubectl -n argocd get applications >&2
    exit 1
  fi
  sleep 10
done

kubectl -n argocd get applications
echo
failed=0
# strict: must answer 2xx.   reach: any HTTP answer below 500 -- proves the
# route and the backend pod are up without depending on an endpoint's auth.
check() {
  local mode="$1" what="$2" url="$3" code
  code=$(curl -sS -o /dev/null -w '%{http_code}' --max-time 10 "$url" 2>/dev/null || true)
  if { [ "$mode" = strict ] && [ "${code:0:1}" = 2 ]; } \
     || { [ "$mode" = reach ] && [ "${code:-000}" != 000 ] && [ "$code" -lt 500 ]; }; then
    printf '  ok    %-36s %s  (%s)\n' "$what" "$url" "$code"
  else
    printf '  FAIL  %-36s %s  (%s)\n' "$what" "$url" "${code:-no answer}"
    failed=1
  fi
}
# A single-page app can answer 200 for its HTML and still 404 on every script,
# if its <base href> does not match the path it is routed under. Load the main
# bundle the way a browser resolves it.
assets() {
  local what="$1" url="$2" html base main code
  html=$(curl -sS --max-time 10 "$url" 2>/dev/null || true)
  base=$(printf '%s' "$html" | sed -n 's/.*<base href="\([^"]*\)".*/\1/p' | head -1)
  main=$(printf '%s' "$html" | grep -oE 'src="main[^"]*\.js"' | head -1 | cut -d'"' -f2)
  # The status alone proves nothing: these nginx images answer an unknown
  # path with index.html and a 200. Require JavaScript.
  code=$(curl -sS -o /dev/null -w '%{http_code} %{content_type}' --max-time 10 \
    "$(printf '%s' "$url" | cut -d/ -f1-3)${base:-/}$main" 2>/dev/null || true)
  if [ -n "$main" ] && [[ "$code" == "200 application/javascript"* ]]; then
    printf '  ok    %-36s %s  (base %s)\n' "$what" "${base:-/}$main" "${base:-/}"
  else
    printf '  FAIL  %-36s %s  (%s, base %s)\n' "$what" "${base:-/}${main:-<no main bundle>}" "${code:-no answer}" "${base:-none}"
    failed=1
  fi
}
check strict "ping via Istio ingress gateway"   http://ping.$d/
check strict "ping via APIM gateway (GKO API)"  http://gateway.$d/ping
check reach  "APIM console"                     http://apim.$d/console/
check reach  "APIM management API"              http://apim.$d/management/
check reach  "APIM developer portal"            http://apim.$d/portal-ui/
check reach  "AM console"                       http://am.$d/
check reach  "AM management API"                http://am.$d/management/
check reach  "AM gateway"                       http://auth.$d/
check reach  "Argo CD"                          http://argocd.$d/
assets       "APIM console assets"              http://apim.$d/console/
assets       "APIM portal assets (new)"         http://apim.$d/portal-ui/
assets       "APIM portal assets (classic)"     http://apim.$d/portal-ui/classic/
assets       "AM console assets"                http://am.$d/
exit "$failed"
