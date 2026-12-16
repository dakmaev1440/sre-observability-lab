#!/usr/bin/env bash
set -euo pipefail

BACKEND="http://localhost:8081"
PAYMENT="http://localhost:8083"
ALERTMANAGER="http://localhost:9093"
PRODUCT_ID="${PRODUCT_ID:-12}"
LATENCY_MS=1500
MAX_REQUESTS=25
MAX_SECONDS=180
RUN_ID="$(date -u +%Y%m%dT%H%M%SZ)"
OUT="homework/hw4/evidence/$RUN_ID"

mkdir -p "$OUT"
exec > >(tee "$OUT/timeline.log") 2>&1

event() {
    printf '%s %s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$*"
}

set_chaos() {
    curl -fsS --max-time 5 "$PAYMENT/admin/chaos" \
        -H 'Content-Type: application/json' \
        -d "{\"fail_rate\":0,\"latency_ms\":$1,\"stage\":\"bank\",\"fail_kind\":\"card_declined\"}"
    echo
}

cleanup() {
    event "CLEANUP: resetting chaos"
    set_chaos 0
}

breaker() {
    curl -fsS --max-time 5 "$BACKEND/metrics" |
        awk '/^backend_payment_circuit_breaker_state / {print $2}'
}

snapshot() {
    curl -fsS --max-time 5 "$BACKEND/metrics" |
        grep -E '^backend_checkout_total|^backend_payment_circuit_breaker_state' \
        > "$OUT/$1-metrics.txt"

    curl -fsS --max-time 5 "$ALERTMANAGER/api/v2/alerts" \
        > "$OUT/$1-alerts.json"
}

active_alerts() {
    curl -fsS --max-time 5 "$ALERTMANAGER/api/v2/alerts" |
        python3 -c '
import json, sys
names = {"HighLatencyBackend", "HighLatencyPayment", "CheckoutHighLatency"}
for a in json.load(sys.stdin):
    name = a["labels"].get("alertname")
    if name in names and a["status"]["state"] == "active":
        print(name, a.get("startsAt", ""))
'
}

event "PREFLIGHT"

curl -fsS "$PAYMENT/admin/chaos" |
    python3 -c '
import json, sys
c = json.load(sys.stdin)
assert c["fail_rate"] == 0 and c["latency_ms"] == 0, "Chaos already enabled"
print(c)
'

curl -fsS "$BACKEND/api/products" |
    python3 -c '
import json, sys
p = next(p for p in json.load(sys.stdin) if p["id"] == int(sys.argv[1]))
assert p["stock"] >= 40, "Insufficient stock"
print("Product:", p["id"], "Stock:", p["stock"])
' "$PRODUCT_ID"

[[ "$(breaker)" == "0" ]] || {
    event "STOP: breaker not CLOSED"
    exit 1
}

[[ -z "$(active_alerts)" ]] || {
    event "STOP: latency alerts already active"
    exit 1
}

trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

TOKEN=$(curl -fsS "$BACKEND/api/session" \
    -H 'Content-Type: application/json' \
    -d '{"name":"hw4-incident-user"}' |
    python3 -c 'import json,sys; print(json.load(sys.stdin)["token"])')

checkout() {
    local phase="$1"
    local rid="hw4-$phase-$(date +%s%N)"
    local result code duration

    result=$(curl -sS --max-time 5 \
        -o "$OUT/last-response.json" \
        -w '%{http_code} %{time_total}' \
        "$BACKEND/api/orders" \
        -H "X-User-Name: hw4-incident-user" \
        -H "X-Session-Token: $TOKEN" \
        -H "X-Request-ID: $rid" \
        -H 'Content-Type: application/json' \
        -d "{\"items\":[{\"product_id\":$PRODUCT_ID,\"quantity\":1}]}")

    read -r code duration <<< "$result"

    event "REQUEST phase=$phase request_id=$rid HTTP=$code duration_s=$duration"

    printf '%s,%s,%s,%s,%s\n' \
        "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
        "$phase" "$rid" "$code" "$duration" >> "$OUT/requests.csv"

    [[ "$code" == "200" ]] || {
        event "STOP: unexpected HTTP $code"
        exit 1
    }

    [[ "$(breaker)" == "0" ]] || {
        event "STOP: breaker not CLOSED"
        exit 1
    }
}

echo 'timestamp,phase,request_id,http_code,duration_s' > "$OUT/requests.csv"

event "BASELINE_START"
snapshot before

for i in {1..5}; do
    checkout baseline
    sleep 5
done

event "BASELINE_COMPLETE"

set_chaos "$LATENCY_MS"
event "T0 INCIDENT_START latency_ms=$LATENCY_MS"

start=$SECONDS
detected=0

for ((i=1; i<=MAX_REQUESTS; i++)); do
    if (( SECONDS - start >= MAX_SECONDS )); then
        event "STOP_CRITERION: maximum duration reached"
        break
    fi

    checkout degraded
    alerts=$(active_alerts)

    if [[ -n "$alerts" ]]; then
        event "T1 DETECTED alerts=$alerts"
        snapshot detected
        detected=1
        break
    fi

    sleep 5
done

if (( detected == 0 )); then
    event "DETECTION_MISSED: no latency alert observed"
fi

event "INVESTIGATION_START"

docker compose logs --no-color backend 2>/dev/null |
    grep 'hw4-degraded-' |
    tail -10 > "$OUT/incident-backend.log" || true

cat "$OUT/incident-backend.log"

event "T2 MITIGATION_START"
set_chaos 0
event "MITIGATION_APPLIED"

recovered=0

for i in {1..5}; do
    checkout recovery

    duration=$(tail -1 "$OUT/requests.csv" | cut -d, -f5)

    if awk -v d="$duration" 'BEGIN {exit !(d < 0.5)}'; then
        recovered=$((recovered + 1))
    else
        recovered=0
    fi

    if (( recovered == 3 )); then
        event "T3 RECOVERY_CONFIRMED: three consecutive fast successful requests"
    fi

    sleep 5
done

snapshot after

event "WAITING_FOR_ALERT_RESOLUTION"

for i in {1..24}; do
    if [[ -z "$(active_alerts)" ]]; then
        event "LATENCY_ALERTS_INACTIVE"
        break
    fi
    sleep 5
done

snapshot final

docker compose logs --no-color alertreceiver 2>/dev/null |
    grep -E 'HighLatencyBackend|HighLatencyPayment|CheckoutHighLatency' \
    > "$OUT/notifications.log" || true

event "EXPERIMENT_COMPLETE"
event "Evidence directory: $OUT"
