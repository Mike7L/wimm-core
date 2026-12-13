# Wimm MCP Relay

Минимальный Streamable HTTP MCP-сервер на Go без внешних зависимостей для проверки вызова `search_notes` из **ChatGPT Voice (Вики)** на iPhone при выключенном Mac.

В режиме Шага 1 сервер ждёт `STUB_DELAY_MS` (по умолчанию `3000` мс — имитация пробуждения iPhone NSE) и возвращает выдуманную тестовую заметку `[STUB-0001]`. В логах фиксируются только `method`, `tool`, `status` и `duration_ms` — без текста запросов и ответов.

## Переменные окружения

| Переменная | По умолчанию | Описание |
|---|---|---|
| `PORT` | `8080` | Порт HTTP-сервера (Cloud Run задаёт автоматически) |
| `STUB_DELAY_MS` | `3000` | Искусственная задержка ответа `search_notes` в мс |
| `MCP_AUTH_TOKEN` | пусто | Необязательный Bearer-токен для `Authorization: Bearer ...` |

## Защищённый сервис для ChatGPT

Отдельный сервис `wimm-phone-relay` развёрнут с `RELAY_MODE=phone`, OAuth
и ключом APNs Sandbox для одного топика `com.micha.wimm`. Для проверки нужна
сборка Debug с development-профилем. TestFlight требует отдельного ключа Production.
Его адрес для ChatGPT — https://wimm-phone-relay-232893217951.europe-west3.run.app/mcp.
В веб-версии ChatGPT открыть Plugins → Add → Add custom MCP server.
Создать «Wimm iPhone» с OAuth, динамической регистрацией клиента
(DCR) и областью `notes:read`, без заранее заданного ID. Разрешён только callback
`https://chatgpt.com/connector_platform_oauth_redirect`. При регистрации клиент
получает секрет и использует `client_secret_basic` или `client_secret_post`.
Сервер требует PKCE S256, ресурс с путём `/mcp`, scope `notes:read`.
Код авторизации живёт в памяти не более 2 минут и используется один раз.
Смена экземпляра между согласием и обменом кода потребует нового входа.
Access token действует 1 час, refresh token привязан к клиенту на 30 дней.

`OAUTH_ISSUER` — корень сервиса HTTPS без завершающего слеша.
Когда он задан, `MCP_AUTH_TOKEN` служит ключом подписи, напрямую для входа
не подходит. Его ротация отзывает все выданные токены и регистрации.
`OAUTH_OWNER` — отдельный секрет подтверждения владельца, вводить только
на странице `/authorize` защищённого сервиса. В Secret Manager используются
`wimm-relay-signing` и `wimm-relay-owner`. Для iPhone зарезервирован отдельный
`wimm-relay-device`. Сервис работает от учётной записи `wimm-phone-relay`.
Не публиковать секреты и не передавать их в чате. При переключении на телефон
сохранить OAuth и использовать обновление переменных и секретов Cloud Run
(`--update-env-vars`, `--update-secrets`) без сброса существующих значений.

## Отдельная конфигурация для iPhone

По умолчанию работает `RELAY_MODE=stub`. Команды анонимного деплоя ниже
применимы только к заглушке. Для телефона использовать отдельный сервис,
одну активную ревизию, max instances 1 и concurrency не меньше 4. При смене
инстанса запрос из памяти теряется. Таймаут ожидания 15 секунд.

| Переменная режима `RELAY_MODE=phone` | Значение |
|---|---|
| `MCP_AUTH_TOKEN` | Ключ подписи при OAuth, иначе отдельный Bearer-секрет для клиента MCP |
| `DEVICE_AUTH_TOKEN` | Другой случайный секрет для iPhone, вводится в Wimm |
| `APNS_P8` | Содержимое ключа Apple Push Notifications в формате PEM |
| `APNS_TEAM_ID`, `APNS_KEY_ID` | Команда и идентификатор ключа Apple |
| `APNS_ENV` | `sandbox` для Development, `production` для TestFlight |
| `APNS_DEVICE_TOKEN` | Необязательный статический токен. Для регистрации в памяти оставить переменную незаданной |

Оба Bearer-секрета должны быть независимыми, минимум 32 символа. Использовать
Secret Manager для секретов и токена, не класть их в исходники, URL и логи.
Для ChatGPT оставить OAuth включённым. Не отключать проверку.

В режиме без статического токена приложение отправляет `POST /device/token`
с `{"token":"…","environment":"sandbox"}` и секретом устройства при включении,
при получении нового токена и при открытии Wimm. Ответ 204 означает регистрацию.
Шлюз хранит токен в RAM. После остановки экземпляра Cloud Run открыть Wimm
снова. Права записи в Secret Manager сервису не нужны. При заданном статическом
токене этот маршрут отключён, ручная регистрация остаётся ответственностью оператора.

В Wimm проверить корень HTTPS-сервиса без `/mcp`, ввести секрет устройства и оставить
«Только тестовая заметка». Разрешить уведомления. После настройки APNs вызвать
`search_notes` через защищённый `/mcp`. Телефон получает одноразовый
`GET /req/{id}` и отвечает `POST /req/{id}/reply`. Ответ `PHONE-TEST` подтверждает
путь через телефон. `STUB-0001` означает, что отвечает только сервер.
Проверить поведение при блокировке, в приватном режиме и после выключения
поиска до доступа к личной библиотеке. В приватном режиме ожидается таймаут
на сервере и локальное уведомление об отказе.

Для перехода на настоящие заметки в текущей Debug-сборке в настройке
«Удалённый поиск (MCP)» нажать «Выключить». Снова ввести секрет устройства
`wimm-relay-device`, снять «Только тестовая заметка» и нажать «Включить поиск».
Дождаться статуса «iPhone подключён» и даты снимка библиотеки. Запросить
известную безобидную фразу через «Wimm iPhone». При проверке ответа
не копировать личные данные в журнал или репозиторий.

Набор read-only инструментов в режиме `phone`: `search_notes` (до 8 фрагментов,
по умолчанию 5), `recent_notes` (до 15), `get_note` (до 12 КБ),
`document_outline`, `document_section`, `document_find` и `document_open_items`.
Шлюз допускает до 6 одновременных запросов к телефону (`phone_busy` на 7-м),
ответ телефона до 24 КБ и пишет в лог только `tool`, `status`, `duration_ms`,
`outcome` и `reply_bytes` без текста запросов и ответов.

## Локальный запуск и проверка

```bash
cd Services/WimmMCPRelay
go test -v -race ./...
go run .
```

Быстрая проверка по HTTP в соседнем терминале:

```bash
curl -s http://localhost:8080/healthz

curl -s -X POST http://localhost:8080/mcp \
  -H 'Content-Type: application/json' \
  -d '{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-03-26"}}'

curl -s -X POST http://localhost:8080/mcp \
  -H 'Content-Type: application/json' \
  -d '{"jsonrpc":"2.0","id":2,"method":"tools/list"}'

curl -s -X POST http://localhost:8080/mcp \
  -H 'Content-Type: application/json' \
  -d '{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"search_notes","arguments":{"query":"велосипед"}}}'
```

## Деплой публичной заглушки на GCP Cloud Run

1. Выбрать аккаунт и проект с включённым биллингом / Cloud Run API:

```bash
gcloud config set account <твой-аккаунт>
gcloud config set project <твой-project-id>
gcloud services enable run.googleapis.com cloudbuild.googleapis.com artifactregistry.googleapis.com
```

2. Задеплоить из папки `Services/WimmMCPRelay`:

```bash
cd Services/WimmMCPRelay
gcloud run deploy wimm-mcp-relay \
  --source . \
  --region europe-west3 \
  --max-instances 1 \
  --min-instances 0 \
  --allow-unauthenticated
```

## Подключение в ChatGPT (Шаг 1)

1. В веб-версии ChatGPT: **Settings → Apps / Connectors → Create** (при необходимости включить Developer mode).
2. Указать URL сервиса из вывода `gcloud run deploy`:
   `https://<service-url>.run.app/mcp`
3. Аутентификация для теста с выдуманной заметкой: **No authentication**.
4. Выключить Mac, позвонить Вике в ChatGPT на iPhone и спросить, например: *«Поищи в моих заметках Wimm пароль от синего велосипедного замка»*.
5. Проверить, что Вика вызывает `search_notes`, выдерживает 3-секундную паузу без обрыва и отвечает по выдуманной заметке (`4829`, кафе «Северный ветер»).
