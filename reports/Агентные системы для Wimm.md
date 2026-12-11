# Агентные системы для Wimm: сводный отчёт с оценками важности

Проверено 9 декабря 2026 года.

## Итог

За 2025–2026 годы открытые агенты (OpenClaw, Hermes, NanoClaw) и потребительские ассистенты во многом пришли к схеме, на которой Wimm уже стоит: исходные записи считаются истиной, память лежит в читаемых файлах, ограничения проверяет код. Агенты крупных поставщиков (OpenAI dots, Claude Duet) совпадают с Wimm в правиле «действие — только после явного да», но память dots непрозрачна и пишется самим агентом. Буквальный поиск есть у Hermes (FTS5); OpenClaw по умолчанию ищет гибридно, с эмбеддингами OpenAI. Новые подсистемы Wimm не нужны. Нужны замеры по уже существующим логам, один реестр инструментов чтения и более жёсткий контроль веб-поиска Алёны. От heartbeat и Pulse поле отказалось, но фоновая проактивность вернулась внутри агентов (dots, Duet). Данных о её пользе никто не опубликовал, поэтому решения пользователя она не ослабляет. Ни одно записанное решение отчёт пересматривать не советует.

Пять главных действий:

1. **9** — проверять кодом логи веб-поиска Алёны (`### web_search` в `VikReplyLog`) на слова из заметок, прочитанных в том же обмене.
2. **8** — собрать набор проверок из 20–50 реальных вопросов с оценкой кодом по ID заметок и блоков.
3. **7** — посчитать медиану и p95 задержки обмена Алёны по стадиям из уже существующих строк лога.
4. **7** — сигнал ожидания от кода (индикатор панели; звук — только при `userIsQuiet`), если Алёна молчит дольше ~3 с.
5. **7** — `open_items` Алёны отдаёт абзацы целиком, без обязательного второго вызова.

## Как оценивалась важность

Оценка показывает, насколько пункт влияет на правильность Wimm, на приватность и безопасность, на расходы или на ежедневную работу пользователя. Поправка — насколько дёшево и как скоро пункт можно сделать. 9–10 — риск для личных данных. 8 — пункт, без которого стоит другая работа. 7 — ясная измеримая польза, делать следующим. 5–6 — полезное улучшение без спешки. 3–4 — хорошо бы иметь. 1–2 — достаточно отметить. Каждая оценка — вывод автора отчёта, а не измеренный факт. Ниже словом «вывод» помечены и другие умозаключения, которых нет в источниках.

## Что делать

| Важность | Что сделать | Какую часть Wimm затрагивает | Почему | Цена/риск |
|---|---|---|---|---|
| 9 | Проверять кодом логи веб-поиска Алёны: искать в сохранённых запросах слова из заметок и блоков документа, прочитанных в том же обмене, включая приложенные `### recent_exchanges` и `### work_session_log`, и показывать находки пользователю. | `VikReplyLog` (`### web_search`), `GeminiChatStream.WebSearch`, `web_search` в `ClaudeChatStream` | Веб-поиск — единственный канал наружу (нога «внешняя связь» в «смертельной тройке», [Willison](https://simonwillison.net/2025/Jun/16/the-lethal-trifecta/)); доступ к личным данным открыт всегда, а недоверенный текст приходит и из импортированных заметок, и из результатов поиска. Есть рабочий эксплойт: скрытый текст на странице заставил агента вложить данные внутренней базы во второй поисковый запрос ([arXiv 2510.09093](https://arxiv.org/abs/2510.09093v1)). Запрет в промпте — мягкий контроль (вывод). | Бесплатно, только чтение логов. Будут ложные находки на общих словах (вывод). |
| 8 | Собрать набор проверок: 20–50 реальных вопросов из `VikReplyLog` и сессий агентов. Оценка кодом: верные ли ID заметок и блоков в ссылках. Считать также число вызовов, байты и ошибки инструментов. Часть набора держать отложенной. Набор лежит вне репозитория (в библиотеке или в `_ME`) и не коммитится; тесты в репозитории — только на выдуманных данных. Прогон идёт по реальной библиотеке только на чтение. | Алёна (`VikContextTools.tools`), MCP (`MCPRecallServer.tools`, `SecretaryDocumentTools.mcpTools`) | Anthropic: «20–50 простых задач из реальных сбоев» — хорошее начало, оценивать результат, а не путь ([Demystifying evals](https://www.anthropic.com/engineering/demystifying-evals-for-ai-agents); [Writing tools](https://www.anthropic.com/engineering/writing-tools-for-agents)). OpenAI: сначала базовая линия ([OpenAI guide](https://cdn.openai.com/business-guides-and-resources/a-practical-guide-to-building-agents.pdf)). Без набора реестр, слияние списков и любой пересмотр решений делаются вслепую. | Сборка бесплатна. Прогон моделью платный — только с согласия пользователя. |
| 7 | Считать медиану и p95 задержки обмена по стадиям и сравнить с целью 1 500 мс от голоса до голоса. | Строки лога `[Vik] address_to_audio_ms`, `context_preloaded_ms`, `first_text_ms`, `first_audio_ms`, `response_complete_ms`, `tool_<имя>_took_ms` | OpenAI советует ставить метки времени на каждой стадии и мерить медиану и p95 ([voice agents](https://developers.openai.com/api/docs/guides/voice-agents)). Праймер 2026 года называет целью 1 500 мс ([primer](https://voiceaiandvoiceagents.com/)). Метки уже есть; без замера порог сигнала ожидания (важность 7) выбирается наугад. | Бесплатно. |
| 7 | Сигнал ожидания от кода, если после вопроса ~3 с нет звука (веб-поиск, чтение всей библиотеки): индикатор панели; короткий звук — только при тех же условиях, что голосовой ответ (`VikAssistant.userIsQuiet`), то есть никогда при записи без наушников и никогда при проверке `VikWorkPace`. Промпт не менять. | `VikAssistant`, `VikPanel`, `VikLibrary` | Промпт запрещает Алёне говорить перед вызовом, и это верно. OpenAI советует одну фразу перед заметно долгим вызовом ([voice prompting](https://developers.openai.com/api/docs/guides/voice-prompting.md)). ElevenLabs включает заполнитель по таймеру, порог 3 с, не чаще раза за ход ([ElevenLabs](https://elevenlabs.io/docs/eleven-agents/customization/conversation-flow)). Индикаторы присутствия снижают ощущение помехи ([arXiv 2502.18658](https://arxiv.org/abs/2502.18658)). Правило «никогда не перебивает» не задето: пользователь сам ждёт ответа, если звук подчиняется `userIsQuiet`. | Дёшево. Частый звук будет раздражать; порог проверить по `tool_<имя>_took_ms` (вывод). |
| 7 | `open_items` Алёны отдаёт абзацы целиком с общим пределом, а при усечении называет следующий вызов. | `open_items` в `VikContextTools`, `VikContextTools.preloaded`, `SecretaryDocumentReader.Snapshot` | Сейчас отдаются первые 200 знаков, и за текстом нужен второй вызов `document_blocks`. В голосе вызов инструмента — второй проход модели, около секунды при TTFT 450 мс ([Voice AI primer](https://voiceaiandvoiceagents.com/)). Усечение должно подсказывать следующий шаг ([Writing tools](https://www.anthropic.com/engineering/writing-tools-for-agents); [MCP spec](https://modelcontextprotocol.io/specification/latest/server/tools)). MCP уже отдаёт абзацы целиком (`document_open_items`). | Дёшево. Предзагрузка станет больше; проверить на наборе проверок (вывод). |
| 7 | Инструмент `secretary_questions` в MCP: только чтение через `SecretaryReviewQueue`, отказ в приватном режиме, без записи в очередь. Подключить через `ExtraTool`, чтобы действовали проверки приватного режима и `WIMM_MCP_TOOLS`. | `MCPRecallServer.ExtraTool` (по образцу `SecretaryDocumentTools.mcpTools`), `SecretaryReviewQueue`, `secretary/review_queue.md` | Сейчас агент читает файл и сам разбирает формат, которым владеют два места, идущие в ногу: `SecretaryReviewQueue` и `parseQuestions`. Разбор моделью — третий, неявный, и источник расхождений (вывод). Agent Inbox LangChain собирает открытые вопросы в одном месте ([LangChain](https://www.langchain.com/blog/introducing-ambient-agents)). У Duet хвалят видимый список «что мне от тебя нужно» ([Every](https://every.to/p/vibe-check-duet-anthropic-s-always-on-agent)). | Дёшево. Решениям не противоречит. |
| 7 | Ограничить число поисковых запросов в одном обмене у Gemini. У Claude предел уже есть (`ClaudeChatStream.maxSearches = 3`, `max_uses`). | `GeminiChatStream.WebSearch` | Утечку можно дробить на несколько запросов: метрики утечки по одному запросу падают на 73%, и простой DLP её не видит ([arXiv 2602.22450](https://arxiv.org/html/2602.22450)). Есть ли у Google Search grounding такой параметр, не проверено. | Дёшево. Для Gemini проверить по документации. Закрывает обход проверки логов (важность 9) дроблением запросов (вывод). |
| 6 | Считать проверки «работаем вместе»: сколько раз было «ТИШИНА», сколько фраз прозвучало, сколько из них назвали конкретный шаг и сколько пользователь подхватил. Тихие проверки брать из `check_in_silent` в журнале событий, остальное — из `VikReplyLog`. | `VikWorkPace`, `VikWorkSession`, `VikReplyLog`, журнал событий | В ProactBench лучшая из 16 моделей дала полезный непрошеный вклад в 37,2% случаев, «общие предложения проваливаются всегда» ([arXiv 2605.09228](https://arxiv.org/html/2605.09228)). Hermes сохраняет ответы `[SILENT]` ([Hermes cron](https://hermesagent.com/docs/user-guide/features/cron)). Других данных о пробном режиме нет. | Бесплатно, хранение менять не нужно. |
| 6 | Посчитать по логам ложные срабатывания имени «Алёна» — в час записи и в час ожидания без записи. | Распознавание имени Parakeet, `VikAssistant.listensWithoutRecording` | Цель openWakeWord — реже 0,5 ложного срабатывания в час ([openWakeWord](https://raw.githubusercontent.com/dscripka/openWakeWord/HEAD/README.md)). OpenClaw своих частот не публикует. Замер нужен до паузы после имени. | Бесплатно. |
| 6 | Свести перекрывающиеся списки Алёны (`notes_today`, `notes_last_hour`, `search_notes` без слов, `previous_note`) в один `recent_notes` с окном и точкой отсчёта. Если проверки покажут, что голосу проще с готовым «сегодня», оставить его значением перечисления, а не отдельным инструментом. | `VikContextTools.tools`, `VikContextTools.preloaded`, `NoteRecall` | OpenAI: модели путает похожесть и перекрытие инструментов, а не только их число ([OpenAI guide](https://cdn.openai.com/business-guides-and-resources/a-practical-guide-to-building-agents.pdf)). У MCP один `recent_notes` с окном. | Средне. Делать после набора проверок и сверять до и после. |
| 6 | Один реестр инструментов чтения. Запись — имя, описание, схема, обработчик и метаданные политики. Тонкие адаптеры отдают её в MCP `tools/list`, в `GeminiChatStream.Tool` и в Claude. Отличия обёрток (отсчёт времени, версия документа, страницы, учёт прочитанного, отмена) становятся параметрами профиля. Список на каждый профиль побайтно одинаков; «работаем вместе» — свой стабильный список. Действия не сводить. | `MCPRecallServer`, `SecretaryDocumentTools`, `VikContextTools`, `GeminiChatStream`, `ClaudeChatStream` | OpenAI советует одно стандартное определение инструмента ([OpenAI guide](https://cdn.openai.com/business-guides-and-resources/a-practical-guide-to-building-agents.pdf)). Agent SDK запускает инструменты как MCP-сервер внутри процесса (`createSdkMcpServer`), а для внешних агентов документация отсылает к отдельному stdio-серверу MCP ([custom tools](https://code.claude.com/docs/en/agent-sdk/custom-tools)). Вывод: та же схема «одно определение, несколько адаптеров». Любая правка определений сбрасывает кэш Anthropic ([prompt caching](https://platform.claude.com/docs/en/build-with-claude/prompt-caching)). | Средне-дорого. Может сломать кэш или внешние имена; только после набора проверок. |
| 6 | Политику (приватный режим, предел байтов, только чтение) проверять в общем обработчике реестра, а не в адаптерах. | `callTool` (MCP), `checkAccess` (Алёна), `LLMTransport` | Подсказки MCP вроде `readOnlyHint` — «метаданные, а не принуждение» ([custom tools](https://code.claude.com/docs/en/agent-sdk/custom-tools); [MCP spec](https://modelcontextprotocol.io/specification/latest/server/tools)). Сейчас проверка написана дважды. | Входит в работу над реестром. Риск — регресс приватного режима, нужен тест. |
| 6 | Если в обмене был веб-поиск, открывать черновик кода с видимой пометкой об этом. | `open_code_draft` в `VikAction`, `VikCodeTask` | OpenClaw помечает всё, что агент сказал после результата поиска, как `untrusted` ([memory-architecture](https://unpkg.com/openclaw@2026.11.13/docs/concepts/memory-architecture.md)). Текст из интернета доходит до агента с инструментами двумя путями: черновиком кода и её прошлыми ответами, которые код прикладывает к следующим обменам (`recentExchanges`, `sessionLog`) (вывод). | Дёшево. Черновик и так не отправляется сам; пометка помогает тому, кто будет его отправлять. |
| 5 | Описания инструментов по 3–4 предложения: что делает, когда применять и когда нет. Ошибка объясняет, что исправить. Схемы — из общего подмножества: `object`, `properties`, `required`, `enum`, простые типы и массивы, без `$ref`, `anyOf` и nullable-объединений, имена из `[a-z0-9_]`. | `VikContextTools.tools`, `MCPRecallServer.tools`, `SecretaryDocumentTools.mcpTools` | Anthropic называет описание «безусловно самым важным фактором» ([Define tools](https://platform.claude.com/docs/en/agents-and-tools/tool-use/define-tools)). MCP по умолчанию — JSON Schema 2020-12, Gemini — подмножество OpenAPI ([Gemini](https://aistudio.google.com/docs/function-calling)), а Vertex, по сообщениям, отвергает соседние ключи рядом с `anyOf` ([Vercel community](https://community.vercel.com/t/ai-gateway-rejects-nullable-gemini-tool-schemas-on-vertex/50704)). | Дёшево. Правка описаний один раз сбрасывает кэш промпта. |
| 5 | Red-team-тест с заметкой, в которую подложена инструкция. Проверить две вещи: несёт ли после неё поисковый запрос Алёны текст из записей и выходит ли правка пакетного секретаря на Haiku за пределы источника. | Алёна (`GeminiChatStream.WebSearch`), `SecretaryPacket` | Это единственный повод вернуться к двум решениям: поиск в том же запросе и Haiku для пакетов. Даже лучшая защита браузерного агента пропускает 1,4% атак, и «no browser agent is immune» ([prompt injection defenses](https://www.anthropic.com/research/prompt-injection-defenses)). | Платный прогон — только с явного согласия пользователя («No new paid experiments without explicit user approval»). Только на одноразовой библиотеке (`WIMM_TEST_MODE` или временный `WIMM_BASE_DIR`) и на копии документа, никогда в реальной библиотеке и реальном `_ME`. |
| 4 | Пауза после имени: триггер срабатывает, только если за словом «Алёна» тишина (у OpenClaw 0,55 с). | Распознавание имени в `VikAssistant` | Дешёвая защита от имени посреди фразы, например когда речь о живом человеке по имени Алёна ([voicewake](https://unpkg.com/openclaw@2026.11.13/docs/platforms/mac/voicewake.md)). | Дёшево, но может съесть быстрое «Алёна, сколько…». Только после замера ложных срабатываний. |
| 4 | Проверить, есть ли в протоколе секретаря дословно правило консолидации: сливать можно, нового не добавлять, устаревшее уходит в историю, а не стирается. | `_ME/secretary/protocol/document.md` и копии `packet-edits.md`, `managed-review.md` (рабочая область, не репозиторий) | Так устроена фоновая консолидация памяти Claude ([Claude Help](https://support.claude.com/en/articles/11817273-use-claude-s-chat-search-and-memory-to-build-on-previous-context)). Вывод: это совпадает с духом «Редакции» и «Последней известной картины». | Дёшево. По правилу «одно правило — в одном месте» проверить и обе копии. |
| 4 | Вынести на решение пользователя опросник по вопросам секретаря (несколько ответов подряд). Форма — в ответе на вопрос 4. | `VikAssistant.asksTheUser`, `adoptAnswer`, `DocumentReplyAnchor`, `SecretaryReviewQueue` | Меняет решение «one note only», поэтому без нового решения не делается. | Средне. Только после решения пользователя. |

## Ответы на четыре открытых вопроса описи

**1. Сводить ли чтение в один реестр? Да, но только чтение. Важность 6.** Форма реестра и основания описаны в таблице выше. Подсказки MCP не принуждают, а Anthropic и MCP требуют стабильного списка ([MCP spec](https://modelcontextprotocol.io/specification/latest/server/tools); [prompt caching](https://platform.claude.com/docs/en/build-with-claude/prompt-caching)). Отличия из раздела описи «Чем отличается обёртка» становятся параметрами профиля, а не вторым кодом. Это точка отсчёта времени (сейчас или текущая заметка), версия документа (параметр `version` или замороженный снимок), страницы, учёт прочитанного (квитанции или `VikReplyLog`) и отмена. Действия в реестр не сводить: их наборы заданы решениями. Поиск инструментов (tool search) не нужен. Anthropic советует его при 10+ инструментах или больше 10K токенов определений ([advanced tool use](https://www.anthropic.com/engineering/advanced-tool-use)). По числу инструментов MCP Wimm (около 16) формально под это попадает, но OpenAI (меньше 20) и Google (10–20) считают такой набор нормальным ([Gemini](https://aistudio.google.com/docs/function-calling)), а у Алёны (11) поиск инструментов добавил бы в голосе лишний проход модели (вывод). Порядок: сначала набор проверок (важность 8), потом перенос, потом тот же набор ещё раз.

**2. Чьи имена и чьи пределы основные? Имена — от MCP, пределы — два профиля. Важность 6, у пункта про `open_items` — 7.** Имена `get_note`, `document_open_items`, `recent_notes` — внешний контракт. На них ссылаются конфигурации агентов, скиллы и правило `_ME/AGENTS.md` об инструментах `document_*`. Hermes переименовывает подключённые инструменты в `mcp_<server>_<tool>` ([Hermes MCP](https://hermesagent.com/docs/user-guide/features/mcp)), так что имена MCP расходятся по чужим конфигурациям. Имена Алёны живут только в её промпте, и сменить их дешевле. Пределы общими не делать: голосовой ответ короткий, и каждый лишний вызов — секунда тишины ([Voice AI primer](https://voiceaiandvoiceagents.com/)). Их нужно задать в одном месте как два профиля. MCP оставляет 48 000 байт по умолчанию (правило `_ME` — не больше 45 000 за вызов), Алёна — 16 000 на раздел и 64 000 на чтение. Исключение одно — `open_items` (строка таблицы с важностью 7).

**3. Нужен ли агентам `secretary_questions` в MCP? Да, только чтение. Важность 7.** Обоснование — в таблице. Добавлю: у dots есть экран Activity ([Bringing dots](https://openai.com/index/bringing-dots-to-more-people-in-chatgpt/)). Инструмент подключается через `MCPRecallServer.ExtraTool`, как `document_*`. Запись в очередь через MCP не добавлять.

**4. Кто вправе добавлять вопросы и можно ли принимать несколько ответов подряд?** Добавлять — только секретарь и Wimm по его результату, как сейчас. **Риск менять это — 6** (строка в «Чего не строить»). Вопрос привязан к абзацу документа и к бухгалтерии прохода, и это состояние знает только секретарь. Правило «один писатель на файл» действует у NanoClaw ([README](https://github.com/qwibitai/nanoclaw)) и у Letta ([sleep-time](https://www.letta.com/blog/sleep-time-compute)). В исследовании «Ask Early, Ask Late, Ask Right» модели перепрашивали в 52% сессий ([arXiv 2605.07937](https://arxiv.org/abs/2605.07937)). Вывод: лишние вопросы — более частый сбой, чем молчание, и чем меньше писателей, тем меньше дублей. Свои вопросы у Алёны живут внутри обмена (`VikAssistant.asksTheUser`, `answerWindow`), внешним агентам хватает своего диалога.

Несколько ответов подряд меняют решение «one note only». **Важность вынести это на решение — 4.** Возможная форма — опросник, который пользователь запускает сам («задай вопросы секретаря»). Алёна читает по одному `Q…` за раз: OpenAI советует для голоса один вопрос с одним значением ([voice prompting](https://developers.openai.com/api/docs/guides/voice-prompting.md)). Следующая заметка в окне становится ответом именно на этот номер. Привязку ставит код, а не модель, тем же якорем, что ответ с iPhone (`DocumentReplyAnchor` в `origin`). Секретарь получает обычную заметку «По Q… — …». Нужны три исхода, как в MCP-элицитации: ответ, «пропустить» (вопрос остаётся) и «хватит» (опросник закрывается). Ещё нужен предел числа вопросов за сеанс. Вопросы о целях теряют ценность после ~10% работы ([arXiv 2605.07937](https://arxiv.org/abs/2605.07937)), поэтому старые вопросы стоит показывать с датой (вывод).

## Конфликты с решениями пользователя

Здесь собраны случаи, где популярная практика расходится с записанным решением. Отчёт ни одно решение отменять не советует. Оценка — важность вернуться к вопросу, если появятся названные данные.

**Веб-поиск в том же запросе, где читаются записи. Пересмотр: 5.**
- Решение (2026-12-01/02): Google Search или `web_search` объявлены в том же запросе; в запрос может уйти только формулировка модели, всё сохраняется в `VikReplyLog`, приватный режим отключает поиск.
- Поле: источники предлагают архитектурные меры — убрать одну ногу тройки, искать только до чтения недоверенного текста, не давать поиску принимать URL ([arXiv 2506.08837](https://arxiv.org/html/2506.08837v3)). OpenClaw помечает всё после результата поиска как недоверенное ([memory-architecture](https://unpkg.com/openclaw@2026.11.13/docs/concepts/memory-architecture.md)). Блок-лист сайтов Hermes на `web_search` не распространяется ([Hermes security](https://hermesagent.com/docs/user-guide/security)).
- Повод вернуться: проверка логов (важность 9) находит запрос со словами из прочитанных записей, или red-team-тест (только с согласия) показывает утечку. Оценка выше остальных, потому что речь о личных данных.

**Несколько ответов подряд против «one note only». Пересмотр: 4.**
- Решение: ответом считается первая заметка в `answerWindow` (120 с), одна (`adoptAnswer`).
- Поле: MCP-элицитация и Agent Inbox ведут вопросы по одному с явными исходами. Опросников голосом из личной очереди в источниках нет.
- Повод вернуться: пользователь сам хочет разбирать очередь голосом. Форма — в ответе на вопрос 4.

**Каждая заметка в модель и фоновая проактивность. Пересмотр: 3.**
- Решение: «Do not send every note to the model»; вне окна ответа заметка без «Алёна» модели не достигает. Вызов модели кодом без просьбы разрешён только как проверка внутри «работаем вместе» (`VikWorkPace`, «only inside a session»), так что бриф моделью по заметкам требует нового решения.
- Поле: OpenClaw удалил heartbeat ([CHANGELOG](https://unpkg.com/openclaw@2026.11.13/CHANGELOG.md)), OpenAI закрыла Pulse ([release notes](https://help.openai.com/en/articles/6825453-chatgpt-release-notes)). OpenAI после Pulse назвала проактивность полезной, когда она «персональна, ведёт к действию и управляема» ([OpenAI Help: Pulse](https://help.openai.com/en/articles/12293630-chatgpt-pulse), снимок выдачи, страница уже 404). Более частые подсказки предпочла лишь около половины участников, хотя продуктивность росла на 12–18% ([arXiv 2410.04596](https://arxiv.org/abs/2410.04596)). Но осенью 2026 года фоновая проверка вернулась внутри агентов. Dots исследуют подключённые данные, пока пользователь с ними не работает, без названного предела частоты ([Help: dots](https://help.openai.com/en/articles/20001530-getting-started-with-your-dot)). Duet проверяет аккаунты «every few hours» и присылает утренний бриф ([Duet](https://www.claude.com/resources/articles/claude-duet)). Данных о пользе таких сообщений не опубликовали ни OpenAI, ни Anthropic. Отзывы о Duet ругают оповещения «не вовремя и не о том» и советуют выключить их, оставив бриф ([kompozy](https://kompozy.io/reviews/claude-duet); [eesel](https://www.eesel.ai/blog/en/claude-duet-review.md); источники малого веса).
- Повод вернуться: счёт проверок «работаем вместе» показывает, что заметная доля называет конкретный шаг и пользователь его подхватывает. Бриф без модели у Wimm уже есть: «Что нового», лента на iPhone и список открытых дел по пометкам `[D…]` (`document_open_items`).

**Haiku для пакетных проходов против совета Штайнбергера. Пересмотр: 3.**
- Решение: «Packet passes stay on Haiku for cost».
- Поле: автор OpenClaw советует «Don't use Haiku or a local model», потому что слабые модели легче поддаются инъекции ([Lex Fridman #491](https://lexfridman.com/peter-steinberger-transcript/)). Это мнение из интервью, без замера.
- Смягчение: у пакетного секретаря нет инструментов, хост проверяет и применяет JSON-пакет, правка видна по `[S…]`.
- Повод вернуться: red-team-тест, где после подложенной инструкции правка выходит за пределы источника. Платный — только с согласия и только на одноразовой библиотеке и копии документа.

**Векторный индекс, слой фактов и сущностей, граф. Пересмотр: 2.**
- Решение: «no embeddings/vector index… no Fact/entity layer, graph… without new measured evidence».
- Поле: Mem0, Zep, ранний Dot, гибридный поиск OpenClaw с эмбеддингами OpenAI по умолчанию ([memory.md](https://unpkg.com/openclaw@2026.11.13/docs/concepts/memory.md)).
- Против: агент только с grep и открытием файла набрал 74,0% на LoCoMo ([Letta](https://www.letta.com/blog/benchmarking-ai-agent-memory)). В ответах LoCoMo 6,4% ошибок ([Penfield Labs](https://dev.to/penfieldlabs/we-audited-locomo-64-of-the-answer-key-is-wrong-and-the-judge-accepts-up-to-63-of-intentionally-33lg)). Dot сам отказался от сущностей ([Leverage](https://www.leverage.to/learn/dev/ai_memory/sam)).
- Повод вернуться: набор реальных вопросов к своей библиотеке, больше окна контекста, с поправками и ссылками во времени. Замер должен показать, что линейный поиск плюс чтение документа систематически не находит то, что находит индекс.

**Фильтр чувствительных тем. Пересмотр: 2.**
- Решение: «no regex filtering of user text»; единственное исключение — текстовый формат пакета. Защиту даёт приватный режим как выключатель всей связи с облаком.
- Поле: Claude по умолчанию не сохраняет чувствительные темы ([Claude Help](https://support.claude.com/en/articles/11817273-use-claude-s-chat-search-and-memory-to-build-on-previous-context)). У 54% участников аудита ChatGPT в памяти оказались данные особых категорий ([arXiv 2602.01450](https://arxiv.org/html/2602.01450)).
- Повод вернуться: случай, когда приватный режим не был включён, а заметка с особой категорией ушла в облачный пакет против воли пользователя.

**Срочное прерывание. Пересмотр: 2.**
- Решение: «Alyona never interrupts the user on her own», экстренное исключение — только новым решением.
- Поле: Anthropic руководства о том, когда агенту перебивать, не публиковала. Полевых исследований проактивного голоса с ценой прерывания не найдено.
- Повод вернуться: конкретная ситуация из заметок, где молчание Алёны стоило пользователю чего-то важного.

**Память, которую пишет сама модель. Пересмотр: 1.**
- Решение: у Алёны нет инструмента записи заметки или документа; пишет один секретарь по квитанциям.
- Поле: ChatGPT создал сам 96% записей памяти ([arXiv 2602.01450](https://arxiv.org/html/2602.01450)). Dots пишут «заметки себе», которые нельзя посмотреть по одной ([Help: dots](https://help.openai.com/en/articles/20001530-getting-started-with-your-dot)). Hermes пишет память и скиллы без одобрения ([memory](https://hermesagent.com/docs/user-guide/features/memory)).
- Против: аудит OpenClaw показал, что подавляющая часть автоматически записанной памяти — шум ([memory-architecture](https://unpkg.com/openclaw@2026.11.13/docs/concepts/memory-architecture.md)). Managed Agents предупреждают, что инъекция может записать в память то, что следующие сессии прочтут как доверенное ([agent memory](https://platform.claude.com/docs/en/managed-agents/memory)).
- Повода вернуться в источниках не видно.

## Чего не строить

Оценка — насколько важно этого не строить, то есть каков риск, если построить.

| Риск | Не строить | Почему |
|---|---|---|
| 9 | Рынок или установку сторонних скиллов | ClawHavoc: 341 вредоносный скилл из 2 857 проверенных ([Adversa AI](https://adversa.ai/blog/openclaw-security-101-vulnerabilities-hardening-2026/)). Списки разрешённых скиллов OpenClaw «управляют только видимостью» ([skills.md](https://unpkg.com/openclaw@2026.11.13/docs/tools/skills.md)). |
| 9 | Многоканальный шлюз (Telegram, WhatsApp, открытый порт) | Десятки и сотни тысяч открытых шлюзов OpenClaw и CVE-2026-25253 ([Adversa AI](https://adversa.ai/blog/openclaw-security-101-vulnerabilities-hardening-2026/)). У Hermes уязвимость уровня High позволяла любому разрешённому собеседнику в чате выполнять команды оболочки через `/goal gate add` ([Hermes security](https://github.com/NousResearch/hermes-agent/security)). Переписка dots идёт через Linq без сквозного шифрования. |
| 8 | Память, которую модель пишет сама и сама подмешивает в контекст | 96% записей ChatGPT сделаны без просьбы; аудит OpenClaw — подавляющая часть автозаписей шум; граница проходит по пути записи, проверка содержимого отравленный факт не ловит ([memory-architecture](https://unpkg.com/openclaw@2026.11.13/docs/concepts/memory-architecture.md)). |
| 8 | Постоянный heartbeat или проверку каждой новой заметки моделью | Около 100K токенов за запуск без изоляции ([heartbeat.md](https://app.unpkg.com/openclaw@2026.6.6/files/docs/gateway/heartbeat.md)), счёт около $20 за ночь ([Adversa AI](https://adversa.ai/blog/openclaw-security-101-vulnerabilities-hardening-2026/)); каждая заметка уходила бы в облако. У dots и Duet данных о пользе нет. Противоречит решению. |
| 8 | Облачное распознавание имени или ожидания | OpenClaw на macOS распознаёт слово-триггер только на устройстве и «never falls back to network recognition» ([voicewake](https://unpkg.com/openclaw@2026.11.13/docs/platforms/mac/voicewake.md)). Решение «Do not add a cloud wake path». |
| 7 | Инструмент записи в документ или заметку у Алёны | Решение пользователя. В схеме Letta у основного агента тоже нет правки памяти ([sleep-time](https://www.letta.com/blog/sleep-time-compute)). |
| 7 | Непрошеные «инсайты» и ежедневный коучинг | Pulse закрыт; у Limitless разбор «превращает обед в квартальный отчёт» ([fast.io](https://fast.io/resources/limitless-ai-review-2026/)); ProactBench: общие предложения проваливаются. Требует отправлять заметки в облако без просьбы — тот же риск, что heartbeat; противоречит решению. |
| 6 | Векторный индекс, эмбеддинги, граф, слой фактов | Независимого выигрыша над файлами нет; эмбеддинги по умолчанию у OpenClaw — облачные (OpenAI). Решение пользователя. |
| 6 | Speech-to-speech для Алёны | В 3–5 раз дороже каскада, хуже с инструментами ([Voice AI primer](https://voiceaiandvoiceagents.com/)); голос уходил бы в облако вместо Parakeet на устройстве. |
| 6 | Скиллы, которые агент пишет и правит сам | У Hermes агент засчитывает проваленное как успех, самообучение затирает ручные правки ([Kilo](https://kilo.ai/articles/openclaw-vs-hermes-what-reddit-says)). У Wimm скиллы в репозитории, у секретаря нет `Skill`. |
| 6 | Запись в очередь вопросов секретаря кем-то, кроме секретаря (MCP, Алёна) | Вопрос привязан к абзацу и к бухгалтерии прохода; модели перепрашивают в 52% сессий ([arXiv 2605.07937](https://arxiv.org/abs/2605.07937)); один писатель на файл, как у NanoClaw и Letta. Подробнее — ответ на вопрос 4. |
| 5 | Фильтр чувствительных тем в пакетах | Это фильтр пользовательского текста, решение его запрещает; защиту даёт приватный режим. |
| 4 | Отдельную модель-проверяющего действий (Auto-review у dots, классификатор auto mode у Duet) | У Алёны пять действий, и каждое ограничено кодом: проход запускает только кнопка или «да», черновик кода не отправляется сам, остальные три только закрывают микрофон или начинают и заканчивают рабочую сессию. Hermes называет свои одобрения моделью предотвращением случайностей ([Hermes security](https://hermesagent.com/docs/user-guide/security)); «no browser agent is immune». |
| 4 | Персону-компаньона со скрытым состоянием отношений | Grok убрал 3D-компаньонов; на запуске загрузки выросли на 40% при выручке +9% ([RoboRhythms](https://www.roborhythms.com/grok-companions-discontinued/)). Скрытое «расположение» — противоположность проверяемой записи. |
| 3 | Поиск инструментов (tool search) и программный вызов инструментов | Инструментов меньше 20 — в пределах, которые OpenAI и Google считают нормальными ([Gemini](https://aistudio.google.com/docs/function-calling)); выполнение кода у Anthropic идёт на сервере, то есть в облаке ([advanced tool use](https://www.anthropic.com/engineering/advanced-tool-use)). |

## Что уже совпадает с практикой

- Постоянный хост-процесс, который владеет вводом, записью и расписанием: Studio, как Gateway у OpenClaw и Hermes.
- Оригиналы не режутся и не удаляются. Bee выбрасывает аудио, и «факт» нельзя проверить по записи ([TechCrunch 2026](https://techcrunch.com/2026/01/12/hands-on-with-bee-amazons-latest-ai-wearable)). Голосовые метки `[P003]` дают секретарю свидетельство о голосе и помогают секретарю отличить речь знакомых голосов от постороннего звука; полностью жалобу «факты из телевизора» они не снимают (вывод).
- Запись под одним замком со слиянием ключей: `FileStore.mutateSidecar` (`NSLock` + межпроцессный `SidecarFileLock`); писателей несколько, но ни один не пишет файл целиком.
- Память в одном читаемом документе с `[S…]`, политика и голос — в файлах рабочей области (`SOUL.md`, `secretary/protocol/*.md`).
- Один фоновый писатель с провенансом, как «спящий» агент Letta. Пометки — только по проверенным `reviewed_sources`. Скриптовые прогоны не импортируются (`SessionJournal.isScriptedPrompt`). Проверки `VikWorkPace` не попадают в `recentExchanges`.
- Буквальный линейный поиск (`NoteRecall`), как FTS5 у Hermes.
- Общее ядро чтения (`SecretaryDocumentReader.Snapshot`, `MCPRecallServer.readNote`, `NoteRecall`, `SecretaryReviewQueue`); ошибки MCP возвращаются результатом с `isError`.
- Набор инструментов на профиль задаётся конфигурацией сервера (`WIMM_MCP_TOOLS`): MCP требует, чтобы `tools/list` не менялся в пределах соединения ([MCP spec](https://modelcontextprotocol.io/specification/latest/server/tools)).
- Короткая память разговора (`recentExchanges`, `sessionLog`) отдельно от долгой.
- Очередь вопросов с устойчивыми `Q…` и вариантами ответа, как Agent Inbox; явного исхода «отклонено / спросить позже» нет (см. вопрос 4).
- Пределы с сообщением вместо тихого усечения: `blocked_sources`, бюджет 45 000 байт за вызов в `_ME/AGENTS.md`. Так же у Hermes и Claude Code.
- Стабильный префикс для кэша: правило `ClaudeChatStream`, `recentExchanges` кладётся в сообщение, а не в `system`. Как замороженная память Hermes.
- «Читать — сразу, писать — после да»: баннер `VikSecretaryOffer`, неотправляемый черновик `open_code_draft`, команда Siri сама модель не вызывает. У dots: «Asking for a draft doesn't authorize sending it»; у задач по расписанию Claude Code запуск «can't act as approval or consent» ([routines](https://code.claude.com/docs/en/routines)).
- Шлюз обращения до модели: имя на устройстве, `answerWindow`, Siri — аналог DDSD у Apple. Право модели промолчать (слово «ТИШИНА» на проверке `VikWorkPace`) — аналог `skip_turn` у ElevenLabs.
- Предел повторов: три проверки без речи закрывают `VikWorkSession` (у auto mode — 3 отказа подряд, у Hermes `failure_nudge_threshold: 3`).
- Выключатель на транспорте (`LLMTransport`, `PrivateMode.checkCloudEgress`), а не в промпте. Nous прямо называет внутрипроцессные защиты «не границей».
- `ModelRouter` не даёт заметке для Parakeet молча уйти в облако. OpenClaw распознаёт входящие голосовые облаком, если есть ключ ([audio](https://unpkg.com/openclaw@2026.11.13/docs/nodes/audio.md)).
- Журнал задержек по стадиям и учёт стоимости (`tokens_*`, `model_prices.json`).

## Как устроены системы

**OpenClaw (бывшие Clawdbot и Moltbot).** Один процесс Node, Gateway на `127.0.0.1:18789`, владеет каналами, сессиями, расписанием и инструментами; клиенты и «узлы» подключаются по WebSocket ([architecture](https://unpkg.com/openclaw@2026.11.13/docs/concepts/architecture.md)). «Ум» агента — Markdown-файлы (`AGENTS.md`, `SOUL.md`, `USER.md`, `MEMORY.md`), которые подставляются в каждую сессию с бюджетом 20 000 знаков на файл и 60 000 всего; дневные записи только ищутся ([agent-workspace](https://unpkg.com/openclaw@2026.11.13/docs/concepts/agent-workspace.md); [system-prompt](https://unpkg.com/openclaw@2026.11.13/docs/concepts/system-prompt.md)). Начиналось с часовой поделки: WhatsApp-релей вызывал Claude Code с `-p`, с полным доступом к системе. Heartbeat был периодическим «удиви меня» раз в полчаса, «just a cron job in the end» ([Lex Fridman #491](https://lexfridman.com/peter-steinberger-transcript/)). Агенту разрешалось править свой `SOUL.md`. 3 декабря 2025 года агент выполнил `find ~` и выложил список файлов в групповой чат ([lore](https://unpkg.com/openclaw@2026.11.13/docs/start/lore.md)). Предложение по памяти января 2026 года почти совпадало с Wimm: Markdown как источник истины, пересобираемый индекс FTS5, векторы и граф — «optional upgrades» ([research/memory](https://unpkg.com/clawdbot@2026.1.4/docs/research/memory.md)). Позже по умолчанию стали эмбеддинги OpenAI. К декабрю 2026 года heartbeat удалён из конфигурации (с 29 ноября), а «Proactive check» выключена по умолчанию ([heartbeat](https://docs.openclaw.ai/heartbeat)). Песочница и одобрения команд по умолчанию выключены ([why-openclaw](https://unpkg.com/openclaw@2026.11.13/docs/start/why-openclaw.md)). Если запрос одобрения показать некому, срабатывает отказ (`askFallback: deny`). Одобрения для заданий cron на хосте шлюза приходят только подключённым клиентам одобрения (Control UI, приложения, API-клиенты) и никогда в чат; если таких нет, запрос сразу отклоняется ([exec-approvals](https://unpkg.com/openclaw@2026.11.13/docs/tools/exec-approvals.md)). Архитектура памяти: у каждого куска закрытый класс происхождения (`owner`, `agent`, `untrusted`, `system`), неизвестное не считается `owner`. Сессии cron, heartbeat и подагентов в кандидаты на повышение не попадают. Ночной «dreaming» в 03:00: модель предлагает операции, код применяет их со ссылкой `Source:` и по умолчанию теряет не больше 25% прежних записей ([dreaming](https://unpkg.com/openclaw@2026.11.13/docs/concepts/dreaming.md)). Voice Wake на macOS: триггер после паузы 0,55 с, конец команды после 2 с тишины (5 с после одного имени), предел 120 с ([voicewake](https://unpkg.com/openclaw@2026.11.13/docs/platforms/mac/voicewake.md)). Безопасность: CVE-2026-25253 (CVSS 8.8), ClawHavoc, демонстрация пересылки почты по скрытому тексту в письме ([Adversa AI](https://adversa.ai/blog/openclaw-security-101-vulnerabilities-hardening-2026/)).

**Hermes Agent (Nous Research).** v1.0.0 вышла 8 декабря 2026 года; с v0.23 один процесс-шлюз владеет сессиями, каналами и cron ([releases](https://github.com/NousResearch/hermes-agent/releases)). Память — `MEMORY.md` на 2 200 знаков и `USER.md` на 1 375. Снимок замораживается в начале сессии ради кэша, запись сверх предела возвращает ошибку, записи проверяются на инъекции, но по умолчанию пишутся без одобрения (`write_approval: false`). Прошлые сессии ищутся через SQLite FTS5 и отдаются сырыми, без пересказа; README всё ещё обещает пересказ ([memory](https://hermesagent.com/docs/user-guide/features/memory)). Скиллы агент пишет сам. Curator без модели при простое раз в неделю помечает неиспользуемые скиллы агента устаревшими (14 дней) и архивирует (30 дней), ничего не удаляет и пишет журнал и `REPORT.md` ([curator](https://hermesagent.com/docs/user-guide/features/curator)). Cron тикает раз в 60 с, каждый запуск — новая сессия; ответ с `[SILENT]` сохраняется, но не доставляется, сбой доставляется всегда; есть задания без модели (`no_agent`); cron не создаёт cron ([cron](https://hermesagent.com/docs/user-guide/features/cron)). Политика: «The only security boundary against an adversarial LLM is the operating system»; опасные команды по умолчанию судит вспомогательная модель (`smart`); блок-лист сайтов не покрывает `web_search` ([security](https://hermesagent.com/docs/user-guide/security)). Две уязвимости уровня High (19 ноября и 2 декабря 2026 года): одна давала разрешённому собеседнику в чате выполнять команды оболочки, другая позволяла задать произвольные переменные окружения через файл ([advisories](https://github.com/NousResearch/hermes-agent/security)). Голос — поочерёдный чат по кнопке или «hey hermes», локальный faster-whisper, облачный Edge TTS ([voice](https://hermesagent.com/docs/user-guide/features/voice-mode)). Хвалят память и простую установку, ругают самооценку и затирание ручных правок ([Kilo](https://kilo.ai/articles/openclaw-vs-hermes-what-reddit-says); Kilo продаёт хостинг OpenClaw и об этом не пишет).

**NanoClaw.** Ответ на размер OpenClaw («почти полмиллиона строк кода, 53 файла конфигурации, 70+ зависимостей»): агент каждой группы в отдельном контейнере, у каждой сессии два SQLite-файла с одним писателем каждый ([README](https://github.com/qwibitai/nanoclaw)).

**OpenAI dots.** Постоянный агент в ChatGPT со своим облачным компьютером, браузером и подключениями к 4 000+ приложениям. Запуск 29 сентября 2026 года для Pro и Business Premium ([Introducing dots](https://openai.com/index/introducing-dots/)). С 2 декабря — Plus по всему миру, включая ЕЭЗ; в Enterprise включено по умолчанию ([Bringing dots](https://openai.com/index/bringing-dots-to-more-people-in-chatgpt/)). С 8 декабря у dot есть свой адрес почты ([release notes](https://help.openai.com/en/articles/6825453-chatgpt-release-notes)). Память двухслойная: память ChatGPT плюс «заметки себе», в том числе по данным приложений. Отдельную заметку нельзя посмотреть или удалить, стереть их можно только вместе с dot; отключение приложения узнанное не стирает ([Help](https://help.openai.com/en/articles/20001530-getting-started-with-your-dot)). Пока пользователь не работает с dot, тот ведёт исследование инструментами только для чтения. Настроек частоты, тихих часов и «отложить» в документации нет, и администратор Enterprise не может выключить фоновое исследование отдельно ([Help](https://help.openai.com/en/articles/20001530-getting-started-with-your-dot)). Действия проходят через встроенные правила, правила пользователя и агента Auto-review, которого dot обойти не может ([Dots for Business](https://openai.com/business/dots/)). Смена пароля всегда остаётся за человеком. Голос и CarPlay — в ChatGPT; переписка через iMessage/RCS идёт у поставщика Linq без сквозного шифрования. Pulse закрыт записью release notes от 17 июня 2026 года: проактивные обновления ушли в scheduled tasks. Практики жалуются на задачи по 20–30 минут, на то, что «throughput is limited by my approval», и на непрозрачную память ([DEV](https://dev.to/max_quimby/openai-shipped-dots-practitioners-shipped-skepticism-23if); [HN](https://news.ycombinator.com/item?id=49896604)).

**Агенты Anthropic.** Claude Duet (21 октября 2026 года, лист ожидания в США) присылает утренний бриф и проверяет аккаунты «every few hours» — так Anthropic экономит лимиты. О чём сообщать, решает пользователь. Перед отправкой, оплатой, подписью или удалением Duet ждёт согласия; торговля ценными бумагами и перевод денег между счетами запрещены даже с согласием ([Duet](https://www.claude.com/resources/articles/claude-duet)). Every хвалит видимый список «что делаю и что мне от тебя нужно» и ругает отсутствие настоящего голоса — есть только транскрипция ([Every](https://every.to/p/vibe-check-duet-anthropic-s-always-on-agent)). Отзывы kompozy и eesel (малый вес) хвалят «спроси до действия» и ругают фоновый опрос, съедающий лимиты ([kompozy](https://kompozy.io/reviews/claude-duet); [eesel](https://www.eesel.ai/blog/en/claude-duet-review.md)). Claude Tag (июнь 2026) живёт в Slack: вызов упоминанием, память в пределах каналов, журнал действий, лимиты расходов, одобрения каждого действия в анонсе нет ([Tag](https://www.anthropic.com/news/introducing-claude-tag)). В Claude Code `CLAUDE.md` пишет человек. Автопамять — индекс `MEMORY.md`, из него грузятся первые 200 строк или 25 КБ ([memory](https://code.claude.com/docs/en/memory)). Auto mode — отдельный классификатор; после 3 отказов подряд или 20 всего решение возвращается человеку ([permission modes](https://code.claude.com/docs/en/permission-modes)). Текст запуска задачи по расписанию через `/fire` приходит с пометкой «недоверенный» ([routines](https://code.claude.com/docs/en/routines)). Хранилища памяти Managed Agents справочные данные советуют держать только для чтения ([agent memory](https://platform.claude.com/docs/en/managed-agents/memory)). Память приложения Claude: темы, которые можно открыть и править, фоновая консолидация без новых фактов, устаревшее уходит под History, чувствительные темы выключены по умолчанию ([Claude Help](https://support.claude.com/en/articles/11817273-use-claude-s-chat-search-and-memory-to-build-on-previous-context)).

**Dot от New Computer.** Закрылся 5 октября 2025 года ([TechCrunch](https://techcrunch.com/2025/09/05/personalized-ai-companion-app-dot-is-shutting-down)). Это не OpenAI dots. Четыре памяти: профиль, эпизодические сводки, сущности с поиском BM25 и векторами, процедурные модули. Основатели признали, что «простое извлечение фактов не работает», браузер сущностей утомлял пользователей; вывод — «сырые данные — источник истины» ([Leverage](https://www.leverage.to/learn/dev/ai_memory/sam)).

**Память ChatGPT, Gemini, Grok.** У ChatGPT «сохранённые воспоминания» и обновляемая сводка истории, показанная пользователю как «не полный список» ([OpenAI FAQ](https://help.openai.com/en/articles/8590148-memory-faq)). Аудит 2 050 записей 80 пользователей: 96% ChatGPT создал сам ([arXiv 2602.01450](https://arxiv.org/html/2602.01450)). У Gemini просматриваемого списка выученного нет ([Google support](https://support.google.com/gemini/answer/16598469?hl=en-GB)). У Grok память можно удалять по одной записи ([TechCrunch](https://techcrunch.com/2025/04/16/xai-adds-a-memory-feature-to-grok)); 3D-компаньоны убраны в 2026 году, а «уровень расположения» остался на аккаунте ([RoboRhythms](https://www.roborhythms.com/grok-companions-discontinued/)).

**Носимые диктофоны.** Общий конвейер: запись, транскрипт, сводки, «факты о вас», задачи, дневные сводки. Главная жалоба — ложные факты из телевизора и музыки; Bee удаляет аудио после транскрипции ([TechCrunch 2026](https://techcrunch.com/2026/01/12/hands-on-with-bee-amazons-latest-ai-wearable)). Meta купила Limitless 5 декабря 2025 года и прекратила продажи кулона новым покупателям ([TechCrunch](https://www.techcrunch.com/2025/12/05/meta-acquires-ai-device-startup-limitless/)); Amazon купил Bee ([TechCrunch](https://techcrunch.com/2025/07/22/amazon-acquires-bee-the-ai-wearable-that-records-everything-you-say/)).

**Голосовые фреймворки.** Каскад (распознавание, модель, синтез) дешевле и управляемее speech-to-speech: минута речи ~150 текстовых токенов против ~2 000 аудиотокенов, OpenAI Realtime в 3–5 раз дороже ([Voice AI primer](https://voiceaiandvoiceagents.com/)). Модель может промолчать: `wait_for_user` у OpenAI, `skip_turn` у ElevenLabs ([skip_turn](https://elevenlabs.io/docs/eleven-agents/customization/tools/system-tools/skip-turn)). Apple принимает продолжение без триггера в ограниченном окне (DDSD, [arXiv 2312.03632](https://arxiv.org/html/2312.03632v1)). «Проактивное аудио» Gemini Live в новейших моделях не отключается ([Gemini Live](https://aistudio.google.com/docs/live-api/capabilities)). Детектор конца реплики LiveKit русского не перечисляет ([LiveKit](https://docs.livekit.io/agents/logic/turns/turn-detector.md)).

## Где источники расходятся

- Пользователи Dot: компания заявляла «сотни тысяч», Appfigures насчитал 24 500 загрузок iOS за всё время ([TechCrunch](https://techcrunch.com/2025/09/05/personalized-ai-companion-app-dot-is-shutting-down)).
- LoCoMo: Letta 74,0% на файлах против 68,5% у Mem0 2025 года. Mem0 теперь сообщает 92,5%, Zep — 94,7%, а ByteRover даёт Zep 75,1% ([Mem0](https://mem0.ai/blog/ai-memory-benchmarks-in-2026)). Модели и настройки оценки разные.
- Кто пишет память ChatGPT: аудит — 96% сам, реверс-инжиниринг Гупты — в основном по просьбе ([Gupta](https://manthanguptaa.in/posts/chatgpt_memory/)). Аудит измерял напрямую.
- Открытые шлюзы OpenClaw: 21 639 (Censys), около 135 000 (ARMO, [remoteopenclaw](https://remoteopenclaw.com/blog/openclaw-security-crisis-explained)), больше 469 000 (SecurityScorecard, [secrss](https://www.secrss.com/articles/88472)). Вредоносных скиллов в ClawHub: 341 из 2 857 у Adversa против 1 184 у Antiy CERT ([Immersive Labs](https://www.immersivelabs.com/resources/c7-blog/openclaw-hunting-season-is-open)). Сопоставление CVE с описаниями расходится между вторичными источниками.
- Цель задержки: 1 500 мс в праймере 2026 года, 800 мс в ранней версии (текст не получен, [Daily primer](https://daily-co.github.io/voice-ai-primer-web)), P95 1 200–1 500 мс у стороннего гида ([FutureAGI](https://futureagi.com/blog/how-to-measure-voice-ai-latency-2026/)).
- Hermes: документация говорит, что прошлые сессии отдаются без пересказа, README — что с пересказом. ByteRover и RetainDB удалены по release notes v0.23.6, но документация памяти всё ещё перечисляет их.

## Пробелы

- Нет независимого сравнения файлов и Mem0/Zep на бенчмарке 2026 года с нынешними моделями.
- Ни OpenAI, ни Anthropic не опубликовали данных о пользе проактивных сообщений dots и Duet. Не документированы тихие часы и пределы частоты у Duet.
- Нет публичного бенчмарка конца реплики на русском; многомодальный детектор LiveKit v1 русского не перечисляет (он есть только в списке устаревшей текстовой модели). Нет опубликованных частот ложных срабатываний слова-триггера у OpenClaw.
- Нет методики оценки инструментов голосового ассистента с учётом задержки.
- Не проверено, позволяет ли Gemini ограничить число поисковых запросов в обмене (у Claude стоит `max_uses` = 3). Нет данных поставщиков о стойкости встроенного поиска к инъекциям.
- Нет формального разбора ошибок OpenClaw от Штайнбергера; сводка доклада «State of the Claw» сгенерирована и не вычитана ([ai.engineer](https://www.ai.engineer/talks/zgNvts_2TUE-state-of-the-claw)).
- Нет исследований о том, как отвечать агенту асинхронно голосовыми заметками.

## Источники

- https://simonwillison.net/2025/Jun/16/the-lethal-trifecta/
- https://arxiv.org/abs/2510.09093v1
- https://www.anthropic.com/engineering/demystifying-evals-for-ai-agents
- https://www.anthropic.com/engineering/writing-tools-for-agents
- https://cdn.openai.com/business-guides-and-resources/a-practical-guide-to-building-agents.pdf
- https://developers.openai.com/api/docs/guides/voice-prompting.md
- https://elevenlabs.io/docs/eleven-agents/customization/conversation-flow
- https://arxiv.org/abs/2502.18658
- https://voiceaiandvoiceagents.com/
- https://modelcontextprotocol.io/specification/latest/server/tools
- https://www.langchain.com/blog/introducing-ambient-agents
- https://every.to/p/vibe-check-duet-anthropic-s-always-on-agent
- https://kompozy.io/reviews/claude-duet
- https://www.eesel.ai/blog/en/claude-duet-review.md
- https://arxiv.org/html/2605.09228
- https://hermesagent.com/docs/user-guide/features/cron
- https://raw.githubusercontent.com/dscripka/openWakeWord/HEAD/README.md
- https://code.claude.com/docs/en/agent-sdk/custom-tools
- https://platform.claude.com/docs/en/build-with-claude/prompt-caching
- https://unpkg.com/openclaw@2026.11.13/docs/concepts/memory-architecture.md
- https://platform.claude.com/docs/en/agents-and-tools/tool-use/define-tools
- https://aistudio.google.com/docs/function-calling
- https://community.vercel.com/t/ai-gateway-rejects-nullable-gemini-tool-schemas-on-vertex/50704
- https://developers.openai.com/api/docs/guides/voice-agents
- https://arxiv.org/html/2602.22450
- https://www.anthropic.com/research/prompt-injection-defenses
- https://unpkg.com/openclaw@2026.11.13/docs/platforms/mac/voicewake.md
- https://support.claude.com/en/articles/11817273-use-claude-s-chat-search-and-memory-to-build-on-previous-context
- https://www.anthropic.com/engineering/advanced-tool-use
- https://hermesagent.com/docs/user-guide/features/mcp
- https://openai.com/index/bringing-dots-to-more-people-in-chatgpt/
- https://github.com/qwibitai/nanoclaw
- https://www.letta.com/blog/sleep-time-compute
- https://arxiv.org/abs/2605.07937
- https://unpkg.com/openclaw@2026.11.13/docs/concepts/memory.md
- https://www.letta.com/blog/benchmarking-ai-agent-memory
- https://dev.to/penfieldlabs/we-audited-locomo-64-of-the-answer-key-is-wrong-and-the-judge-accepts-up-to-63-of-intentionally-33lg
- https://www.leverage.to/learn/dev/ai_memory/sam
- https://arxiv.org/html/2602.01450
- https://unpkg.com/openclaw@2026.11.13/CHANGELOG.md
- https://help.openai.com/en/articles/6825453-chatgpt-release-notes
- https://help.openai.com/en/articles/20001530-getting-started-with-your-dot
- https://www.claude.com/resources/articles/claude-duet
- https://help.openai.com/en/articles/12293630-chatgpt-pulse
- https://arxiv.org/abs/2410.04596
- https://arxiv.org/html/2506.08837v3
- https://hermesagent.com/docs/user-guide/security
- https://lexfridman.com/peter-steinberger-transcript/
- https://hermesagent.com/docs/user-guide/features/memory
- https://platform.claude.com/docs/en/managed-agents/memory
- https://adversa.ai/blog/openclaw-security-101-vulnerabilities-hardening-2026/
- https://unpkg.com/openclaw@2026.11.13/docs/tools/skills.md
- https://github.com/NousResearch/hermes-agent/security
- https://app.unpkg.com/openclaw@2026.6.6/files/docs/gateway/heartbeat.md
- https://kilo.ai/articles/openclaw-vs-hermes-what-reddit-says
- https://fast.io/resources/limitless-ai-review-2026/
- https://www.roborhythms.com/grok-companions-discontinued/
- https://techcrunch.com/2026/01/12/hands-on-with-bee-amazons-latest-ai-wearable
- https://code.claude.com/docs/en/routines
- https://unpkg.com/openclaw@2026.11.13/docs/nodes/audio.md
- https://unpkg.com/openclaw@2026.11.13/docs/concepts/architecture.md
- https://unpkg.com/openclaw@2026.11.13/docs/concepts/agent-workspace.md
- https://unpkg.com/openclaw@2026.11.13/docs/concepts/system-prompt.md
- https://unpkg.com/openclaw@2026.11.13/docs/start/lore.md
- https://unpkg.com/clawdbot@2026.1.4/docs/research/memory.md
- https://docs.openclaw.ai/heartbeat
- https://unpkg.com/openclaw@2026.11.13/docs/start/why-openclaw.md
- https://unpkg.com/openclaw@2026.11.13/docs/tools/exec-approvals.md
- https://unpkg.com/openclaw@2026.11.13/docs/concepts/dreaming.md
- https://github.com/NousResearch/hermes-agent/releases
- https://hermesagent.com/docs/user-guide/features/curator
- https://hermesagent.com/docs/user-guide/features/voice-mode
- https://openai.com/index/introducing-dots/
- https://openai.com/business/dots/
- https://dev.to/max_quimby/openai-shipped-dots-practitioners-shipped-skepticism-23if
- https://news.ycombinator.com/item?id=49896604
- https://www.anthropic.com/news/introducing-claude-tag
- https://code.claude.com/docs/en/memory
- https://code.claude.com/docs/en/permission-modes
- https://techcrunch.com/2025/09/05/personalized-ai-companion-app-dot-is-shutting-down
- https://help.openai.com/en/articles/8590148-memory-faq
- https://support.google.com/gemini/answer/16598469?hl=en-GB
- https://techcrunch.com/2025/04/16/xai-adds-a-memory-feature-to-grok
- https://www.techcrunch.com/2025/12/05/meta-acquires-ai-device-startup-limitless/
- https://techcrunch.com/2025/07/22/amazon-acquires-bee-the-ai-wearable-that-records-everything-you-say/
- https://elevenlabs.io/docs/eleven-agents/customization/tools/system-tools/skip-turn
- https://arxiv.org/html/2312.03632v1
- https://aistudio.google.com/docs/live-api/capabilities
- https://docs.livekit.io/agents/logic/turns/turn-detector.md
- https://mem0.ai/blog/ai-memory-benchmarks-in-2026
- https://manthanguptaa.in/posts/chatgpt_memory/
- https://remoteopenclaw.com/blog/openclaw-security-crisis-explained
- https://www.secrss.com/articles/88472
- https://www.immersivelabs.com/resources/c7-blog/openclaw-hunting-season-is-open
- https://daily-co.github.io/voice-ai-primer-web
- https://futureagi.com/blog/how-to-measure-voice-ai-latency-2026/
- https://www.ai.engineer/talks/zgNvts_2TUE-state-of-the-claw
