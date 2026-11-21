# Альтернативные движки для русского языка

## Какие из них можно использовать на iPhone 14 Pro?

### Takeaway

Для Piper и eSpeak NG найдены работающие реализации под iOS. Для Kitten Pico доступен русский граф ONNX и исходник фонемизатора, но точное сочетание Pico и русского голоса в нативном iOS SDK подтвердить не удалось.

### Cited Findings

- iPhone 14 Pro — A16 Bionic, два производительных ядра CPU и четыре энергоэффективных. [Apple](https://support.apple.com/en-gb/111849)
- Sherpa поддерживает macOS и iOS arm64. В официальном SwiftUI-примере Piper библиотека piper_phonemize выдаёт кодовые точки фонем, а sherpa-onnx генерирует звук. Target примера — iOS 16.2. Приложение VocaRead уже запускает Piper через sherpa-onnx локально. [Платформы](https://github.com/k2-fsa/sherpa-onnx) · [Swift-код](https://github.com/k2-fsa/sherpa-onnx/blob/master/ios-swiftui/SherpaOnnxTtsPhonemize/SherpaOnnxTtsPhonemize/ViewModel.swift) · [Target](https://github.com/k2-fsa/sherpa-onnx/blob/master/ios-swiftui/SherpaOnnxTtsPhonemize/SherpaOnnxTtsPhonemize.xcodeproj/project.pbxproj) · [VocaRead](https://www.vocaread.com/en/licenses.html)
- Irina — русский одноголосый Piper medium, 22,05 кГц. Автор карты указывает неизвестную лицензию обучающего датасета, источник RHVoice и исходную модель lessac. Применимость набора для распространения в продукте требует отдельной проверки. Официальные архивы FP32 и INT8 — 67,15 и 21,15 МБ. Локально графы занимают 63,15 и 18,58 МБ, целые распакованные каталоги со словарями — приблизительно 78 и 36 МиБ. [Карточка именно голоса](https://huggingface.co/rhasspy/piper-voices/blob/main/ru/ru_RU/irina/medium/MODEL_CARD) · [Архивы sherpa-onnx](https://github.com/k2-fsa/sherpa-onnx/releases/tag/tts-models)
- eSpeak NG использует формантный синтез. Официальный проект поставляет Audio Unit для iOS и macOS. Расширение статически линкует libespeak-ng и лицензировано под GPLv3. [Синтезатор](https://github.com/espeak-ng/espeak-ng) · [Лицензии порта](https://github.com/espeak-ng/espeak-ng-ios-app/blob/master/LICENSE.md)
- Kitten Pico с голосом Olga — 24 кГц, 7,2 млн параметров на язык. Графы INT8 и INT4 — 7,95 и 3,97 МБ, файл четырёх русских голосов ещё 2,09 МБ, плюс словари и runtime. Модели, голоса и поставляемые G2P-файлы — Apache-2.0. Русский Python frontend использует eSpeak NG, поэтому лицензия модели сама по себе не покрывает всю поставку. ONNX Runtime поставляется под iOS. Официальный Swift SDK KittenML документирует предыдущее семейство nano, micro и mini с голосами Bella и др. Пример для RU Pico или замер A16 этого конкретного графа не найден. [Модель](https://huggingface.co/KittenML/kitten-tts-2-pico) · [Русский frontend](https://github.com/KittenML/KittenTTS/blob/main/kittenml/kittentts2_tiny/frontend/phonemize_v1.py) · [ONNX Runtime Mobile](https://onnxruntime.ai/docs/get-started/with-mobile.html) · [Swift SDK](https://github.com/KittenML/KittenTTS-swift)

### Inferences

- Для Piper есть нативный путь на целевой телефон. Для Pico сначала потребуется воспроизвести русскую обработку текста и прогнать конкретный ONNX-граф в iOS, включая INT4-операторы при выборе этой версии.

### Gaps

- Ни устройство, ни симулятор не запускались. Прямого опубликованного сопоставимого бенчмарка для этих трёх русских голосов на A16 не найдено.

## Какие ещё варианты проверялись по источникам?

### Takeaway

Быстрый тест другой языковой модели не предсказывает результат нужного русского голоса.

### Cited Findings

- Разработчик speech-swift привёл 0,15 RTF для CoreML Supertonic 3 и 956 МБ process peak на iPhone 16 Pro A18 Pro, iOS 26.5, тёплая медиана пяти прогонов. Там же 0,08 для другого графа Kokoro-82M. Это другой чип, сборка и корпус. [Методика и таблица автора](https://github.com/soniqo/speech-swift/blob/main/docs/benchmarks/ios-coreml.md)
- Штатный PocketTTS в FluidAudio перечисляет английский, немецкий, итальянский, португальский, испанский и французский пакеты. [Языковые пакеты FluidAudio](https://github.com/FluidInference/FluidAudio/blob/main/Documentation/TTS/PocketTTS.md)
- Существует отдельный русский fine-tune Kokoro. Цифру штатного графа переносить на него нельзя. [Карточка автора](https://huggingface.co/zaakirio/kokoro-ru)
- Silero v5_ru поддерживает русские голоса, в том числе aidar и baya, с выводом 8/24/48 кГц. Официальный путь для свежих RU моделей — Python/PyTorch. RHVoice официально перечисляет Windows, GNU/Linux и Android. [Silero](https://github.com/snakers4/silero-models) · [Платформы RHVoice](https://github.com/RHVoice/RHVoice/blob/master/doc/ru/index.md)

### Inferences

- Для сравнения, относящегося непосредственно к Wimm, важнее испытать одинаковый русский текст и тот же модельный файл на нужной платформе.

### Gaps

- У российского Kokoro и Silero не установлен готовый производственный путь для выбранной русской версии на iPhone 14 Pro. Эти модели не включены в местный рейтинг, как и альтернативы с непроверенной мобильной поставкой.

## Что показал локальный прогон?

### Takeaway

На MacBook Air M1 формантный eSpeak NG выдал длинную фразу за 5,2 мс. Из проверенных здесь новых нейросетей быстрее всю фразу закончил Kitten Pico INT8 (255 мс), зато первое предложение Piper FP32 отдал через 95 мс. При той же конфигурации CPU разрядность не предсказала скорость.

### Cited Findings

MacBook Air M1 4P+4E, 8 ГБ, macOS 26.5.1 (25F80), питание от сети. Процессы запускались последовательно, от загрузки весов из сети независимы. Каждый процесс выполнил сначала одну короткую реплику, затем семь пар «длинная, короткая». Скорость голоса — 1× либо стандартная для eSpeak. Piper и Kitten — по два CPU-потока, eSpeak — синхронный вызов. Тексты и точный код находятся в [локальном стенде](./alternative_bench.py).

| Движок | Загрузка / первый короткий буфер, мс¹ | Короткая, первый / готово, мс | Длинная, первый / готово, мс | Аудио короткое / длинное, с | RTF длинной² |
|---|---:|---:|---:|---:|---:|
| [eSpeak NG, ru](./espeak.jsonl) | 64 / 9 | 0,097 / 0,879 | 0,085 / 5,195 | 0,883 / 5,552 | 0,00094 |
| [Piper Irina FP32](./piper-fp32.jsonl) | 1050 / 249 | 99,6 / 100,1 | 95,0 / 433,7 | 1,525 / 7,037 | 0,06195 |
| [Piper Irina INT8](./piper-int8.jsonl) | 839 / 386 | 246,3 / 246,7 | 246,8 / 1154,8 | 1,538 / 7,107 | 0,15995 |
| [Kitten Pico Olga INT8](./pico-int8.jsonl) | 2146 / 108 | 94,9 / 95,0 | 255,1 / 255,2 | 2,475 / 7,500 | 0,03403 |
| [Kitten Pico Olga INT4](./pico-int4.jsonl) | 1029 / 107 | 102,2 / 102,2 | 282,2 / 282,3 | 2,475 / 7,500 | 0,03764 |

¹ Раздельные времена инициализации движка и первого запроса, один запуск на конфигурацию. Холодный старт процесса Python и общий импорт NumPy исключены. Граница отличается по движку. Для Pico в инициализацию входят импорт ORT из ленивого загрузчика, открытие графа и голосов, создание русской G2P. Для eSpeak — загрузка библиотеки и выбор голоса. При повторных стартах остаётся файловый кэш ОС. Подтверждения «первого запуска после установки» у этих цифр нет. [Стенд](./alternative_bench.py)

² Медиана отношений «время до завершения / длительность PCM» по каждому из семи прогретых вызовов. «Первый» — время от подачи текста до callback с PCM, в котором есть ненулевой сэмпл. Первая отметка снимается до проверки сэмплов. Время вывода динамиком и тишина внутри первого буфера не входят в задержку. Дополнительная сборка WAV не входит в таймер. Для Pico пропуски между чанками считаются с теми же 3600 сэмплами (150 мс при 24 кГц), что и generate автора. На обеих фразах Pico отдаёт один чанк, поэтому добавленная пауза равна нулю. Piper настроен на один фрагмент-предложение за callback. [Стенд](./alternative_bench.py) · [Исходник Kitten](https://github.com/KittenML/KittenTTS/blob/5802f6b956844919ecf210f4e55f4750a6ad7c6f/kittenml/kittentts2_tiny/model.py)

**Воспроизведение**

Начать с Python arm64 3.13.11 и временной venv. Установить перечисленные версии через pip или uv. Для короткого ONNX-пути Kitten использован оригинальный checkout в PYTHONPATH, без редактирования его файлов. Хэши сборок и моделей ниже позволяют повторить прогон, не сохраняя бинарники в Git. [sherpa 1.12.40](https://pypi.org/project/sherpa-onnx/1.12.40/) · [espeakng-loader 0.2.4](https://pypi.org/project/espeakng-loader/0.2.4/) · [ONNX Runtime 1.32.0](https://pypi.org/project/onnxruntime/1.32.0/) · [Kitten checkout](https://github.com/KittenML/KittenTTS/tree/5802f6b956844919ecf210f4e55f4750a6ad7c6f)

```sh
python -m pip install sherpa-onnx==1.12.40 numpy==2.5.5 espeakng-loader==0.2.4 onnxruntime==1.32.0 huggingface_hub==2.4.0 phonemizer==3.6.0 num2words==0.5.14 kitten-text-processing==0.1.0
git clone https://github.com/KittenML/KittenTTS
git -C KittenTTS checkout 5802f6b956844919ecf210f4e55f4750a6ad7c6f
export PYTHONPATH="$PWD/KittenTTS"
```

Скачать два полных архива из [официального релиза sherpa](https://github.com/k2-fsa/sherpa-onnx/releases/tag/tts-models) по шаблонам, распаковать в рабочий каталог. По [снимку Kitten Pico](https://huggingface.co/KittenML/kitten-tts-2-pico/tree/a5632deac7d92f6178db814d933eba746a97f2dc) сохранить в папку pico пять файлов: config.json, vocab.json, voices_ru.npz, kitten_tts_2_pico_ru.onnx и kitten_tts_2_pico_ru_int4.onnx. Используется локальная русская G2P, на этих фразах другие файлы модели не загружались.

```sh
gh release download tts-models --repo k2-fsa/sherpa-onnx -p 'vits-piper-ru_RU-irina-medium.tar.bz2' -p 'vits-piper-ru_RU-irina-medium-int8.tar.bz2'
tar xjf vits-piper-ru_RU-irina-medium.tar.bz2
tar xjf vits-piper-ru_RU-irina-medium-int8.tar.bz2
python alternative_bench.py espeak . --weights formant --threads 1
python alternative_bench.py piper vits-piper-ru_RU-irina-medium --weights fp32
python alternative_bench.py piper vits-piper-ru_RU-irina-medium-int8 --weights int8
python alternative_bench.py pico pico --weights int8
python alternative_bench.py pico pico --weights int4
```

SHA-256 архивов FP32 и INT8 соответственно: `1fc0f54e5e084fe287c07909f2f6e0ba6d857864cf800e3ab80286a4e8233008`, `b0000a509f7551a80742eed5c43b8eb03f469cb9f0a42f6feee96ce0da0ebab8`. В sherpa 2.0.2 поле data_dir не запускает обработку текста — там необходим отдельный фонемизатор. Нулевой вывод проб с ним отвергнут проверкой PCM. Официальный iOS-пример показывает, как подключить текущий фонемизатор. [Swift-код](https://github.com/k2-fsa/sherpa-onnx/blob/master/ios-swiftui/SherpaOnnxTtsPhonemize/SherpaOnnxTtsPhonemize/ViewModel.swift)

### Inferences

- Для быстрого первого предложения имеет значение размер чанка. Kitten по умолчанию объединяет текст до 350 фонем, обе тестовые фразы помещаются в один блок. Это объясняет близость «первого» к окончанию у Pico и преимущество Piper FP32 по старту длинной фразы.
- При любых коммерческих планах для Piper количественные результаты следует рассматривать отдельно от разрешений конкретного голоса.

### Gaps

- Ни слепое сравнение естественности голосов, ни точность ударений на корпусе, ни пиковая память пяти собственных прогонов не измерялись. CPU, число потоков и эти фразы ограничивают перенос результатов на другие чипы и режимы.
