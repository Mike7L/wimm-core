# MCP-доступ к заметкам с iPhone без Mac (проект, 2026-12-11)

Статус: **Шаг 1 задеплоен на GCP Cloud Run (`wimm-mcp-relay`, `europe-west3`), ждёт проверки звонком Вики на iPhone.** Описывает
архитектуру удалённого MCP-поиска по библиотеке Wimm напрямую с iPhone без
включённого Mac и без копии базы на сервере. Первая проверка (Шаг 1)
выполняется без изменений в приложении Wimm.

## Задача

На Mac внешний агент уже подключается к Wimm через `wimm-cli mcp`
(`Agent_Connection_MCP.md`): запрашивает `search_notes` / `get_note` и получает
только нужные фрагменты. Нужен тот же сценарий **в дороге, без Mac**, в первую
очередь для голосового разговора с ассистентом на iPhone (например, ChatGPT
Voice / «Вика»):

```text
Ассистент запрашивает → Wimm ищет локально на iPhone → наружу уходит только фрагмент
```

Жёсткие ограничения:

- **Без Mac** (Mac может быть выключен или отсутствовать).
- **Без копии базы и индекса на сервере.** Тексты заметок и индекс хранятся
  только на iPhone (и в штатном iCloud/CloudKit пользователя).
- **Без ручного подтверждения на каждый запрос.** В голосовом звонке с
  заблокированным экраном и наушниками нажимать «Разрешить поиск» на каждый
  вопрос неработоспособно.
- **Приватный режим — жёсткий выключатель.** При включённом `PrivateMode`
  телефон отказывает в поиске до чтения файлов, как и локальный MCP на Mac
  (`Private_Mode_Kill_Switch_Decision_2026-11-17.md`).

## Выбор архитектуры

Выбрана схема: **тонкий шлюз в GCP Cloud Run + iOS `Notification Service
Extension` (NSE)** — стандартный паттерн пробуждения iOS-приложения без
участия пользователя, обкатанный E2EE-мессенджерами (Signal, WhatsApp, Element).

### Сравнение вариантов

| Вариант | Почему выбран / отклонён |
|---|---|
| **Cloud Run шлюз + iOS NSE (`mutable-content: 1`)** | **Выбран.** Работает из приложения ChatGPT Voice, просыпается на заблокированном телефоне без тапа, на сервере нет базы и индекса, укладывается в \$0 бесплатного тира Cloud Run. |
| Голосовой звонок прямо внутри Wimm (Realtime / Live API) | Технически чище и быстрее (поиск локально в процессе за миллисекунды, без шлюза и APNs), но не использует приложение ChatGPT, его голос и историю. Остаётся запасным путём, если ChatGPT Voice не поддерживает кастомный MCP или режет по таймауту. |
| Тихий push (`content-available: 1`) | Apple не гарантирует время и факт доставки (агрессивный throttling в фоне и при блокировке) — непригодно для синхронного вызова в звонке. |
| Push с кнопкой «Разрешить поиск» | Ломает голосовой сценарий без рук и легко упирается в таймаут MCP-вызова, пока пользователь достаёт телефон. |
| Vercel Functions вместо Cloud Run | Stateless: запрос `POST /mcp` от ассистента и ответ `POST /reply` от iPhone попадают в разные инстансы; потребовался бы внешний Redis/KV + polling. |
| Домашний мини-сервер / VPS с копией базы | Надёжнее и быстрее по задержке, но нарушает условие «без копии базы и без дополнительного железа». |

## Что уже есть в коде (сверка)

Проверено чтением репозитория (без правок):

1. **App Group уже настроен, библиотека уже в нём.**
   `group.com.wimm.app` прописан в `Sources/WimmiOS/WimmiOSApp.entitlements` и
   `Sources/WimmShareExtension/WimmShareExtension.entitlements`. На iOS
   `StoragePaths.baseDirectory()` уже размещает библиотеку внутри контейнера
   `group.com.wimm.app` (`Packages/WimmCore/Sources/WimmDomain/Notes/StoragePaths.swift`).
   Переносить хранилище не нужно.
2. **Общие настройки и приватный режим доступны из extension-а.**
   `SharedUserDefaults` (`WimmInfrastructure/Configuration/SharedUserDefaults.swift`)
   использует suite `group.com.wimm.app`, поэтому NSE сможет читать `PrivateMode`
   и настройки шлюза без запуска основного приложения.
3. **Push-инфраструктура частично уже подключена.**
   `aps-environment` есть в `WimmiOSApp.entitlements` (значение `development`),
   а `WimmPushDelegate` в `Sources/WimmiOS/WimmiOSApp.swift` уже вызывает
   `application.registerForRemoteNotifications()` для CloudKit. Не хватает:
   - реализации `didRegisterForRemoteNotificationsWithDeviceToken` для
     получения hex-токена устройства;
   - запроса разрешения `UNUserNotificationCenter.requestAuthorization(options: [.alert])`
     (для видимых alert-пушей с `mutable-content: 1`, в отличие от silent
     CloudKit push, уведомления для приложения должны быть разрешены).
4. **Есть шаблон лёгкого extension-таргета.**
   `WimmShareExtension` в `project.yml` подключает только `WimmDomain` и
   `WimmInfrastructure` (без `WimmTranscription` и `WimmDocumentUI`). Новый
   таргет `WimmNotificationService` строится по тому же шаблону.
5. **Критическая находка по памяти NSE (24 МБ).**
   `NoteRecall` (`WimmInfrastructure/Recall/NoteRecall.swift`) кроссплатформенный,
   но `RecallCache.restoreCache()` (строки 1124–1126) вычитывает буферы `raw`
   и `folded` целиком в heap (`[UInt8]`). На библиотеке в ~10 000 заметок это
   превысит жёсткий лимит Jetsam для NSE (~24 МБ) и убьёт процесс. При этом
   файл кэша `recall-v3.stream` уже имеет плоскую бинарную раскладку и
   открывается через `Data(contentsOf:options:.mappedIfSafe)` (`mmap`). Для
   NSE нужен read-only поиск прямо поверх `mmap`/потокового чтения без
   копирования буферов в heap.

## Архитектура и поток данных

```mermaid
sequenceDiagram
    participant V as ChatGPT Voice (Вика)
    participant R as Cloud Run шлюз (max-instances=1)
    participant A as Apple APNs
    participant N as Wimm NSE на iPhone

    V->>R: POST /mcp (search_notes, держит запрос открытым ≤ 15 с)
    R->>R: Сохраняет req_id + query в RAM
    R->>A: HTTP/2 alert-push (priority=10, mutable-content=1, только req_id)
    A->>N: Будит NSE в фоне (даже при заблокированном экране)
    N->>N: Проверяет PrivateMode
    N->>R: GET /req/{req_id} (Bearer token устройства)
    R-->>N: {tool, args}
    N->>N: Read-only поиск в group.com.wimm.app (RAM < 15 МБ)
    N->>R: POST /req/{req_id}/reply (найденный фрагмент)
    N->>N: contentHandler(тихий аудит-баннер)
    R->>R: Удаляет req_id из RAM
    R-->>V: MCP tool result (только найденный фрагмент)
```

Ожидаемая задержка сквозного вызова при нормальной сети: **1.5–3.5 секунды**
(холодный старт Cloud Run 0.1–0.5 с + доставка APNs 0.5–1.5 с + локальный
поиск и HTTPS-ответ 0.2–0.5 с).

### Компонент 1: шлюз в GCP Cloud Run

Один легковесный контейнер без базы данных и без диска:

- **Масштабирование:** `--max-instances=1`, `--min-instances=0`. Так как шлюз
  личный (один пользователь, один iPhone), один экземпляр гарантирует, что
  входящий MCP-вызов и обратные вызовы NSE попадают в один процесс и
  обмениваются данными через `Map` в RAM.
- **Переживание scale-to-zero:** единственное состояние, которое должно
  переживать остановку контейнера при простое, — **APNs device token** (64
  байта, никаких пользовательских данных). Хранится в переменной/секрете
  Cloud Run (Secret Manager) либо в одном крошечном служебном объекте
  (например, файл в приватном GCS-бакете) на случай ротации токена.
- **Эндпоинты:**
  - `POST /mcp` (и при необходимости `GET` / OAuth-метаданные по требованиям
    ChatGPT Custom MCP) — Streamable HTTP MCP. В v1 только read-only
    инструменты, совпадающие по семантике с `MCPRecallServer`:
    - `search_notes(query, since?, until?, limit?)`
    - `recent_notes(days?, since?, until?, limit?)`
    - `get_note(id, full?)`
  - `GET /req/:id` — выдача параметров ожидающего запроса iPhone NSE (один
    раз, с проверкой Bearer-токена устройства).
  - `POST /req/:id/reply` — приём результата от NSE, немедленное пробуждение
    ожидающего HTTP-запроса `/mcp` и удаление записи из RAM.
  - `POST /device/token` (опционально) — обновление APNs-токена и окружения
    (`sandbox` / `production`) из основного приложения Wimm.
- **Параметры APNs-запроса:**
  - `apns-push-type: alert`
  - `apns-priority: 10` (немедленная доставка)
  - `apns-expiration: <now + 15s>` (устаревший пуш не должен приходить после
    окончания звонка)
  - Payload:
    ```json
    {
      "aps": {
        "alert": { "title": "Wimm", "body": "Запрос к заметкам…" },
        "mutable-content": 1
      },
      "req_id": "<uuid>"
    }
    ```
  - В payload **нет `sound`** (чтобы не брякать и не перебивать звонок в
    наушниках) и **нет текста вопроса** (Apple видит только факт пробуждения).
- **Таймауты и очистка:**
  - Максимальное ожидание ответа от телефона: ~12–15 с (короче 30-секундного
    лимита NSE и таймаута MCP-клиента).
  - По завершении или таймауту запись `req_id` немедленно удаляется из RAM.
  - В логи Cloud Run пишутся только `req_id`, имя инструмента, статус и
    задержки в миллисекундах — **никогда** аргументы запроса и текст ответа.

### Компонент 2: iPhone (`WimmiOSApp` + `WimmNotificationService`)

#### Изменения в `WimmiOSApp`

- Переключатель в настройках «Удалённый поиск (MCP)» — **выключен по
  умолчанию**.
- Ввод URL шлюза и секрета устройства → сохранение секрета в общем Keychain
  Access Group с классом `kSecAttrAccessibleAfterFirstUnlock` (иначе NSE не
  сможет прочитать его при заблокированном экране).
- Запрос разрешения на уведомления (`UNUserNotificationCenter`) при включении
  функции и сохранение/отправка APNs device token из
  `didRegisterForRemoteNotificationsWithDeviceToken`.
- Периодическое обновление кэша поиска (`recall-v3.stream`) в `group.com.wimm.app`,
  чтобы NSE искал по готовому файлу за десятки миллисекунд, не обходя
  тысячи sidecar-ов с нуля.

#### Новый таргет `WimmNotificationService` (`UNNotificationServiceExtension`)

- Bundle ID: `com.micha.wimm.NotificationService`, встраивается в `WimmiOSApp`
  в `project.yml`.
- Entitlements: `com.apple.security.application-groups` (`group.com.wimm.app`)
  и общий Keychain Access Group. Никакого `com.apple.developer.usernotifications.filtering`
  не требуется: видимое уведомление используется как прозрачный аудит-след.
- Зависимости: только `WimmDomain` и `WimmInfrastructure` (минимальный бинарник).
- Алгоритм в `didReceive(_:withContentHandler:)`:
  1. Проверить наличие `req_id` в `userInfo`. Если это не MCP-пуш — сразу
     передать исходный контент в `contentHandler`.
  2. Проверить переключатель функции и `PrivateMode` в `SharedUserDefaults`.
     Если выключено или включён приватный режим — отправить на шлюз отказ
     (`{"error": "private_mode"}`) и завершить баннером «Wimm: поиск отклонён
     (приватный режим)».
  3. Забрать `{tool, args}` через `GET /req/{req_id}` (таймаут ~4 с).
  4. Выполнить строго read-only поиск в `group.com.wimm.app` (без записи
     sidecar-ов, без изменения кэша, без запуска CloudKit). Ограничить объём
     возвращаемого текста (например, ≤ 8 КБ по умолчанию, чтобы ответ был
     быстрым и компактным для голоса).
  5. Отправить результат в `POST /req/{req_id}/reply` (таймаут ~4 с).
  6. Обновить текст уведомления для истории, например:
     `«MCP: "стоматолог" → 2 фрагмента»` и вызвать `contentHandler`.
  7. В `serviceExtensionTimeWillExpire()` — отменить сетевые задачи и
     немедленно вызвать `contentHandler` с фолбэк-текстом.

## Безопасность, приватность и ограничения iOS

1. **Приватность данных.**
   - На шлюзе нет копии базы, индекса и логов содержимого.
   - APNs не получает ни текст запроса, ни найденные заметки.
   - Шлюз и модель (ChatGPT) видят только сам запрос и возвращённый фрагмент
     в объёме одного вызова.
   - В v1 открыты только read-only инструменты (`search_notes`, `recent_notes`,
     `get_note`); никаких инструментов записи (`create_note`, `mark_notes`).
2. **Два независимых контура авторизации.**
   - ChatGPT → шлюз: OAuth 2.0 или Bearer (зависит от требований ChatGPT
     Connectors, проверяется на Шаге 1).
   - iPhone NSE → шлюз: отдельный высокоэнтропийный Bearer-секрет в Keychain.
3. **Заблокированный экран (`NSFileProtection`).**
   - Если файлы библиотеки или `recall-v3.stream` на iPhone имеют защиту
     `NSFileProtectionComplete`, NSE не сможет их прочитать в кармане.
   - На этапе реализации нужно проверить фактический атрибут защиты файлов в
     `group.com.wimm.app` и убедиться, что кэш/файлы для чтения доступны в
     режиме `CompleteUntilFirstUserAuthentication` (стандартный компромисс
     Signal/WhatsApp).
4. **Настройки уведомлений и режим Focus.**
   - Если в iOS Settings полностью отключить уведомления для Wimm, система
     **не запустит NSE**.
   - Чтобы экран и наушники не отвлекали, достаточно оставить уведомления
     включёнными, но отключить «Баннеры» и «Звуки» (оставить только «Центр
     уведомлений»): NSE продолжит срабатывать, а в шторке останется лог
     вызовов.
   - В режиме Focus / «Не беспокоить» пуш с `mutable-content: 1` всё равно
     доставляется и запускает NSE.
5. **Разные APNs-окружения.**
   - Debug-сборки из Xcode (`aps-environment: development`) работают только с
     `api.sandbox.push.apple.com`; TestFlight / Release (`production`) —
     только с `api.push.apple.com`. Шлюз должен знать окружение текущего
     токена.
6. **Ограничение памяти 24 МБ и конкурентность.**
   - NSE не должен запускать пересборку кэша с нуля по всем файлам или
     копировать `raw + folded` целиком в heap.
   - Пока пользователь говорит в звонке, основное приложение Wimm может
     одновременно писать новую заметку или синхронизироваться по CloudKit;
     NSE открывает файлы строго read-only, а `recall-v3.stream` обновляется
     атомарной заменой файла (`rename`), чтобы NSE всегда видел либо старый,
     либо новый цельный срез.

## План реализации и проверки

### Шаг 1 — Проверка ChatGPT Voice + Cloud Run (без правок Wimm)

Цель: подтвердить саму возможность вызова внешнего MCP из голосового звонка
на iPhone и выяснить требования к протоколу и таймаутам.

1. Поднять на GCP Cloud Run минимальный MCP-сервер с одним инструментом
   `search_notes`, который делает искусственную задержку **3 секунды** и
   возвращает захардкоженную выдуманную заметку.
2. Подключить URL `https://<service>.run.app/mcp` в ChatGPT (зафиксировать,
   какую схему авторизации требует клиент: OAuth / Bearer).
3. Выключить Mac, позвонить Вике в ChatGPT на iPhone и задать вопрос,
   требующий `search_notes`.
4. **Критерий успеха:** Вика вызывает `search_notes` с iPhone без Mac, ждёт 3
   секунды без обрыва и отвечает по тексту заглушки. Если голосовой режим не
   вызывает кастомный MCP или таймаут слишком мал — остановиться и перейти к
   запасному варианту (голос прямо внутри Wimm через Realtime/Live API).

### Шаг 2 — Сквозной пуш-контур на реальном iPhone (с выдуманной заметкой)

Цель: проверить пробуждение NSE на заблокированном iPhone, задержки и память
без доступа к реальной базе.

1. Выпустить APNs Auth Key (`.p8`) в Apple Developer Portal, положить в
   секреты Cloud Run.
2. Добавить в Cloud Run отправку APNs и эндпоинты `GET /req/:id`,
   `POST /req/:id/reply`.
3. Добавить в `project.yml` таргет `WimmNotificationService`, в `WimmiOSApp` —
   получение APNs-токена и Keychain-секрета.
4. На этом шаге NSE ищет по **одной выдуманной тестовой заметке** в App Group.
5. Прогнать 10 запросов на реальном iPhone (экран заблокирован, Wimm выгружен,
   звонок в AirPods), замерить p50/p95 задержку и пиковую память NSE.

### Шаг 3 — Подключение реального поиска Wimm

Цель: заменить заглушку реальным поиском по `group.com.wimm.app`.

1. Реализовать low-memory read-only поиск поверх `mmap` файла
   `recall-v3.stream` (или потокового чтения) с бюджетом dirty RAM < 15 МБ и
   покрыть тестами на фиктивной библиотеке.
2. Обеспечить обновление `recall-v3.stream` на iPhone (при открытии приложения
   и после синхронизации) с атомарной заменой и корректным классом защиты
   `CompleteUntilFirstUserAuthentication`.
3. Подключить `search_notes`, `recent_notes`, `get_note` и проверку
   `PrivateMode`.
4. Проверить в реальном звонке с заблокированным экраном и при включённом
   `PrivateMode` (должен вернуться явный отказ, без утечки данных).

## Открытые вопросы (до начала кода)

1. **Стек Cloud Run шлюза (решено 2026-12-11):** выбран **Go** (стандартная
   библиотека без внешних зависимостей, один статический бинарник, минимальный
   холодный старт и нативный HTTP/2 для APNs). Заглушка Шага 1 реализована в
   `Services/WimmMCPRelay/` и готова к деплою на GCP Cloud Run.
2. **Авторизация ChatGPT Connectors:** требует ли текущий ChatGPT Custom MCP
   обязательный OAuth 2.0 flow (DCR / static client) или принимает простой
   Bearer / URL-секрет — проверяется прямо на Шаге 1.
3. **Объём инструментов в v1:** достаточно ли только заметок (`search_notes`,
   `recent_notes`, `get_note`) или сразу планировать и поиск по личному
   документу (`document_find`) из `SecretaryWorkspace/` (если на телефоне
   включён `Secretary_On_iPhone.md`).
