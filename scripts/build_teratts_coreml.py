#!/usr/bin/env python3
"""Reproducibly build the `teratts-v2-coreml-v1` Core ML + SQLite asset bundle
from `TeraSpace/TeraTTSv2` (Hugging Face) for Wimm's `TeraSpeech` engine.

Requirements (Python 3.12):
    uv venv --python 3.12 .venv
    uv pip install "torch>=2.4,<2.7" "coremltools>=8.0" onnx onnx2torch numpy

Usage:
    python scripts/build_teratts_coreml.py \
        --output ~/Library/Caches/WimmTTS/teratts-v2-coreml-v1
"""
from __future__ import annotations

import argparse
import gzip
import json
import shutil
import sqlite3
import tempfile
import time
import urllib.request
from pathlib import Path

import coremltools as ct
import coremltools.optimize as cto
import numpy as np
import onnx
from onnx import helper
import torch
from onnx2torch import convert

HF_BASE = "https://huggingface.co/TeraSpace/TeraTTSv2/resolve/main"
T_MAX = 256
L_MAX = 160
VOC_L = 64

RUSSIAN_VOICES = ["ru_f1", "ru_f2", "ru_m1", "ru_m5"]

FILES_TO_FETCH = [
    "unicode_indexer.json",
    *[f"styles/{v}/{kind}.npy" for v in RUSSIAN_VOICES for kind in ("style_dp", "style_ttl")],
    "models/duration_predictor.onnx",
    "models/text_encoder.onnx",
    "models/vocoder.onnx",
    "models/sampler_distilled_cfg3_8step.onnx",
    "ruaccent/dictionary/accents.json.gz",
    "ruaccent/dictionary/omographs.json.gz",
    "ruaccent/dictionary/yo_words.json.gz",
    "ruaccent/nn/nn_accent/big.onnx",
    "ruaccent/nn/nn_accent/config.json",
    "ruaccent/nn/nn_accent/vocab.txt",
    "ruaccent/nn/nn_omograph/turbo3.1/model.onnx",
    "ruaccent/nn/nn_omograph/turbo3.1/config.json",
    "ruaccent/nn/nn_omograph/turbo3.1/vocab.json",
    "ruaccent/nn/nn_omograph/turbo3.1/merges.txt",
    "ruaccent/nn/nn_omograph/turbo3.1/tokenizer.json",
]


def fetch_assets(raw_dir: Path) -> None:
    for rel in FILES_TO_FETCH:
        dst = raw_dir / rel
        if dst.exists():
            continue
        dst.parent.mkdir(parents=True, exist_ok=True)
        print(f"Downloading {rel}...")
        urllib.request.urlretrieve(f"{HF_BASE}/{rel}", dst)


def save_op17(src: Path, dst: Path) -> Path:
    m = onnx.load(str(src))
    for op in m.opset_import:
        if op.domain in ("", "ai.onnx"):
            op.version = 17
    onnx.save(m, str(dst))
    return dst


def extract_sampler_step_op17(src: Path, dst: Path) -> Path:
    m = onnx.load(str(src))
    loop_node = m.graph.node[0]
    body = [a.g for a in loop_node.attribute if a.name == "body"][0]
    outer_inits = {i.name: i for i in m.graph.initializer}
    body_inits = list(body.initializer)
    body_init_names = {i.name for i in body_inits}

    prod = {o: n for n in body.node for o in n.output}
    live = set()
    stack = ["output"]
    while stack:
        v = stack.pop()
        if v in prod and id(prod[v]) not in live:
            n = prod[v]
            live.add(id(n))
            for inp in n.input:
                if inp:
                    stack.append(inp)

    nodes = [n for n in body.node if id(n) in live]
    used = {inp for n in nodes for inp in n.input}
    for name in sorted(used):
        if name in outer_inits and name not in body_init_names:
            body_inits.append(outer_inits[name])
            body_init_names.add(name)

    inits = [i for i in body_inits if i.name in used]
    kept_inputs = [i for i in body.input if i.name in used]
    kept_outputs = [o for o in body.output if o.name == "output"]
    g = helper.make_graph(nodes, "sampler_step", kept_inputs, kept_outputs, initializer=inits)
    out_m = helper.make_model(g, opset_imports=m.opset_import, ir_version=m.ir_version)
    for op in out_m.opset_import:
        if op.domain in ("", "ai.onnx"):
            op.version = 17
    onnx.save(out_m, str(dst))
    return dst


def quantize_int8_asym(mlmodel: ct.models.MLModel) -> ct.models.MLModel:
    cfg = cto.coreml.OptimizationConfig(
        global_config=cto.coreml.OpLinearQuantizerConfig(
            mode="linear",
            dtype="uint8",
            granularity="per_channel",
            weight_threshold=2048,
        )
    )
    return cto.coreml.linear_quantize_weights(mlmodel, config=cfg)


def build_sqlite(dict_dir: Path, db_path: Path) -> None:
    if db_path.exists():
        db_path.unlink()
    accents = json.load(gzip.open(dict_dir / "accents.json.gz"))
    accents["о"] = "+о"
    omographs = json.load(gzip.open(dict_dir / "omographs.json.gz"))
    omographs["коса"] = ["к+оса", "кос+а"]
    yo_words = json.load(gzip.open(dict_dir / "yo_words.json.gz"))

    conn = sqlite3.connect(str(db_path))
    cur = conn.cursor()
    cur.execute("PRAGMA page_size = 4096;")
    cur.execute("PRAGMA journal_mode = OFF;")
    cur.execute("PRAGMA synchronous = OFF;")
    cur.execute("CREATE TABLE accents (word TEXT PRIMARY KEY, pos INTEGER NOT NULL) WITHOUT ROWID;")
    cur.execute("CREATE TABLE omographs (word TEXT PRIMARY KEY, variants TEXT NOT NULL) WITHOUT ROWID;")
    cur.execute("CREATE TABLE yo_words (word TEXT PRIMARY KEY, yo TEXT NOT NULL) WITHOUT ROWID;")

    accent_rows: dict[str, int] = {}
    for k, v in accents.items():
        kl, vl = k.lower(), v.lower()
        if "+" not in vl or kl in accent_rows or vl.replace("+", "") != kl:
            continue
        positions, offset = [], 0
        for ch in vl:
            if ch == "+":
                positions.append(offset)
            else:
                offset += 1
        if len(positions) == 1 and positions[0] < 256:
            accent_rows[kl] = positions[0]
        elif len(positions) == 2 and positions[0] < 256 and positions[1] < 256:
            accent_rows[kl] = positions[0] | (positions[1] << 8) | (1 << 16)

    cur.executemany("INSERT INTO accents(word, pos) VALUES (?, ?)", accent_rows.items())
    omo_rows = {k.lower(): "\n".join(v) for k, v in omographs.items() if isinstance(v, list) and len(v) >= 2}
    cur.executemany("INSERT INTO omographs(word, variants) VALUES (?, ?)", omo_rows.items())
    yo_rows = {k.lower(): v.lower() for k, v in yo_words.items() if v.lower() != k.lower()}
    cur.executemany("INSERT INTO yo_words(word, yo) VALUES (?, ?)", yo_rows.items())
    conn.commit()
    cur.execute("VACUUM;")
    conn.close()


def convert_all(raw: Path, out: Path, work: Path) -> None:
    out.mkdir(parents=True, exist_ok=True)
    for voice in RUSSIAN_VOICES:
        dp_v = np.load(raw / f"styles/{voice}/style_dp.npy").astype("<f4")
        ttl_v = np.load(raw / f"styles/{voice}/style_ttl.npy").astype("<f4")
        (out / f"{voice}_style_dp.bin").write_bytes(dp_v.tobytes())
        (out / f"{voice}_style_ttl.bin").write_bytes(ttl_v.tobytes())
    style_dp = np.load(raw / "styles/ru_f2/style_dp.npy").astype("<f4")
    style_ttl = np.load(raw / "styles/ru_f2/style_ttl.npy").astype("<f4")
    u_table = np.asarray(json.loads((raw / "unicode_indexer.json").read_text()), dtype="<i4")
    (out / "unicode_indexer.bin").write_bytes(u_table.tobytes())

    text_ids_t = torch.zeros((1, T_MAX), dtype=torch.long)
    text_ids_t[0, :12] = torch.tensor([2, 10, 20, 30, 40, 50, 60, 70, 80, 90, 100, 3])
    text_mask_t = torch.zeros((1, 1, T_MAX), dtype=torch.float32)
    text_mask_t[0, 0, :12] = 1.0
    style_dp_t = torch.from_numpy(style_dp)
    style_ttl_t = torch.from_numpy(style_ttl)
    latent_t = torch.randn((1, 144, L_MAX), dtype=torch.float32)
    latent_mask_t = torch.zeros((1, 1, L_MAX), dtype=torch.float32)
    latent_mask_t[0, 0, :40] = 1.0
    voc_latent_t = torch.randn((1, 144, VOC_L), dtype=torch.float32)

    # 1. duration_predictor
    dp_onnx = save_op17(raw / "models/duration_predictor.onnx", work / "dp.onnx")
    dp_pt = convert(str(dp_onnx)).eval()
    with torch.no_grad():
        dp_traced = torch.jit.trace(dp_pt, (text_ids_t, style_dp_t, text_mask_t))
    ct.convert(
        dp_traced, convert_to="mlprogram", minimum_deployment_target=ct.target.iOS17,
        compute_precision=ct.precision.FLOAT16,
        inputs=[
            ct.TensorType(name="text_ids", shape=(1, T_MAX), dtype=np.int32),
            ct.TensorType(name="style_dp", shape=(1, 8, 16), dtype=np.float32),
            ct.TensorType(name="text_mask", shape=(1, 1, T_MAX), dtype=np.float32),
        ],
        outputs=[ct.TensorType(name="duration", dtype=np.float32)],
    ).save(str(out / "duration_predictor.mlpackage"))

    # 2. text_encoder
    te_onnx = save_op17(raw / "models/text_encoder.onnx", work / "te.onnx")
    te_pt = convert(str(te_onnx)).eval()
    with torch.no_grad():
        te_out_t = te_pt(text_ids_t, style_ttl_t, text_mask_t)
        te_traced = torch.jit.trace(te_pt, (text_ids_t, style_ttl_t, text_mask_t))
    ct.convert(
        te_traced, convert_to="mlprogram", minimum_deployment_target=ct.target.iOS17,
        compute_precision=ct.precision.FLOAT16,
        inputs=[
            ct.TensorType(name="text_ids", shape=(1, T_MAX), dtype=np.int32),
            ct.TensorType(name="style_ttl", shape=(1, 50, 256), dtype=np.float32),
            ct.TensorType(name="text_mask", shape=(1, 1, T_MAX), dtype=np.float32),
        ],
        outputs=[ct.TensorType(name="text_emb", dtype=np.float32)],
    ).save(str(out / "text_encoder.mlpackage"))

    # 3. vocoder
    voc_onnx = save_op17(raw / "models/vocoder.onnx", work / "voc.onnx")
    voc_pt = convert(str(voc_onnx)).eval()
    with torch.no_grad():
        voc_traced = torch.jit.trace(voc_pt, (voc_latent_t,))
    ct.convert(
        voc_traced, convert_to="mlprogram", minimum_deployment_target=ct.target.iOS17,
        compute_precision=ct.precision.FLOAT16,
        inputs=[ct.TensorType(name="latent", shape=(1, 144, VOC_L), dtype=np.float32)],
        outputs=[ct.TensorType(name="waveform", dtype=np.float32)],
    ).save(str(out / "vocoder.mlpackage"))

    # 4. sampler_step (INT8 asymmetric)
    step_onnx = extract_sampler_step_op17(raw / "models/sampler_distilled_cfg3_8step.onnx", work / "step.onnx")
    step_pt = convert(str(step_onnx)).eval()

    class StepWrap(torch.nn.Module):
        def __init__(self, inner):
            super().__init__()
            self.inner = inner

        def forward(self, iteration, noisy_latent, text_emb, style_ttl, latent_mask, text_mask):
            guid = torch.tensor([3.0], dtype=noisy_latent.dtype)
            return self.inner(iteration.squeeze(0), noisy_latent, text_emb, style_ttl, latent_mask, text_mask, guid)

    step_wrap = StepWrap(step_pt).eval()
    with torch.no_grad():
        step_traced = torch.jit.trace(
            step_wrap,
            (torch.tensor([0], dtype=torch.long), latent_t, te_out_t, style_ttl_t, latent_mask_t, text_mask_t),
        )
    step_fp16 = ct.convert(
        step_traced, convert_to="mlprogram", minimum_deployment_target=ct.target.iOS17,
        compute_precision=ct.precision.FLOAT16,
        inputs=[
            ct.TensorType(name="iteration", shape=(1,), dtype=np.int32),
            ct.TensorType(name="noisy_latent", shape=(1, 144, L_MAX), dtype=np.float32),
            ct.TensorType(name="text_emb", shape=(1, 256, T_MAX), dtype=np.float32),
            ct.TensorType(name="style_ttl", shape=(1, 50, 256), dtype=np.float32),
            ct.TensorType(name="latent_mask", shape=(1, 1, L_MAX), dtype=np.float32),
            ct.TensorType(name="text_mask", shape=(1, 1, T_MAX), dtype=np.float32),
        ],
        outputs=[ct.TensorType(name="latent", dtype=np.float32)],
    )
    quantize_int8_asym(step_fp16).save(str(out / "sampler_step_int8.mlpackage"))

    # 5. nn_accent (FP32, 2.1 MB — avoids FP16 attention mask overflow)
    acc_pt = convert(str(raw / "ruaccent/nn/nn_accent/big.onnx")).eval()
    acc_ids = torch.zeros((1, 48), dtype=torch.long); acc_ids[0, :6] = torch.tensor([2, 10, 11, 12, 13, 3])
    acc_mask = torch.zeros((1, 48), dtype=torch.long); acc_mask[0, :6] = 1
    acc_types = torch.zeros((1, 48), dtype=torch.long)
    with torch.no_grad():
        acc_traced = torch.jit.trace(acc_pt, (acc_ids, acc_mask, acc_types))
    ct.convert(
        acc_traced, convert_to="mlprogram", minimum_deployment_target=ct.target.iOS17,
        compute_precision=ct.precision.FLOAT32,
        inputs=[
            ct.TensorType(name="input_ids", shape=(1, 48), dtype=np.int32),
            ct.TensorType(name="attention_mask", shape=(1, 48), dtype=np.int32),
            ct.TensorType(name="token_type_ids", shape=(1, 48), dtype=np.int32),
        ],
        outputs=[ct.TensorType(name="logits", dtype=np.float32)],
    ).save(str(out / "nn_accent.mlpackage"))
    shutil.copy2(raw / "ruaccent/nn/nn_accent/vocab.txt", out / "nn_accent_vocab.txt")
    shutil.copy2(raw / "ruaccent/nn/nn_accent/config.json", out / "nn_accent_config.json")

    # 6. nn_omograph (turbo3.1, INT8 asymmetric)
    omo_raw = raw / "ruaccent/nn/nn_omograph/turbo3.1"
    omo_pt = convert(str(omo_raw / "model.onnx")).eval()
    omo_ids = torch.ones((1, 128), dtype=torch.long)
    omo_ids[0, :12] = torch.tensor([0, 100, 200, 300, 400, 500, 2, 2, 100, 200, 300, 2])
    omo_mask = torch.zeros((1, 128), dtype=torch.long); omo_mask[0, :12] = 1
    with torch.no_grad():
        omo_traced = torch.jit.trace(omo_pt, (omo_ids, omo_mask))
    omo_fp16 = ct.convert(
        omo_traced, convert_to="mlprogram", minimum_deployment_target=ct.target.iOS17,
        compute_precision=ct.precision.FLOAT16,
        inputs=[
            ct.TensorType(name="input_ids", shape=(1, 128), dtype=np.int32),
            ct.TensorType(name="attention_mask", shape=(1, 128), dtype=np.int32),
        ],
        outputs=[ct.TensorType(name="logits", dtype=np.float32)],
    )
    quantize_int8_asym(omo_fp16).save(str(out / "nn_omograph_int8.mlpackage"))
    shutil.copy2(omo_raw / "vocab.json", out / "nn_omograph_vocab.json")
    shutil.copy2(omo_raw / "merges.txt", out / "nn_omograph_merges.txt")
    tj = json.loads((omo_raw / "tokenizer.json").read_text())
    added = {t["content"]: int(t["id"]) for t in tj.get("added_tokens", [])}
    (out / "nn_omograph_added.json").write_text(json.dumps(added, ensure_ascii=False))

    # 7. Compact SQLite dictionary
    build_sqlite(raw / "ruaccent/dictionary", out / "ruaccent.sqlite")


def main() -> None:
    parser = argparse.ArgumentParser(description="Build Wimm's TeraTTSv2 Core ML + SQLite bundle.")
    parser.add_argument(
        "--output",
        type=Path,
        default=Path.home() / "Library/Caches/WimmTTS/teratts-v2-coreml-v1",
        help="Destination directory for the Core ML + SQLite bundle.",
    )
    args = parser.parse_args()
    t0 = time.perf_counter()
    with tempfile.TemporaryDirectory(prefix="wimm-tera-build-") as tmp:
        tmp_path = Path(tmp)
        raw, work = tmp_path / "raw", tmp_path / "work"
        work.mkdir()
        fetch_assets(raw)
        convert_all(raw, args.output.expanduser().resolve(), work)
    print(f"Done in {time.perf_counter() - t0:.1f}s -> {args.output.expanduser().resolve()}")


if __name__ == "__main__":
    main()
