# Как ускорить русскую речь в Wimm

**Для немедленного ответа на Mac M1+ и iPhone 14+ (включая iOS 17) я бы оставил системный голос Apple с одним переиспользуемым `AVSpeechSynthesizer`, а для нейросетевого голоса на Mac и iPhone 14+ с iOS 18+ — уже встроенный Supertonic-3 Core ML на 4 шагах (или `Piper Irina FP32` / `Kitten Pico INT8` на 4 потоках CPU, если нужна поддержка iOS 17 и нативное исполнение на CPU).**

Основная серия замеров прошла **21 ноября 2026 года** и была расширена **23 ноября 2026 года** на том же **MacBook Air M1 (8 ГБ, macOS 26.5.1)** — добавлены перебор потоков (4 P-ядра), потоковый режим Zonos, пересоздание синтезатора Apple на каждую реплику, ONNX-путь Supertonic-3, а также новые русские движки (`Silero v5_ru / v5_6_ru ONNX`, `BlueV3-onnx`, `Kokoro-ru ONNX`, `TeraTTSv2`, `VITS MMS-Rus`). Поддержка iPhone 14+ (A16, iOS 17+/18+) проверена по deployment target в `Package.swift` / `project.yml`, манифестам весов и опубликованным iOS-сборкам. [Замеры Apple](<../research_notes/Скорость русской речи в Wimm/apple.md>) · [Замеры Supertonic и Zonos](<../research_notes/Скорость русской речи в Wimm/integrated.md>) · [Замеры альтернатив](<../research_notes/Скорость русской речи в Wimm/alternatives.md>) · [Продолжение 23 ноября](<../research_notes/Скорость русской речи в Wimm/continuation_2026-11-23.md>)

## Как быстро появляется речь (все протестированные методы на Mac M1)

Каждый движок получил два одинаковых текста: «Да, я слушаю.» и «Я сохранила заметку. Вечером мы сможем вернуться к разговору, проверить детали и выбрать следующий шаг.» В таблице — медианы прогретых запросов. **Первый буфер** означает доступные приложению аудиоданные с ненулевым сигналом, **Готово** — окончание генерации всей реплики (до очереди плеера/динамика). В продолжении 23 ноября все CPU-замеры выполнены строго последовательно в отдельных процессах без конкурирующих фоновых задач. [Стенд Apple](<../research_notes/Скорость русской речи в Wimm/apple-bench.m>) · [Стенд Supertonic](<../research_notes/Скорость русской речи в Wimm/supertonic.swift>) · [Стенд Zonos](<../research_notes/Скорость русской речи в Wimm/zonos_benchmark.py>) · [Стенд альтернатив](<../research_notes/Скорость русской речи в Wimm/alternative_bench.py>)

| Движок и режим | Где / потоки | Короткий, первый / готово, мс | Длинный, первый / готово, мс | Длительность длинного аудио, с | RTF длинной | Пик RSS, МБ |
|---|---|---:|---:|---:|---:|---:|
| eSpeak NG, ru (формантный) | CPU, 1 | 0,10 / 0,88 | 0,09 / **5,2** | 5,55 | 0,0009 | — |
| Apple, Милена compact (повторно используемый) | ОС | **7,9** / 22,6 | **9,9** / 61,2 | 6,49 | 0,0094 | — |
| Supertonic F4 Core ML, **2 шага** (int4)¹ | ANE | 28,8 / 28,8 | 94,9 / 94,9 | 6,57 | 0,0144 | — |
| Supertonic F4 Core ML, **4 шага** (int4) | ANE | 50,4 / 50,4 | 154,6 / 154,6 | 6,57 | 0,0235 | — |
| **Kitten Pico, Olga INT8** | CPU, **4** | 70,9 / 70,9 | 185,9 / **185,9** | 7,50 | **0,0248** | **182** |
| **Piper, Irina FP32** (`sherpa-onnx`) | CPU, **4** | **61,9** / 62,0 | **61,7** / 267,8 | 7,07 | 0,0379 | 402 |
| Kitten Pico, Olga INT8 | CPU, 2 | 85,9 / 85,9 | 243,5 / 243,5 | 7,50 | 0,0325 | 180 |
| Supertonic F4 Core ML, **штатные 8 шагов** (int4) | ANE | 89,3 / 89,3 | 278,7 / 278,7 | 6,57 | 0,0424 | — |
| Kitten Pico, Olga INT4 | CPU, 2 | 102,2 / 102,2 | 282,2 / 282,3 | 7,50 | 0,0376 | — |
| Apple, Милена compact (новый `AVSpeechSynthesizer` на вызов) | ОС | 273,5 / 315,6 | 227,2 / 302,4 | 6,49 | 0,0466 | — |
| **Silero v5_ru ONNX** (`silero-tts-onnx`, 48 кГц) | CPU, **4** | 103,6 / 103,6 | 373,2 / 373,2 | 6,17 | 0,0604 | 814 |
| **BlueV3-onnx INT8, 4 шага** (`polyg2p`, Maya) | CPU, **4** | 143,2 / 143,2 | 403,5 / 403,5 | 6,97 | 0,0579 | 432 |
| **Silero v5_6_ru ONNX** (`silero-tts-onnx`, 48 кГц) | CPU, 2 | 131,0 / 131,0 | 406,4 / 406,4 | 6,09 | 0,0668 | 794 |
| Piper, Irina FP32 | CPU, 2 | 99,6 / 100,1 | 95,0 / 433,7 | 7,04 | 0,0620 | — |
| **BlueV3-onnx INT8, 8 шагов** (`polyg2p`, Maya) | CPU, **4** | 214,1 / 214,1 | 607,0 / 607,0 | 6,97 | 0,0871 | 430 |
| **Supertonic-3 ONNX FP32**, 2 шага (F4) | CPU, 2 | 318,0 / 318,0 | 1028,7 / 1028,7 | 6,41 | 0,1605 | — |
| BlueV3-onnx FP32, 8 шагов | CPU, 4 | 346,2 / 346,2 | 1090,9 / 1090,9 | 6,97 | 0,1566 | 572 |
| **Kokoro-ru INT8** (`model_quantized.onnx`, Sveta) | CPU, **4** | 321,9 / 321,9 | 1173,2 / 1173,2 | 7,05 | 0,1664 | 1961 |
| Piper, Irina INT8 | CPU, 4 | 275,3 / 275,4 | 279,0 / 1269,3 | 7,20 | 0,1764 | — |
| **TeraTTSv2** (distilled 8 шагов, `dictionary`, `ru_f1`) | CPU, **4** | 197,7 / 276,4 | 592,1 / 1344,2 | 7,02 | 0,1915 | 1687 |
| Supertonic-3 ONNX FP32, 4 шага (F4) | CPU, 2 | 465,4 / 465,4 | 1458,1 / 1458,1 | 6,41 | 0,2275 | — |
| TeraTTSv2 (distilled 8 шагов, `full` ruaccent) | CPU, 4 | 213,1 / 296,8 | 640,4 / 1457,2 | 7,02 | 0,2076 | 1992 |
| Kokoro-ru FP32 (`model.onnx`, Sveta) | CPU, 4 | 570,5 / 570,5 | 2022,7 / 2022,7 | 7,03 | 0,2879 | 1803 |
| Supertonic-3 ONNX FP32, 8 шага (F4) | CPU, 2 | 635,9 / 635,9 | 2027,0 / 2027,0 | 6,41 | 0,3163 | — |
| **ZONOS3-Mini MLX, стриминг** (`stream: true, pcm`) | GPU/MLX | 324,2 / 874,4 | 403,4 / 2456,2 | 8,33 | 0,2949 | — |
| ZONOS3-Mini MLX, режим Wimm (`stream: false, wav`) | GPU/MLX | 1680 / 1680 | 3160 / 3160 | 8,40 | 0,3762 | — |
| VITS MMS-Rus (`sherpa-onnx`, 16 кГц) | CPU, 4 | 761,9 / 944,6 | 644,8 / 3416,6 | 7,85 | 0,4351 | — |

¹ *Внимание:* у 2-шагового Supertonic F4 в 3 из 5 длинных прогонов Float-пик превысил ±1,0 (до 1,232), что даёт риск клиппинга в PCM16; на 4 и 8 шагах перегрузки не было. Темп у Милены — 0,5; у Supertonic F4 — 1,16 (как у Алёны в Studio); у остальных нейросетей — 1,0.

### Почему результаты распределяются именно так

- **Число потоков на Apple M1 (4 P-ядра + 4 E-ядра):** для большинства CPU-графов переход с 2 на 4 потока ускоряет генерацию на 25–40 % (`Piper FP32`: 433,7 → 267,8 мс; `Kitten Pico INT8`: 243,5 → 185,9 мс; `BlueV3 INT8 8 шагов`: 829,9 → 607,0 мс). Исключение — `Supertonic-3 ONNX`, где на 4 потоках накладные расходы синхронизации на мелких тензорах замедляют инференс (3,55 с против 2,03 с при 2 потоках).
- **Почему INT8 ускоряет не всех:** на Apple Silicon ORT ускоряет FP32-свёртки VITS через Accelerate/AMX, поэтому у `Piper Irina` INT8 в ~4,7× медленнее FP32 (1269 против 268 мс на 4 потоках; а `fp16`-архив `sherpa-onnx` вообще падает при загрузке с ошибкой `Cast_1`). Напротив, в `BlueV3` и `Kokoro-ru` квантование `MatMul` в INT8 даёт ускорение в **1,7–1,8×** и заметно экономит память.
- **Ловушка пересоздания `AVSpeechSynthesizer` в Wimm:** в `VikVoice.swift` используется один прогретый `AVSpeechSynthesizer` (7,9 / 9,9 мс до первого звука), тогда как в [`PersonalDocumentSpeech.swift`](../Sources/WimmDocumentUI/PersonalDocumentSpeech.swift#L314) на каждый абзац создаётся новый `AVSpeechSynthesizer()`. Это добавляет ~220–270 мс скрытого прогрева на каждый абзац (медиана 273,5 мс на короткой и 227,2 мс на длинной фразе).
- **Потоковый ZONOS3-Mini:** переключение `zonosVoice.ts` с `stream: false, format: "wav"` на `stream: true, format: "pcm"` сокращает время до первого звука на Mac с **1,68–3,16 с до 0,32–0,40 с** (в 5–8×), но движок остаётся Mac-only (Python/MLX, ~1 ГБ весов).
- **Core ML ANE против ONNX для Supertonic-3:** официальный ONNX-граф `Supertone/supertonic-3` на CPU работает в **7,2–9,4× медленнее**, чем бакетированный Core ML ANE в `FluidAudio`, а `CoreMLExecutionProvider` внутри ONNX Runtime дробит графы на 35–134 фрагмента и деградирует. При этом готовая сборка `sherpa-onnx-supertonic-3-tts-int8` на версии 1.12.40 отклоняет `"ru"` жёсткой проверкой списка языков от Supertonic-2.

## Сколько выигрывает голос на первом предложении

При подаче первого предложения («Я сохранила заметку.») отдельно на M1 (или при потоковой разбивке по предложениям, как уже делает Алёна в [`VikAssistant.swift`](../Apps/WimmStudio/Sources/WimmStudio/Conversation/VikAssistant.swift)):

| Движок | Потоки / устройство | Первое предложение, мс | Длительность, с |
|---|---|---:|---:|
| Supertonic F4 Core ML, 2 шага | ANE | **29,8** | 1,61 |
| Supertonic F4 Core ML, 4 шага | ANE | **59,7** | 1,61 |
| Piper Irina FP32 (`sherpa-onnx`) | CPU, 4 | **64,3** | 1,61 |
| Kitten Pico Olga INT8 | CPU, 4 | **80,4** | 2,60 |
| Supertonic F4 Core ML, 8 шагов | ANE | 94,5 | 1,61 |
| Silero v5_ru ONNX | CPU, 4 | 120,4 | 1,56 |
| BlueV3-onnx INT8, 4 шага | CPU, 4 | 163,2 | 2,16 |
| BlueV3-onnx INT8, 8 шагов | CPU, 4 | 260,9 | 2,16 |

У четырёхшагового Supertonic-3 Core ML экономия на первом предложении составляет ~35 мс (94,5 → 59,7 мс), а на полном абзаце — 124 мс (278,7 → 154,6 мс). У `Piper Irina FP32` на 4 потоках даже без предварительной нарезки в коде приложения первый чанк длинной фразы приходит за **61,7 мс** благодаря встроенному потоковому разбиению по предложениям. У `TeraTTSv2` и `BlueV3` вокодер декодирует быстро, но диффузионный сэмплер обязан сначала досчитать латент всего сегмента (поэтому первый чанк `TeraTTSv2` на длинной фразе появляется только на 592 мс).

Новые образцы для прослушивания сохранены вместе с предыдущими: [Милена](<../research_notes/Скорость русской речи в Wimm/samples/apple-milena.wav>) · [F4, 8 шагов](<../research_notes/Скорость русской речи в Wimm/samples/supertonic-f4.wav>) · [F4, 4 шага](<../research_notes/Скорость русской речи в Wimm/samples/supertonic-f4-steps-4.wav>) · [Piper Irina](<../research_notes/Скорость русской речи в Wimm/samples/piper-irina.wav>) · [Kitten Olga](<../research_notes/Скорость русской речи в Wimm/samples/kitten-olga.wav>) · [Silero v5_ru](<../research_notes/Скорость русской речи в Wimm/samples/silero-v5_ru-xenia.wav>) · [Silero v5_6_ru](<../research_notes/Скорость русской речи в Wimm/samples/silero-v5_6_ru-xenia.wav>) · [BlueV3 INT8 8 шагов](<../research_notes/Скорость русской речи в Wimm/samples/bluev3-maya-ru-int8-steps8.wav>) · [BlueV3 INT8 4 шага](<../research_notes/Скорость русской речи в Wimm/samples/bluev3-maya-ru-int8-steps4.wav>) · [Kokoro-ru Sveta](<../research_notes/Скорость русской речи в Wimm/samples/kokoro-ru-sveta.wav>) · [TeraTTSv2](<../research_notes/Скорость русской речи в Wimm/samples/teratts-v2-ru_f1.wav>) · [Supertonic-3 ONNX](<../research_notes/Скорость русской речи в Wimm/samples/supertonic3-onnx-f4.wav>) · [MMS-Rus](<../research_notes/Скорость русской речи в Wimm/samples/vits-mms-rus.wav>)

## Запуск модели (холодный старт)

- **Apple `AVSpeechSynthesizer`:** первый вызов в свежем процессе занимает **0,43–1,36 с** (и ещё ~0,25 с при каждом создании нового экземпляра `AVSpeechSynthesizer` вместо переиспользования).
- **Supertonic-3 Core ML:** первый холодный прогон с созданием кэша Core ML — **13,62 с**, повторный запуск бинарника с готовым кэшем — **0,47 с**. В Studio Алёна уже держит системный синтезатор и падает на него, пока Supertonic прогревается ([`VikVoice.swift`](../Apps/WimmStudio/Sources/WimmStudio/Conversation/VikVoice.swift)).
- **ONNX-движки (`init` до готовности):** `eSpeak NG` — 64 мс, `Piper FP32` — 460 мс, `BlueV3 INT8` — 620 мс, `Kitten Pico INT8` — 838 мс, `Silero v5_ru ONNX` — 1,90 с, `TeraTTSv2` (dictionary / full) — 3,53 / 5,59 с, `Kokoro-ru` (из-за `ruaccent`) — 7,4–8,1 с. `ZONOS3-Mini MLX` стартует за **32,85 с**.

## Совместимость с Mac M1+ и iPhone 14+ (A16, iOS 17+ / iOS 18+)

| Движок | Mac M1+ | iPhone 14+ (iOS 17) | iPhone 14+ (iOS 18+) | Размер (RU) | Лицензии и блокеры для Wimm |
|---|---|---|---|---:|---|
| **Apple `AVSpeechSynthesizer`** | Да | **Да (iOS 13+)** | **Да** | 0 МБ | Системный API; качество зависит от загруженных голосов (compact/enhanced) |
| **Supertonic-3 Core ML** (`FluidAudio`) | Да | Нет (веса `main<ios18>`) | **Да** | ~164 МиБ | Уже в `WimmCore`; Apache-2.0 + BigScience OpenRAIL-M. `project.yml` сейчас на iOS 17.0 |
| **Piper Irina FP32** (`sherpa-onnx`) | Да | **Да (iOS 15+)** | **Да** | ~78 МиБ | Готовый Swift SPM-пакет; **GPLv3** у eSpeak NG + неясная лицензия датасета Irina |
| **Kitten Pico Olga INT8** | Да | Требует порт G2P | Требует порт G2P | **~10 МБ** | 182 МБ RAM, но в `KittenTTS-swift` нет русского; русский фронтенд завязан на **GPLv3 eSpeak NG** |
| **BlueV3-onnx INT8** | Да | Порт `polyg2p` Rust→iOS | Порт `polyg2p` Rust→iOS | ~200 МБ | Русский G2P (`polyg2p`) на Rust под **Apache-2.0** (без eSpeak NG!), есть `ExampleiOSApp` (iOS 15+); веса — OpenRAIL-M |
| **Silero v5_ru ONNX** | Да | Порт фронтенда | Порт фронтенда | ~298 МБ | **CC BY-NC-SA 4.0 (запрет коммерческого использования)**; ~814 МБ RSS |
| **RHVoice** (`Apple-RHVoice`) | Да | **Да (iOS 16+)** | **Да** | ~30–60 МБ | Быстрый параметрический HTS-синтез, но голос заметно уступает нейросетям и **GPLv2/GPLv3** |
| **Kokoro-ru / TeraTTSv2** | Да | Непрактично | Непрактично | 140–400+ МБ | ~1,7–2,0 ГБ RSS на Mac — слишком тяжело для 6 ГБ RAM iPhone 14 и медленно без Core ML |
| **ZONOS3-Mini MLX** | Да | Нет | Нет | ~1 ГБ | Python/MLX только для Mac (веб-режим WebGPU не подтверждён для iPhone 14) |

## Итоговый выбор и рекомендации для Wimm

1. **Самый быстрый на обеих платформах прямо сейчас:** системный **Apple `AVSpeechSynthesizer`** (7,9–9,9 мс на прогретом синтезаторе). В [`PersonalDocumentSpeech.swift`](../Sources/WimmDocumentUI/PersonalDocumentSpeech.swift#L314) стоит перестать создавать новый `AVSpeechSynthesizer()` на каждый абзац и переиспользовать один экземпляр по образцу `VikVoice.swift` — это уберёт ~220–270 мс задержки на каждом абзаце на Mac и iPhone без смены движка.
2. **Лучший нейросетевой выбор для Mac M1+ и iPhone 14+ (если поднять target до iOS 18 или включить на iOS 18+ с фолбэком на Apple):** уже интегрированный **Supertonic-3 Core ML** (`NeuralSpeech.swift`) с переключением `totalSteps` на **4 шага** (155 мс на абзац, 60 мс на первое предложение — почти вдвое быстрее штатных 8 шагов при отсутствии клиппинга; но стоит проверить звучание 4 vs 8 шагов на слух).
3. **Если нужна единая быстрая нейросеть именно с поддержкой iOS 17 (без iOS 18):**
   - Технически самый готовый и быстрый вариант — **`Piper Irina FP32` через `sherpa-onnx`** (62 мс до первого предложения / 268 мс на весь абзац при 4 потоках, готовый Swift Package для iOS 15+), но с юридическим риском GPLv3 (`espeak-ng`) и неясной лицензии обучающих данных голоса `Irina`.
   - Если важна чистота от GPLv3 и естественное русское ударение/ё без eSpeak NG — перспективен **`BlueV3-onnx INT8` (4–8 шагов, `polyg2p` Rust Apache-2.0)**, но потребуется собрать статический Rust-таргет `polyg2p` под iOS arm64.
4. **Для веб-панели Mac с Zonos (`zonosVoice.ts`):** если Zonos остаётся как опция на Mac, переключение с `stream: false, format: "wav"` на `stream: true, format: "pcm"` уменьшит задержку до первого звука с 1,7–3,2 с до **0,32–0,40 с**.
