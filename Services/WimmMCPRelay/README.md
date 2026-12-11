# Wimm MCP Relay (Шаг 1 — заглушка для Cloud Run)

Минимальный Streamable HTTP MCP-сервер на Go без внешних зависимостей для проверки вызова `search_notes` из **ChatGPT Voice (Вики)** на iPhone при выключенном Mac.

В режиме Шага 1 сервер ждёт `STUB_DELAY_MS` (по умолчанию `3000` мс — имитация пробуждения iPhone NSE) и возвращает выдуманную тестовую заметку `[STUB-0001]`. В логах фиксируются только `method`, `tool`, `status` и `duration_ms` — без текста запросов и ответов.

## Переменные окружения

| Переменная | По умолчанию | Описание |
|---|---|---|
| `PORT` | `8080` | Порт HTTP-сервера (Cloud Run задаёт автоматически) |
| `STUB_DELAY_MS` | `3000` | Искусственная задержка ответа `search_notes` в мс |
| `MCP_AUTH_TOKEN` | пусто | Необязательный Bearer-токен для `Authorization: Bearer ...` |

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

## Деплой на GCP Cloud Run (без локального Docker)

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
