"""Offline per-request timing for Piper, eSpeak NG and Kitten Pico. One engine per process."""
import argparse
import ctypes
import json
from pathlib import Path
from time import perf_counter

import numpy as np

parser = argparse.ArgumentParser()
parser.add_argument("engine", choices=["piper", "espeak", "pico"])
parser.add_argument("directory", type=Path)
parser.add_argument("--threads", type=int, default=2)
parser.add_argument("--weights", default="int8")
parser.add_argument("--sample", type=Path, help="Export the long test phrase to WAV instead of timing.")
parser.add_argument("--first-sentence", action="store_true", help="Time just the first sentence of the long input.")
args = parser.parse_args()
engine = args.engine

if engine == "piper":
    import sherpa_onnx as sherpa

    start = perf_counter()
    folder = args.directory
    vits = sherpa.OfflineTtsVitsModelConfig(
        model=str(next(folder.glob("*.onnx"))), tokens=str(folder / "tokens.txt"),
        data_dir=str(folder / "espeak-ng-data"))
    config = sherpa.OfflineTtsConfig(
        model=sherpa.OfflineTtsModelConfig(vits=vits, num_threads=args.threads, provider="cpu"),
        max_num_sentences=1)
    tts = sherpa.OfflineTts(config)

    def render(text, observe):
        def callback(samples, progress):
            observe(samples)
            return 1
        audio = tts.generate(text, sid=0, speed=1.0, callback=callback)
        return len(audio.samples), audio.sample_rate

elif engine == "espeak":
    import espeakng_loader

    start = perf_counter()
    lib = espeakng_loader.load_library()
    data = str(Path(espeakng_loader.get_data_path()).parent).encode()
    # AUDIO_OUTPUT_SYNCHRONOUS = 2. Request native in-memory PCM callbacks, 20-ms target buffer.
    rate = lib.espeak_Initialize(2, 20, data, 0)
    assert rate > 0
    assert lib.espeak_SetVoiceByName(b"ru") == 0
    callback_type = ctypes.CFUNCTYPE(ctypes.c_int, ctypes.POINTER(ctypes.c_short),
                                    ctypes.c_int, ctypes.c_void_p)

    def render(text, observe):
        count = 0
        @callback_type
        def pcm(pointer, size, events):
            nonlocal count
            if size:
                count += size
                samples = np.ctypeslib.as_array(pointer, shape=(size,))
                observe(samples)
            return 0
        lib.espeak_SetSynthCallback(pcm)
        payload = text.encode("utf-8") + b"\0"
        result = lib.espeak_Synth(payload, ctypes.c_size_t(len(payload)), 0, 1, 0, 1,
                                  None, None)
        assert result == 0
        return count, rate
else:
    from kittenml.kittentts2_tiny.model import KittenTTS2Tiny

    start = perf_counter()
    folder = str(args.directory)
    tts = KittenTTS2Tiny(folder, backend="cpu", weights=args.weights, threads=args.threads)
    # Make the lazy language-specific model, voice pack and front-end part of init.
    tts._session("ru")
    tts._pack("ru", "olga")
    _ = tts.frontend.g2p("ru")

    def render(text, observe):
        chunks = []
        for chunk in tts.generate_stream(text, voice="Olga"):
            observe(chunk)
            chunks.append(chunk)
        count = sum(map(len, chunks)) + (len(chunks) - 1) * 3600
        return count, 24000

init_ms = (perf_counter() - start) * 1000
texts = {"short": "Да, я слушаю.", "long": "Я сохранила заметку. Вечером мы сможем вернуться к разговору, проверить детали и выбрать следующий шаг."}
if args.sample:
    import wave
    blocks = []
    def save_block(samples):
        if engine == "pico" and blocks:
            blocks.append(np.zeros(3600, dtype=np.float32))
        blocks.append(np.asarray(samples).copy())
    frames, rate = render(texts["long"], save_block)
    waveform = np.concatenate(blocks)
    if waveform.dtype != np.int16:
        waveform = (np.clip(waveform, -1, 1) * 32767).astype("<i2")
    assert len(waveform) == frames and np.max(np.abs(waveform.astype(np.int32))) > 32
    with wave.open(str(args.sample), "wb") as out:
        out.setparams((1, 2, rate, 0, "NONE", "not compressed"))
        out.writeframes(waveform.tobytes())
    raise SystemExit

if args.first_sentence:
    texts["first_sentence"] = texts["long"].split(".", 1)[0] + "."
    requests = ["first_sentence"] * 8
else:
    requests = ["short"] + ["long", "short"] * 7
for iteration, key in enumerate(requests):
    first_time = []
    def observe(samples):
        callback_time = perf_counter()
        if len(samples) and not first_time and np.any(samples):
            first_time.append(callback_time)
    begin = perf_counter()
    frames, rate = render(texts[key], observe)
    finish = perf_counter()
    assert frames > 0 and first_time
    print(json.dumps(dict(engine=engine, model=args.directory.name, weights=args.weights,
                          threads=args.threads, iteration=iteration, text=key, init_ms=init_ms,
                          first_ms=1000*(first_time[0]-begin), total_ms=1000*(finish-begin),
                          frames=frames, rate=rate)), flush=True)
