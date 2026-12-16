#!/usr/bin/env bash
set -euo pipefail

BACKEND="http://localhost:8081"
PAYMENT="http://localhost:8083"
PRODUCT_ID=8
MODE="${1:-baseline}"

case "$MODE" in
    baseline|timeout|recovery|declined) ;;
    *) echo "Unknown mode: $MODE"; exit 1 ;;
esac

TOKEN=$(curl -fsS "$BACKEND/api/session" \
    -H 'Content-Type: application/json' \
    -d '{"name":"hw3-test-user"}' \
    | python3 -c 'import json,sys; print(json.load(sys.stdin)["token"])')

set_chaos() {
    curl -fsS "$PAYMENT/admin/chaos" \
        -H 'Content-Type: application/json' \
        -d "$1"
    echo
}

reset_chaos() {
    set_chaos '{"fail_rate":0,"latency_ms":0,"stage":"bank","fail_kind":"card_declined"}'
}

trap reset_chaos EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

checkout() {
    local request_id="hw3-${MODE}-$(date +%s%N)"
    local code

    code=$(curl -sS --max-time 30 \
        -o /tmp/hw3-checkout-response.json \
        -w '%{http_code}' \
        "$BACKEND/api/orders" \
        -H "X-User-Name: hw3-test-user" -H "X-Session-Token: $TOKEN" \
        -H "X-Request-ID: $request_id" \
        -H 'Content-Type: application/json' \
        -d "{\"items\":[{\"product_id\":$PRODUCT_ID,\"quantity\":1}]}")

    printf '%s mode=%s request_id=%s HTTP=%s\n' \
        "$(date -Iseconds)" "$MODE" "$request_id" "$code"

    case "$code" in
        400|401|403|409)
            cat /tmp/hw3-checkout-response.json
            echo
            exit 1
            ;;
    esac
}

run_load() {
    local duration="$1"
    local interval="$2"
    local deadline=$((SECONDS + duration))

    while (( SECONDS < deadline )); do
        checkout
        sleep "$interval"
    done
}

case "$MODE" in
    baseline)
        reset_chaos
        run_load 40 5
        ;;

    timeout)
        set_chaos '{"fail_rate":1,"latency_ms":0,"stage":"bank","fail_kind":"issuer_timeout"}'
        run_load 150 3
        ;;

    recovery)
        reset_chaos
        sleep 12
        run_load 40 5
        ;;

    declined)
        set_chaos '{"fail_rate":0.7,"latency_ms":0,"stage":"bank","fail_kind":"card_declined"}'
        run_load 200 5
        ;;
esac

echo "===== CHECKOUT METRICS ====="
curl -fsS "$BACKEND/metrics" \
    | grep '^backend_checkout_total'

echo "===== CIRCUIT BREAKER ====="
curl -fsS "$BACKEND/metrics" \
    | grep '^backend_payment_circuit_breaker_state'

