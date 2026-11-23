# Продолжение исследования скорости русской речи в Wimm (23 ноября 2026)

## Условия и опора

Все новые прогоны выполнены на том же **MacBook Air M1 (4P+4E, 8 ГБ, macOS 26.5.1, питание от сети)** на тех же двух русских текстах, что и в основной серии:

- Короткий: `Да, я слушаю.`
- Длинный: `Я сохранила заметку. Вечером мы сможем вернуться к разговору, проверить детали и выбрать следующий шаг.`
- Первое предложение отдельно: `Я сохранила заметку.`

Финальные сравнительные замеры CPU-движков запускались **строго последовательно** (один движок в отдельном процессе, без конкурирующих фоновых сборок и загрузок), с проверкой ненулевого сигнала в PCM и снятием пикового RSS (`resource.getrusage(RUSAGE_SELF).ru_maxrss`). Ранний параллельный прогон выявил заметную просадку скорости при конкуренции за P-ядра (например, `Kitten Pico INT8 t=2` замедлился с 85,9/243,5 мс до 187,0/512,7 мс), поэтому в таблицы включены только изолированные замеры.

## 1. Непроверенные режимы уже интегрированных движков

### Apple `AVSpeechSynthesizer`: переиспользование vs новый экземпляр на фразу

В Wimm есть два паттерна вызова системного голоса:
- `VikVoice` (`Apps/WimmStudio/Sources/WimmStudio/Conversation/VikVoice.swift`) хранит один `AVSpeechSynthesizer` и переиспользует его: прогретая `Милена compact` отдаёт первый ненулевой буфер за **7,9 / 9,9 мс** (полная генерация 22,6 / 61,2 мс).
- `AVPersonalDocumentSpeechSynthesizer` (`Sources/WimmDocumentUI/PersonalDocumentSpeech.swift`) создаёт **новый `AVSpeechSynthesizer()` на каждый абзац** (`speak(_:onFinish:)`).

Замер стендом `apple_fresh_bench.m` (14 последовательных запросов с новым `AVSpeechSynthesizer()` на каждый вызов):
- Запрос 0 (первый в процессе): setup 427,9 мс, первый ненулевой PCM **2231,1 мс**, готово 2263,6 мс.
- Последующие 14 запросов (`short` / `long`): setup **0,27–5,04 мс**, но первый ненулевой PCM **185,0–426,7 мс** (медиана `short` 273,5 мс, `long` 227,2 мс), полное завершение **207,1–641,5 мс**. Создание нового `AVSpeechSynthesizer` на каждую реплику даёт ~25× штраф к стартовой задержке.

### Supertonic-3 ONNX vs Core ML ANE

В `integrated.md` зафиксировано, что Core ML-веса Supertonic-3 в `FluidAudio` скомпилированы под `iOS 18` (`main<ios18>`), тогда как `WimmiOSApp` в `project.yml` имеет `deploymentTarget: "17.0"`. Проверены два пути ONNX Runtime (работает с iOS 15+):
1. **`sherpa-onnx` (`sherpa-onnx-supertonic-3-tts-int8-2026-05-11`, 139 МБ)**: библиотека загружает модель (10 спикеров, 44,1 кГц), но `sherpa-onnx 1.12.40` (`offline-tts-supertonic-impl.cc:249`) жёстко ограничивает список языков версией Supertonic-2 (`en, ko, es, pt, fr`) и отклоняет `ru`.
2. **Официальный `Supertone/supertonic-3` ONNX (~399 МБ FP32, `voice_styles/F4.json`, `speed=1.16`)**:
   - `CPUExecutionProvider`, `t=2` (быстрее `t=4` на данном графе):
     - 8 шагов: короткая **635,9 мс**, длинная **2027,0 мс** (6,41 с, RTF 0,316).
     - 4 шага: короткая **465,4 мс**, длинная **1458,1 мс** (RTF 0,228).
     - 2 шага: короткая **318,0 мс**, длинная **1028,7 мс** (RTF 0,161).
   - `CPUExecutionProvider`, `t=4`: 8 шагов **1013,4 / 3548,0 мс** (деградация из-за накладных расходов многопоточности на коротких тензорах).
   - `CoreMLExecutionProvider` через ORT фрагментирует графы на 35–134 CoreML-партиций (`GetCapability`: 182/403, 280/700, 690/1004, 120/162 узлов) и уходит в долгую компиляцию/простой.
   - **Вывод:** нативные бакетированные `.mlmodelc` на ANE (`NeuralSpeech` в FluidAudio: 89,3 / 278,7 мс на 8 шагах и 50,4 / 154,6 мс на 4 шагах) быстрее ONNX CPU примерно в **7,2–9,4×**.

### ZONOS3-Mini MLX в потоковом режиме (`stream: true, format: "pcm"`)

Тот же локальный MLX-сервер Wimm (голос `Ananya`, `language: "ru"`, 5 повторов после прогрева):
- Стриминг снижает TTFA (первый ненулевой float32 PCM-чанк) в **5–8×** по сравнению с буферизованным WAV (`zonosVoice.ts` использует `stream: false, format: "wav"`):
  - Короткая: TTFA **324,2 мс**, готово **874,4 мс** (аудио 1,87 с, RTF 0,468).
  - Длинная: TTFA **403,4 мс**, готово **2456,2 мс** (аудио 8,33 с, RTF 0,295).
- По-прежнему требует Mac с Python/MLX (~1 ГБ моделей) и не переносится на iPhone 14+.

## 2. Новые и перенастроенные движки на Mac M1 (изолированные прогоны)

На M1 4 производительности P-ядра + 4 E-ядра, поэтому переключение `threads=2` → `threads=4` для CPU-движков радикально меняет рейтинг:

| Движок и конфигурация | Потоки | Init, мс | Короткий (первый / готово), мс | Длинный (первый / готово), мс | Первое предл., мс | Аудио длин., с | RTF длин. | Пик RSS, МБ |
|---|---:|---:|---:|---:|---:|---:|---:|---:|
| **Piper Irina FP32** (`sherpa-onnx`, 22,05 кГц) | 4 | 460 | **61,9 / 62,0** | **61,7 / 267,8** | **64,3** | 7,07 | 0,0379 | 402 |
| **Kitten Pico Olga INT8** (24 кГц, 7,2M) | 4 | 838 | 70,9 / 70,9 | 185,9 / **185,9** | 80,4 | 7,50 | **0,0248** | **182** |
| Kitten Pico Olga INT8 | 2 | 1091 | 85,9 / 85,9 | 243,5 / 243,5 | — | 7,50 | 0,0325 | 180 |
| Kitten Pico Olga INT8 | 1 | 1060 | 126,5 / 126,5 | 387,0 / 387,0 | — | 7,50 | 0,0516 | 180 |
| **Silero v5_ru ONNX** (`silero-tts-onnx`, 48 кГц) | 4 | 1897 | 103,6 / 103,6 | 373,2 / 373,2 | 120,4 | 6,17 | 0,0604 | 814 |
| Silero v5_6_ru ONNX (`silero-tts-onnx`, 48 кГц) | 2 | 1969 | 131,0 / 131,0 | 406,4 / 406,4 | — | 6,09 | 0,0668 | 794 |
| **BlueV3-onnx INT8, 4 шага** (`polyg2p`, Maya, 44,1 кГц) | 4 | 620 | 143,2 / 143,2 | 403,5 / 403,5 | 163,2 | 6,97 | 0,0579 | 432 |
| **BlueV3-onnx INT8, 8 шагов** (`polyg2p`, Maya, 44,1 кГц) | 4 | 620 | 214,1 / 214,1 | 607,0 / 607,0 | 260,9 | 6,97 | 0,0871 | 430 |
| BlueV3-onnx FP32, 8 шагов | 4 | 847 | 346,2 / 346,2 | 1090,9 / 1090,9 | — | 6,97 | 0,1566 | 572 |
| **Kokoro-ru INT8** (`model_quantized.onnx`, Sveta, 24 кГц) | 4 | 7434 | 321,9 / 321,9 | 1173,2 / 1173,2 | — | 7,05 | 0,1664 | 1961 |
| Kokoro-ru FP32 (`model.onnx`) | 4 | 7819 | 570,5 / 570,5 | 2022,7 / 2022,7 | — | 7,03 | 0,2879 | 1803 |
| **TeraTTSv2** (distilled 8 шагов, `ru_f1`, `dictionary`, 44,1 кГц) | 4 | 3526 | 197,7 / 276,4 | 592,1 / 1344,2 | — | 7,02 | 0,1915 | 1687 |
| TeraTTSv2 (`full` ruaccent) | 4 | 5588 | 213,1 / 296,8 | 640,4 / 1457,2 | — | 7,02 | 0,2076 | 1992 |
| **VITS MMS-Rus** (`sherpa-onnx`, 16 кГц) | 4 | 879 | 761,9 / 944,6 | 644,8 / 3416,6 | — | 7,85 | 0,4351 | — |

### Ключевые технические наблюдения

1. **Почему FP32 vs INT8 ведут себя противоположно у Piper и BlueV3/Kokoro на Apple Silicon:**
   - У `Piper Irina` FP32 на CPU в ORT использует Accelerate/AMX-ядра для свёрток VITS, тогда как динамический INT8 упирается в менее эффективные пути (`1269 мс` на 4 потоках против `267,8 мс` у FP32). У `sherpa-onnx` файл `vits-piper-ru_RU-irina-medium-fp16` вообще не загружается (`Cast_1` float16/float mismatch).
   - У `BlueV3-onnx` (`vector_estimator.int8.onnx`, 66 МБ против 257 МБ FP32) и `Kokoro-ru` (`model_quantized.onnx`, 138 МБ против 326 МБ FP32) квантованный `MatMulInteger` на Apple Silicon M1 оказался в **1,7–1,8× быстрее** FP32 и сэкономил 142 МБ RAM у BlueV3.
2. **Узкое место потокового вокодера в flow-matching моделях (`TeraTTSv2`):**
   - `TeraTTSv2` стримит вокодер по 4 кадра, но 8-шаговый диффузионный сэмплер сначала генерирует латент всей фразы, поэтому первый чанк длинной фразы приходит только на 592–640 мс, а пиковая память достигает 1,69–1,99 ГБ.
3. **Разделение G2P и инференса в `Kokoro-ru`:**
   - На прогретой модели сам `RuG2P` (RUAccent ONNX + модифицированный `espeak-data`) занимает всего **1,3–16,9 мс**, но загрузка моделей `ruaccent` + `rupostagger` раздувает `init` до ~7,5 с и память до ~1,96 ГБ. Основное время генерации — сам граф Kokoro на CPU (1,17 с INT8 / 2,02 с FP32 на 4 потоках). Без конвертации в Core ML ANE (по аналогии с `KokoroAne` в FluidAudio, который даёт 3–11× RTF на английском) CPU-версия медленнее Supertonic, Kitten, Piper и Silero.
4. **Чистота русского фронтенда без GPLv3:**
   - Из проверенных быстрых нейросетей **eSpeak NG (GPLv3)** используют Piper, Kitten Pico и Kokoro-ru.
   - **Не используют eSpeak NG**: Apple системный TTS, Supertonic-3 (Unicode-индексатор), **BlueV3-onnx** (`polyg2p` на Rust под Apache-2.0 + таблицы ударений/ё RUAccent под MIT, но веса вокодера — OpenRAIL-M) и **Silero ONNX** (собственный ONNX-стек ударений/омографов, но лицензия **CC BY-NC-SA 4.0 — некоммерческая**).
   - Проверенный **RHVoice** (`louderpages/Apple-RHVoice`) поддерживает iOS 16+ / macOS 13.2+, использует параметрический HTS-синтез (доневральное качество) и лицензирован под GPLv2/GPLv3.

## 3. Совместимость с iPhone 14+ (A16 Bionic, iOS 17+ / iOS 18+)

| Движок | Мин. iOS в SDK / весах | Размер на диске (RU) | Русский фронтенд на iOS | Лицензия (код / веса / G2P) | Вердикт для iPhone 14+ |
|---|---|---|---|---|---|
| **Apple `AVSpeechSynthesizer`** | iOS 13+ | 0 МБ (в ОС) | Встроен | Системный API | Готов сразу; переиспользовать синтезатор (не пересоздавать на фразу) |
| **Supertonic-3 Core ML (FluidAudio)** | **iOS 18+** (веса `main<ios18>`) | ~164 МиБ (`int4`) | Встроен в Swift (`Supertonic3UnicodeProcessor`) | Apache-2.0 / BigScience OpenRAIL-M | Уже в `WimmCore`; лучший нейросетевой вариант для iPhone 14+ на iOS 18+ |
| **Supertonic-3 ONNX** | iOS 15+ (`onnxruntime-swift`) | 139 МБ (int8) / 399 МБ (fp32) | Простой Unicode-индексатор | MIT / OpenRAIL-M | Работает на iOS 17, но в ~7× медленнее Core ML ANE; `sherpa-onnx` пока блокирует `ru` |
| **Piper Irina FP32 (`sherpa-onnx`)** | **iOS 15+** (`sherpa-onnx` SPM) | ~78 МиБ | Встроен (`piper_phonemize`) | Apache-2.0 / ? (неизвестная лицензия датасета Irina) / **GPLv3** (eSpeak) | Нативный Swift-путь для iOS 17+ готов; быстрый (`62/268 мс` на M1, `t=4`), но нужна проверка лицензий |
| **Kitten Pico Olga INT8** | iOS 15+ (`onnxruntime-swift`) | **~10 МБ** | Нужен порт `phonemize_v1` + **eSpeak NG** | Apache-2.0 / Apache-2.0 / **GPLv3** | Самый лёгкий по RAM (182 МБ) и весу, очень быстрый, но нет готового русского iOS SDK |
| **BlueV3-onnx INT8** | iOS 15+ (`onnxruntime-swift` + `ExampleiOSApp`) | ~200 МБ (`int8` VE + FP32 декодер) | Нужна кросс-компиляция Rust-крейта `polyg2p` под `aarch64-apple-ios` | MIT + **Apache-2.0 (`polyg2p`)** / OpenRAIL-M | Реальный кандидат без eSpeak NG, если нужен flow-matching на iOS 17 |
| **Silero v5_ru ONNX** | iOS 15+ (`onnxruntime-swift`) | ~298 МБ (с stress/ngram) | Нужен порт Python-фронтенда (`silero_onnx`) | **CC BY-NC-SA 4.0** (некоммерческая) | Быстрый и качественный 48 кГц, но ~800 МБ RAM и запрет коммерческого использования |
| **Kokoro-ru INT8 / TeraTTSv2** | iOS 15+ | 140–400+ МБ (+RUAccent) | Тяжёлый `ruaccent` | OpenRAIL | ~1,8–2,0 ГБ пикового RSS на Mac — высокий риск jetsam и медленно без Core ML |

## 4. Сохранённые образцы речи (длинный текст)

- [Silero v5_ru (`xenia`)](samples/silero-v5_ru-xenia.wav)
- [Silero v5_6_ru (`xenia`)](samples/silero-v5_6_ru-xenia.wav)
- [BlueV3 INT8, 8 шагов (`maya`)](samples/bluev3-maya-ru-int8-steps8.wav)
- [BlueV3 INT8, 4 шага (`maya`)](samples/bluev3-maya-ru-int8-steps4.wav)
- [Kokoro-ru (`sveta`)](samples/kokoro-ru-sveta.wav)
- [TeraTTSv2 (`ru_f1`)](samples/teratts-v2-ru_f1.wav)
- [Supertonic-3 ONNX (`F4`, 8 шагов)](samples/supertonic3-onnx-f4.wav)
- [VITS MMS-Rus](samples/vits-mms-rus.wav)
