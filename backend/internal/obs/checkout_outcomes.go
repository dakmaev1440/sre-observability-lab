package obs

import (
"time"

"github.com/prometheus/client_golang/prometheus"
)

const (
ResultPaid                      = "paid"
ResultCardDeclined              = "card_declined"
ResultIssuerTimeout             = "issuer_timeout"
ResultIssuerUnavailable         = "issuer_unavailable"
ResultDBUnavailable             = "db_unavailable"
ResultPaymentServiceUnavailable = "payment_service_unavailable"
ResultOutOfStock                = "out_of_stock"
)

var checkoutResults = []string{
ResultPaid,
ResultCardDeclined,
ResultIssuerTimeout,
ResultIssuerUnavailable,
ResultDBUnavailable,
ResultPaymentServiceUnavailable,
ResultOutOfStock,
}

type CheckoutMetrics struct {
outcomes *prometheus.CounterVec
duration *prometheus.HistogramVec
known    map[string]bool
}

func NewCheckoutMetrics() *CheckoutMetrics {
duration := prometheus.NewHistogramVec(prometheus.HistogramOpts{
Namespace: "backend",
Name:      "checkout_duration_seconds",
Help:      "Длительность оформления заказа по исходу оплаты.",
Buckets:   []float64{0.05, 0.1, 0.25, 0.5, 1, 2, 3, 5},
}, []string{"result"})
registerBM(duration)

m := &CheckoutMetrics{
outcomes: newCounterVec("checkout_outcomes_total",
"Исходы оформления заказа (POST /api/orders) по причине. Один инкремент на запрос.",
"result"),
duration: duration,
known:    make(map[string]bool, len(checkoutResults)),
}
for _, r := range checkoutResults {
m.known[r] = true
m.outcomes.WithLabelValues(r)
m.duration.WithLabelValues(r)
}
return m
}

func (m *CheckoutMetrics) Observe(result string, d time.Duration) {
if m == nil {
return
}
if !m.known[result] {
result = ResultPaymentServiceUnavailable
}
m.outcomes.WithLabelValues(result).Inc()
m.duration.WithLabelValues(result).Observe(d.Seconds())
}