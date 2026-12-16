# ДЗ №3. Метрики и алертинг пути оформления заказа

## 1. Цель работы

Добавить бизнес-метрики оформления заказа, разделить технические ошибки и бизнес-отказы, настроить алертинг и проверить его работу при помощи chaos-экспериментов.

## 2. Реализация

### Изменённые файлы

| Файл | Изменения |
|---|---|
| `backend/main.go` | Инструментирование POST /api/orders |
| `backend/internal/obs/business_metrics.go` | Регистрация Counter и Histogram |
| `vmalert/alerts.yml` | Три правила алертинга |
| `alertmanager/alertmanager.yml` | Маршрутизация и inhibition |
| `scripts/checkout-test.sh` | Автоматизация экспериментов |

### Архитектура

Backend обрабатывает запрос на оформление заказа, резервирует товар, обращается к платёжному сервису и сохраняет результат в PostgreSQL.

VictoriaMetrics собирает метрики backend, vmalert вычисляет правила алертинга, Alertmanager маршрутизирует уведомления. Для диагностики используются распределённые трейсы в Tempo и структурированные логи.

### Бизнес-метрики

Добавлены две метрики:

- `backend_checkout_total{result}` — количество попыток оформления заказа.
- `backend_checkout_duration_seconds{result}` — длительность оформления заказа в секундах.

Возможные значения label `result`:

| Result | Категория |
|---|---|
| paid | Успешное оформление |
| card_declined | Бизнес-отказ |
| out_of_stock | Бизнес-отказ |
| invalid_cart | Некорректная корзина |
| unauthenticated | Ошибка авторизации |
| db_unavailable | Техническая ошибка БД |
| payment_service_unavailable | Техническая ошибка оплаты |
| technical_failure | Прочая техническая ошибка |

Обновление метрик выполняется через `defer`, что обеспечивает однократную регистрацию результата каждой попытки POST /api/orders независимо от ветки завершения обработчика.

Label `result` имеет ограниченное количество значений. Идентификаторы пользователей, заказов, запросов и трейсов не используются в labels во избежание высокой кардинальности.

Технические ошибки платёжного сервиса, включая issuer_timeout, issuer_unavailable и недоступность payment, объединены в `payment_service_unavailable`. Детальная причина определяется по логам и трейсам.

### Histogram

Используются следующие buckets:

```text
0.1, 0.25, 0.5, 1, 2, 5, 10, 30
```

Границы позволяют наблюдать быстрые запросы, а также длительные операции при таймаутах и повторных попытках обращения к платёжному сервису.

## 3. SLI

### Доля успешных оформлений заказа

```promql
sum(increase(backend_checkout_total{result="paid"}[5m]))
/
clamp_min(sum(increase(backend_checkout_total[5m])), 1)
```

### Доля технических ошибок

```promql
sum(increase(backend_checkout_total{
  result=~"db_unavailable|payment_service_unavailable|technical_failure"
}[2m]))
/
clamp_min(sum(increase(backend_checkout_total[2m])), 1)
```

Бизнес-отказы не включаются в числитель технических ошибок.

### P95 длительности оформления заказа

```promql
histogram_quantile(
  0.95,
  sum by (le) (
    rate(backend_checkout_duration_seconds_bucket[5m])
  )
)
```

При отсутствии трафика показатели успешности и длительности не следует интерпретировать как оценку доступности сервиса.

## 4. Правила алертинга

В `vmalert/alerts.yml` добавлена группа `checkout`.

| Алерт | Severity | Условие | For |
|---|---|---|---|
| CheckoutHighTechnicalFailureRate | critical | Более 20% технических ошибок за 2 минуты, минимум 5 попыток | 30s |
| CheckoutNoSuccessfulPayments | critical | Нет успешных оплат за 2 минуты при наличии попыток | 0s |
| CheckoutHighCardDeclineRate | warning | Более 30% отказов карт за 5 минут, минимум 5 попыток | 2m |

### CheckoutHighTechnicalFailureRate

```promql
(
  sum(increase(backend_checkout_total{
    result=~"db_unavailable|payment_service_unavailable|technical_failure"
  }[2m]))
  /
  clamp_min(sum(increase(backend_checkout_total[2m])), 1)
) > 0.2
and on()
sum(increase(backend_checkout_total[2m])) >= 5
```

Порог 20% выбран для обнаружения существенной деградации checkout на учебном стенде.

Минимум пять попыток уменьшает вероятность срабатывания на единичных ошибках. Задержка 30 секунд позволяет отфильтровать кратковременные всплески.

### CheckoutNoSuccessfulPayments

```promql
sum(increase(backend_checkout_total{result="paid"}[2m])) == 0
and on()
sum(increase(backend_checkout_total[2m])) > 0
```

Алерт обнаруживает отсутствие успешных оформлений при наличии попыток checkout.

При отсутствии трафика алерт не срабатывает. Дополнительная задержка не используется, поскольку выражение уже анализирует двухминутное окно.

### CheckoutHighCardDeclineRate

```promql
(
  sum(increase(backend_checkout_total{
    result="card_declined"
  }[5m]))
  /
  clamp_min(sum(increase(backend_checkout_total[5m])), 1)
) > 0.3
and on()
sum(increase(backend_checkout_total[5m])) >= 5
```

Отказы карт относятся к бизнес-ошибкам и не должны сами по себе считаться технической деградацией платёжного сервиса.

Для них используется severity warning, более длинное окно наблюдения и задержка срабатывания две минуты.

Все пороги подобраны для учебного стенда с небольшим количеством запросов.

## 5. Маршрутизация уведомлений

В Alertmanager добавлены два receiver:

| Severity | Receiver | Назначение |
|---|---|---|
| critical | oncall-webhook | Оповещение дежурного |
| warning | ticket-webhook | Регистрация проблемы для дальнейшего анализа |

Оба receiver используют общий тестовый сервис `alertreceiver`.

Также настроено inhibition: активный `CheckoutHighTechnicalFailureRate` подавляет уведомления `CheckoutHighCardDeclineRate` при совпадении labels `service` и `component`.

Это позволяет избежать второстепенных уведомлений во время технического инцидента.

## 6. Эксперименты

Для воспроизведения экспериментов создан скрипт `scripts/checkout-test.sh`.

Перед запуском необходимо поднять стенд:

```bash
docker compose up -d --build
```

Скрипт автоматически создаёт пользовательскую сессию, отправляет запросы оформления заказа, управляет chaos-конфигурацией и выводит итоговые метрики.

### 6.1. Нормальная работа

```bash
./scripts/checkout-test.sh baseline
```

Результат:

- Выполнено 8 успешных запросов.
- Все запросы завершились с HTTP 200.
- Счётчик `paid` увеличился с 1 до 9.
- Технических ошибок нет.
- Circuit breaker находится в состоянии CLOSED.

Запрос для отображения счётчика:

```promql
sum by (result) (backend_checkout_total)
```

![Счётчик результатов checkout](screenshots/01-checkout-baseline.png)

Количество наблюдений histogram:

```promql
sum by (result) (backend_checkout_duration_seconds_count)
```

![Количество наблюдений histogram](screenshots/02-checkout-histogram.png)

Количество наблюдений histogram соответствует количеству зарегистрированных попыток checkout.

### 6.2. Технический отказ

```bash
./scripts/checkout-test.sh timeout
```

Chaos-конфигурация:

```json
{
  "fail_rate": 1,
  "latency_ms": 0,
  "stage": "bank",
  "fail_kind": "issuer_timeout"
}
```

В результате эксперимента наблюдались:

- Рост `payment_service_unavailable`.
- Рост доли технических ошибок до 100%.
- Открытие circuit breaker.
- Срабатывание двух critical-алертов.

В Alertmanager оба checkout-алерта направлены в `oncall-webhook`.

![Срабатывание critical-алертов в Alertmanager](screenshots/03-alertmanager-critical.png)

График доли технических ошибок:

```promql
100 *
sum(increase(backend_checkout_total{
  result=~"db_unavailable|payment_service_unavailable|technical_failure"
}[2m]))
/
clamp_min(sum(increase(backend_checkout_total[2m])), 1)
```

![Доля технических ошибок checkout](screenshots/04-technical-failure-rate.png)

Рост доли ошибок соответствует периоду технического отказа. Изменение значения происходит с учётом двухминутного скользящего окна.

### 6.3. Восстановление

```bash
./scripts/checkout-test.sh recovery
```

После отключения chaos успешные оформления заказов восстановились, circuit breaker вернулся в состояние CLOSED.

Critical-алерты перешли в неактивное состояние.

![Состояние правил vmalert после технического сбоя](screenshots/05-vmalert-recovery.png)

Получение resolved-уведомлений дополнительно подтверждено логами alertreceiver.

### 6.4. Бизнес-отказ

```bash
./scripts/checkout-test.sh declined
```

Chaos-конфигурация:

```json
{
  "fail_rate": 0.7,
  "latency_ms": 0,
  "stage": "bank",
  "fail_kind": "card_declined"
}
```

Вероятность отказа установлена на 70%, чтобы одновременно наблюдать успешные оплаты и бизнес-отказы.

Результаты:

- Увеличился счётчик `card_declined`.
- Успешные оплаты продолжались.
- Новых технических ошибок не зарегистрировано.
- Circuit breaker после эксперимента остался в состоянии CLOSED.
- Сработал `CheckoutHighCardDeclineRate` с severity warning.

Проверка состояния circuit breaker:

```promql
backend_payment_circuit_breaker_state
```

Результат:

```text
backend_payment_circuit_breaker_state 0
```

Значение 0 соответствует состоянию CLOSED.

Таким образом, бизнес-отказы не привели к технической деградации платёжного сервиса.

После завершения экспериментов chaos отключён:

```json
{
  "fail_rate": 0,
  "latency_ms": 0,
  "stage": "bank",
  "fail_kind": "card_declined"
}
```

## 7. Проверка уведомлений

Для проверки использовались логи alertreceiver:

```bash
docker compose logs --no-color alertreceiver | grep 'Checkout'
```

Полученные уведомления от 16.12.2026, время UTC:

| Алерт | Firing | Resolved |
|---|---|---|
| CheckoutHighTechnicalFailureRate | 16:42:49 | 16:46:49 |
| CheckoutNoSuccessfulPayments | 16:43:39 | 16:47:09 |
| CheckoutHighCardDeclineRate | 16:59:19 | Не зафиксировано |

Все три правила алертинга сработали. Для обоих critical-алертов подтверждена доставка firing и resolved уведомлений.

## 8. Корреляция метрик, трейсов и логов

Для диагностики выбран запрос, выполненный во время эксперимента с отказами карт.

### Метрика

```promql
sum(increase(backend_checkout_total{result="card_declined"}[5m]))
```

Рост метрики показывает увеличение количества бизнес-отказов в процессе оформления заказа.

### Трейс

Идентификаторы запроса:

```text
request_id: hw3-declined-1797440345906635364
trace_id: e4556a95137329e8c41df5daf33891f9
```

Получение трейса из Tempo:

```bash
curl -fsS \
  http://localhost:3200/api/traces/e4556a95137329e8c41df5daf33891f9
```

Основные spans:

| Service | Span | Результат |
|---|---|---|
| backend | checkout.process | checkout: card_declined |
| backend | inventory.reserve | Успешно |
| backend | payment.request | Запрос выполнен |
| payment | payment.charge | bank: card_declined |
| payment | bank.authorize | chaos: card_declined |
| backend | orders.save | Успешно |

Причина отказа локализована на этапе `bank.authorize`.

### Лог

Поиск соответствующей записи:

```bash
docker compose logs --no-color backend \
  | grep 'hw3-declined-1797440345906635364'
```

Сокращённый результат:

```json
{
  "time": "2026-12-16T16:59:05.920401246Z",
  "level": "WARN",
  "msg": "checkout failed: card declined",
  "service": "backend",
  "trace_id": "e4556a95137329e8c41df5daf33891f9",
  "request_id": "hw3-declined-1797440345906635364",
  "reason": "card_declined",
  "total_cents": 39900
}
```

Дополнительная запись access log содержит HTTP 402 и длительность запроса 12.15 мс.

Идентификаторы `trace_id` и `request_id` позволяют связать лог с конкретным распределённым трейсом.

Платёжный сервис вернул HTTP 200, поскольку запрос был обработан корректно, но банк отклонил оплату. Backend вернул HTTP 402.

Этот пример показывает, почему для мониторинга checkout необходимо учитывать бизнес-результат, а не только HTTP-код ответа.

## 9. Runbook

### Critical: высокая доля технических ошибок или отсутствие успешных оплат

1. Проверить распределение результатов checkout:

   ```promql
   sum by (result) (increase(backend_checkout_total[2m]))
   ```

2. Проверить состояние circuit breaker:

   ```promql
   backend_payment_circuit_breaker_state
   ```

3. Проверить доступность payment и PostgreSQL:

   ```bash
   docker compose ps
   curl -fsS http://localhost:8083/healthz
   ```

4. Найти ошибку в логах backend:

   ```bash
   docker compose logs --no-color backend \
     | grep 'checkout failed' | tail -20
   ```

5. По `trace_id` найти соответствующий трейс в Tempo и определить проблемный этап.

6. На учебном стенде проверить chaos-конфигурацию:

   ```bash
   curl -fsS http://localhost:8083/admin/chaos
   ```

7. При необходимости отключить chaos:

   ```bash
   curl -fsS http://localhost:8083/admin/chaos \
     -H 'Content-Type: application/json' \
     -d '{"fail_rate":0,"latency_ms":0,"stage":"bank","fail_kind":"card_declined"}'
   ```

8. Проверить восстановление успешных оплат, снижение доли технических ошибок и переход алертов в resolved.

### Warning: высокая доля отказов карт

1. Проверить долю `card_declined` за последние пять минут.
2. Убедиться в отсутствии роста технических ошибок.
3. Проверить состояние circuit breaker.
4. По логам и трейсам определить причину отказов.
5. При сохранении проблемы передать её ответственным за платёжную интеграцию.

Штатные отказы карт не требуют перезапуска сервисов.

## 10. Проверка реализации

Проверка форматирования изменений:

```bash
git diff --check
```

Запуск тестов:

```bash
cd backend
go test ./...
```

Результат:

```text
ok  sre-lab/backend
ok  sre-lab/backend/internal/breaker
ok  sre-lab/backend/internal/obs
ok  sre-lab/backend/internal/payment
ok  sre-lab/backend/internal/resilience
?   sre-lab/backend/internal/store [no test files]
```

Все существующие тесты прошли успешно.

### Ограничения

- Технические причины ошибок payment объединены в `payment_service_unavailable`.
- Ошибки PriceCartItems относятся к общей категории `technical_failure`, в том числе ошибки поиска неизвестного товара.
- Отдельные автоматические тесты новых checkout-метрик не добавлялись; метрики проверены экспериментально.
- Inhibition настроен, но отдельный эксперимент с одновременным срабатыванием critical и warning не проводился.
- Resolved-уведомление для warning отдельно не зафиксировано.

## 11. Вывод

В ходе работы реализованы бизнес-метрики оформления заказа, настроены три правила алертинга и маршрутизация уведомлений.

Chaos-эксперименты подтвердили различие между техническими ошибками и бизнес-отказами, срабатывание алертов и восстановление успешных оплат.

Корреляция метрик, логов и распределённых трейсов позволяет определить причину отказа и локализовать проблемный этап оформления заказа.