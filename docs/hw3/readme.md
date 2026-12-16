# Работа 3. Наблюдаемость и алертинг

Репозиторий: https://github.com/asharykin/sre-observability-lab (ветка hw3-observability)

Pull request: https://github.com/dakmaev1440/sre-observability-lab/pull/2
## 1. Что сделано

Я форкнул тестовый репозиторий и поднял стенд локально через docker compose. В backend добавил бизнес-метрику исходов оформления заказа, в vmalert написал три алерта с разной срочностью, в alertmanager настроил маршрутизацию по severity и правило подавления. Потом провёл эксперименты: нормальные покупки, технический сбой оплаты, отказ карт, восстановление, тишина и одновременный сбой с отказами карт. Все результаты ниже со скриншотами и командами.

## 2. Метрика

Я добавил счётчик backend_checkout_outcomes_total с одним label result. В него записывается исход каждой попытки оформления заказа (POST /api/orders). Значения result:

- paid
- card_declined
- issuer_timeout
- issuer_unavailable
- db_unavailable
- payment_service_unavailable
- out_of_stock

Всего 7 значений, список закрытый, поэтому кардинальность метрики равна 7. user_id, order_id и request_id в label'ы я не клал, потому что у них бесконечное число значений. Технические причины оставил раздельными, чтобы на дежурстве было видно, где сбой: у банка, у БД payment или в самом payment. Для алертов тип сбоя получается регулярным выражением по result. Все 7 серий создаются сразу с нулём, иначе первое увеличение новой серии не видно функциям rate и increase.

Вторая метрика, backend_checkout_duration_seconds, это гистограмма длительности с тем же label result. Границы корзин 0.05, 0.1, 0.25, 0.5, 1, 2, 3 и 5 секунд: таймаут запроса к payment 2 секунды, потолок HTTP-клиента 3 секунды, поэтому границы 2 и 3 отделяют быстрые, медленные и оборвавшиеся запросы.

Исход записывается в одном месте. В обработчике заказа есть переменная, в которую я пишу результат там, где он стал известен, а defer делает ровно один инкремент на запрос. Заодно defer кладёт исход в атрибут checkout.result спана checkout.process, поэтому трейс можно найти по исходу.

Чтобы различать технические причины, я добавил в payment.go тип TechnicalFailure с полями Status и Reason (причина берётся из ответа payment). Функция checkoutFailureResult в main.go превращает ошибку в значение label. Всё остальное (таймаут на стороне backend, разомкнутый breaker, bulkhead) считается payment_service_unavailable.

## 3. Какие файлы менялись

- backend/internal/obs/checkout_outcomes.go (новый файл с метриками)
- backend/main.go (создание метрик, defer в обработчике заказа, функция checkoutFailureResult)
- backend/internal/payment/payment.go (тип TechnicalFailure)
- vmalert/alerts.yml (группа checkout с тремя алертами)
- alertmanager/alertmanager.yml (receivers oncall-webhook и ticket-webhook, маршруты, правило подавления)
- docker-compose.yml (порт Grafana переведён на 3001, потому что 3000 занят локальной службой Grafana)

Для сборки frontend пришлось один раз сгенерировать frontend/package-lock.json, так как в оригинале он в .gitignore, а Dockerfile его требует. В коммит этот файл не попадает.

## 4. Алерты

Во всех алертах деление защищено от нуля конструкцией A / (B > 0): если попыток не было, результат пустой и алерт молчит. Регулярные выражения в VictoriaMetrics совпадают с значением целиком, поэтому card_declined не может попасть в выражение для технических сбоев.

CheckoutTechnicalFailureRatio, severity critical, for 30s. Срабатывает, когда за 2 минуты больше 30 процентов попыток оплаты закончились техническим сбоем и попыток было не меньше 3. Короткий for выбран потому, что сбой оплаты бьёт по продажам сразу, а ложные срабатывания отсекает минимум попыток.

CheckoutNoPurchases, severity critical, for 0s. Срабатывает, когда за 2 минуты нет ни одного paid, но были технические сбои. for нулевой, потому что условие уже включает 2 минуты без покупок. Попытки с card_declined я в условие не включал: одиночный отказ карты ночью не должен будить дежурного.

CheckoutCardDeclineSpike, severity warning, for 3m. Срабатывает, когда за 5 минут больше 70 процентов попыток закончились отказом карты и попыток было не меньше 5. Это не авария сервиса, поэтому нужен устойчивый тренд (for 3 минуты), а реакция через тикет.

## 5. Маршрутизация и подавление

В alertmanager critical идёт в oncall-webhook (webhook плюс письмо на oncall@example.com с темой [PAGE]), warning идёт в ticket-webhook (webhook плюс письмо на tickets@example.com с темой [TICKET]). Остальное уходит в стандартный receiver, Watchdog в свой.

Правило подавления: если горит CheckoutTechnicalFailureRatio, то CheckoutCardDeclineSpike не отправляется (условие equal по label service). При поломке оплаты доля отказов карт искажена, а дежурный уже знает о проблеме. В обратную сторону подавления нет: отказ карт не бывает причиной технического сбоя.

## 6. Запуск и команды

Поднять стенд из корня репозитория:

docker compose up --build -d

Посмотреть метрику:

curl.exe -s http://127.0.0.1:8081/metrics | Select-String "^backend_checkout"

Вход и покупка из PowerShell (для цикла запросов):

\$s = Invoke-RestMethod -Method Post http://127.0.0.1:8080/api/session -ContentType "application/json" -Body '{"name":"alice"}'

\$h = @{ "X-User-Name" = \$s.name; "X-Session-Token" = \$s.token }

Invoke-RestMethod -Method Post http://127.0.0.1:8080/api/orders -Headers \$h -ContentType "application/json" -Body '{"items":[{"product_id":1,"quantity":1}]}'

Сбои payment я включал в админ-панели (http://127.0.0.1:8080/admin/, блок настроек payment), а в последнем эксперименте через POST http://127.0.0.1:8083/admin/chaos. Алерты смотрел в vmalert (http://127.0.0.1:8880/api/v1/alerts) и в Alertmanager (http://127.0.0.1:9093), письма в Mailpit (http://127.0.0.1:8025), трейсы в Grafana (http://127.0.0.1:3001, Explore, Tempo, TraceQL), логи в VictoriaLogs (http://127.0.0.1:9428/select/vmui).

## 7. Эксперименты

7.1. Исходное состояние. После запуска все 7 серий result равны 0. В vmalert горят Watchdog (он горит всегда) и LowStockProducts (остатки на складе, к этой работе не относится).

![Исходное состояние](01-baseline.png)

После нормальных покупок все ответы HTTP 200, paid растёт (на скриншоте 17), технические значения остаются нулевыми.

![Нормальные покупки](02-normal-paid.png)

7.2. Технический сбой. В админке я поставил причину issuer_timeout, долю отказов 1 и задержку 4000 мс (пресет "таймаут банка").

![Настройки chaos](03-chaos-settings.png)

Покупки стали возвращать HTTP 402. Вся нагрузка записалась в payment_service_unavailable, а не в issuer_timeout, и breaker открылся (backend_payment_circuit_breaker_state равен 2). Объясняется это так: задержка 4 секунды больше, чем таймаут ожидания payment на стороне backend (2 секунды), поэтому запрос обрывается самим backend и считается payment_service_unavailable.

![Метрики при сбое](04-tech-metrics.png)

Загорелись CheckoutTechnicalFailureRatio и CheckoutNoPurchases (в письме [PAGE] доля сбоев 88.89 процентов).

![Алерты при сбое](05-tech-alerts.png)

Оба алерта пошли в oncall-webhook.

![Маршрутизация critical](06-tech-routing.png)

7.3. Чистый issuer_timeout. Я поставил задержку 0 и ту же причину. Теперь payment быстро отвечает ошибкой 504 с причиной issuer_timeout, и первые запросы записались в issuer_timeout (4 штуки), а следующие, когда breaker открылся, в payment_service_unavailable (тоже 4). Это и есть смысл раздельных значений result: по метрике видно, банк виноват или обвязка вокруг него.

![issuer_timeout](03b-issuer-timeout-metrics.png)

Трейс такого запроса: checkout.process, внутри payment.request, HTTP POST, payment.charge и bank.authorize с ошибкой. В атрибутах спана checkout.result равен issuer_timeout.

![Трейс сбоя](07-tech-trace.png)

В VictoriaLogs те же запросы видны как сообщения "checkout failed: payment service degraded".

![Лог сбоя](08-tech-log.png)

7.4. Отказ карт. Я включил card_declined с долей 1. Backend отвечает 402, но растёт только card_declined, breaker остаётся закрытым (состояние 0), технические алерты не срабатывают. Банк отвечает штатно (HTTP 200 от payment, в логе payment_bank_rejected с business_decline равным true), поэтому это не технический сбой.

![Метрики card_declined](11-decline-metrics.png)

![Лог payment](11b-payment-log.png)

Через несколько минут загорелся CheckoutCardDeclineSpike с severity warning. Он ушёл в ticket-webhook, в Mailpit пришло письмо [TICKET] на tickets@example.com (в нём доля 94.12 процентов), а письма [PAGE] про технические сбои шли на oncall@example.com.

![Алерт отказов карт](12-decline-alert.png)

В логе alertreceiver для CheckoutCardDeclineSpike есть уведомления firing и затем resolved (время в UTC).

![Лог alertreceiver](12c-decline-log.png)

![Письма в Mailpit](12b-mailpit.png)

Трейс такого запроса содержит checkout.result равный card_declined.

![Трейс card_declined](13-decline-trace.png)

7.5. Восстановление и тишина. После возврата доли отказов в 0 покупки снова проходят, breaker закрывается. В логе alertreceiver для CheckoutTechnicalFailureRatio и CheckoutNoPurchases есть уведомления firing и затем resolved (время в логе в UTC).

![Resolved](09-resolved.png)

Потом я 6 минут не делал покупок: в vmalert остался только Watchdog. То есть алерт "нет покупок" в тишине не срабатывает, так как требует технических сбоев в окне.

![Тишина](10-quiet-time.png)

7.6. Подавление. Сначала я шесть минут подряд отправлял отказы карт (по запросу в 3 секунды), чтобы CheckoutCardDeclineSpike загорелся. Потом включил технический сбой issuer_timeout на 28 запросов и вернул card_declined. Alertmanager показал: CheckoutTechnicalFailureRatio active и идёт в oncall-webhook, а CheckoutCardDeclineSpike suppressed с номером правила в inhibitedBy.

![Подавление](14-inhibition.png)

Заметка по эксперименту: с первого раза подавление не получилось. Из-за малого числа отказов их доля за 5 минут падала ниже 70 процентов, и алерт про карты гас раньше, чем загорался алерт про сбой, а при малом сбое доля технических сбоев не доходила до 30 процентов. Поэтому нужны достаточно много отказов и достаточно большой всплеск сбоя.

7.7. Общая картина. График из VictoriaMetrics: sum by (result) (increase(backend_checkout_outcomes_total[1m])) за последние 3 часа показывает все этапы экспериментов по значениям result.

![График](15-timeline.png)

## 8. Runbook

CheckoutTechnicalFailureRatio и CheckoutNoPurchases (critical, будить дежурного).

Проверка: в vmalert посмотреть значение алерта; в vmui запрос sum by (result) (increase(backend_checkout_outcomes_total[5m])), по растущему result понять, где сбой (issuer_timeout и issuer_unavailable это банк, db_unavailable это БД payment, payment_service_unavailable это сам payment или разомкнутый breaker); проверить backend_payment_circuit_breaker_state (0 закрыт, 1 полуоткрыт, 2 открыт); найти в VictoriaLogs "checkout failed: payment service degraded" и по trace_id открыть трейс в Grafana.

Безопасные шаги: на стенде вернуть настройки chaos payment в 0; подождать 10 секунд, breaker сам перейдёт в полуоткрытое состояние.

Эскалация: issuer_timeout и issuer_unavailable команде интеграции с банком, db_unavailable дежурному по БД, остальное команде payment. Если сбой дольше 15 минут, сообщить в канал инцидентов.

Чего не делать: не перезапускать backend (сбросит breaker и спрячет картину), не отключать breaker и ретраи, не считать это проблемой карт покупателей.

CheckoutCardDeclineSpike (warning, тикет).

Проверка: доля card_declined среди попыток, нет ли тестового трафика с неверными картами, не менялся ли платёжный контракт, breaker должен быть закрыт.

Безопасные шаги: завести тикет, сравнить с последним релизом.

Эскалация: в рабочее время команде checkout, ночью не будить: отказ карты это штатный ответ банка.

Чего не делать: не лечить перезапуском сервисов, не отключать проверку карт.

## 9. Вывод и ограничения

Метрика с исходом оплаты позволяет отличить технический сбой от бизнес-отказа: при сбое растут технические значения result, открывается breaker и будится дежурный, а при отказах карт растёт только card_declined и создаётся тикет. SLI по оплате я бы считал как долю paid среди paid и технических сбоев, а card_declined в него не включал, потому что это ответ банка, а не отказ сервиса.

Ограничения:

- Если 2 минуты подряд приходят только отказы карт, пейджа нет, придёт только warning. Это сознательный компромисс, чтобы не будить дежурного из-за поведения покупателей.
- Пороги (30 процентов, 70 процентов, минимум 3 и 5 попыток) подобраны под объём трафика на стенде, для реального сервиса их надо пересматривать.
- Под payment_service_unavailable попадают сразу несколько причин (таймаут на стороне backend, разомкнутый breaker, ошибка декодирования), их различить по этой метрике нельзя, нужны трейсы.
- out_of_stock не считается попыткой оплаты, потому что до оплаты дело не доходит.
- Подавление работает в одну сторону и только пока оба алерта горят одновременно.
- В БД поле failure_reason осталось прежним (технические причины там сведены в payment_service_unavailable), подробные причины есть только в метрике и в атрибуте трейса.
