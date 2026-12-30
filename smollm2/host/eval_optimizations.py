#!/usr/bin/env python3
"""
Offline Phase 2a & 2b Evaluation for FLUID-SmolLM2-135M (Tang Primer 20K):
  - Study 2a: LM-Head coarse-to-fine pre-filter (2-bit, 1-bit sign, sub-dim 1/4 & 1/2)
              tested on the 40 real final-RMSNorm hidden states of golden_smol_nf4.json
              against exact NF4_LUT7_G32 49,152-vocab argmax.
  - Study 2b: Distribution-fitted 4-bit (16-level) & 3-bit (8-level) Lloyd-Max LUT7
              codebooks vs standard NF4_LUT7 (SQNR dB, MSE, index entropy H0).
"""
import json
import os
import time
import numpy as np
import torch
from safetensors.torch import load_file
from transformers import AutoModelForCausalLM, AutoTokenizer

HOST_DIR  = os.path.dirname(os.path.abspath(__file__))
MODEL_DIR = os.path.join(HOST_DIR, "hf_model")
NF4_BIN   = os.path.join(HOST_DIR, "smollm2_135m_instruct.nf4bin")
GOLD_JSON = os.path.join(HOST_DIR, "golden_smol_nf4.json")

NF4_LUT7 = np.array([-63, -44, -33, -25, -18, -12, -6, 0, 5, 10, 16, 21, 28, 35, 46, 63], dtype=np.float32)
BEAT_OFF_WTE = 8496 + 30 * 117504
SCALE_BASE_SHIFT = 7


def entropy_bits(idx: np.ndarray, n_bins: int) -> float:
    cnt = np.bincount(idx.ravel(), minlength=n_bins).astype(np.float64)
    p = cnt[cnt > 0] / cnt.sum()
    return float(-np.sum(p * np.log2(p)))


def fit_lloyd_max_lut7(samples: np.ndarray, k: int, iters: int = 25) -> np.ndarray:
    """1D Lloyd-Max quantizer on normalized [-1, +1] group-32 weights, snapped to int7 [-63..+63]."""
    qs = np.linspace(0.5 / k, 1.0 - 0.5 / k, k)
    c = np.quantile(samples, qs).astype(np.float32)
    for _ in range(iters):
        mids = 0.5 * (c[:-1] + c[1:])
        lbl = np.searchsorted(mids, samples)
        for j in range(k):
            mask = (lbl == j)
            if np.any(mask):
                c[j] = float(np.mean(samples[mask]))
    c = np.clip(np.round(c * 63.0), -63, 63).astype(np.int32)
    c = np.sort(c)
    return c.astype(np.float32)


def eval_lut_on_matrix(w: np.ndarray, lut: np.ndarray):
    out_d, in_d = w.shape
    wg = w.reshape(out_d, in_d // 32, 32)
    amax = np.maximum(np.max(np.abs(wg), axis=2), 1e-7)
    max_c = float(np.max(np.abs(lut)))
    scale = amax / max_c
    norm = wg / scale[:, :, None]
    mids = 0.5 * (lut[:-1] + lut[1:])
    idx = np.searchsorted(mids, norm).astype(np.uint8)
    wq = lut[idx] * scale[:, :, None]
    err = wg - wq
    mse = float(np.mean(err * err))
    sig = float(np.mean(wg * wg))
    sqnr = 10.0 * np.log10(sig / max(mse, 1e-18))
    h0 = entropy_bits(idx, len(lut))
    return sqnr, mse, h0


def load_wte_nf4_dequant():
    """Unpack exact wte [49152, 576] from smollm2_135m_instruct.nf4bin."""
    n_blk = (49152 * 18) // 16
    raw = np.fromfile(NF4_BIN, dtype=np.uint8, count=n_blk * 17 * 16, offset=BEAT_OFF_WTE * 16)
    raw = raw.reshape(n_blk, 17, 16)
    sc_b = raw[:, 0, :]  # [n_blk, 16]
    e = (sc_b >> 4).astype(np.int32)
    m = (sc_b & 0x0F).astype(np.int32)
    sc = (16.0 + m.astype(np.float32)) / np.ldexp(np.ones_like(m, dtype=np.float32), e + SCALE_BASE_SHIFT)
    wb = raw[:, 1:, :]  # [n_blk, 16, 16]
    lo = wb & 0x0F
    hi = wb >> 4
    idx = np.empty((n_blk, 16, 32), dtype=np.uint8)
    idx[:, :, 0::2] = lo
    idx[:, :, 1::2] = hi
    w = (NF4_LUT7[idx] * sc[:, :, None]).reshape(49152, 576)
    return w


def study_2b_codebooks():
    print("=" * 72)
    print("STUDY 2b: Distribution-Fitted 4-Bit & 3-Bit LUT7 Codebooks vs NF4_LUT7")
    print("=" * 72)
    sd = load_file(os.path.join(MODEL_DIR, "model.safetensors"))
    # Collect representative normalized group-32 samples across layers 0, 7, 15, 22, 29 + wte
    sample_chunks = []
    eval_mats = {}
    for l in (0, 7, 15, 22, 29):
        for k, short in [
            (f"model.layers.{l}.self_attn.q_proj.weight", f"L{l}.Wq"),
            (f"model.layers.{l}.mlp.gate_proj.weight", f"L{l}.Wgate"),
            (f"model.layers.{l}.mlp.down_proj.weight", f"L{l}.Wdown"),
        ]:
            w = sd[k].float().numpy()
            if l in (0, 15, 29):
                eval_mats[short] = w
            wg = w.reshape(-1, 32)
            amax = np.maximum(np.max(np.abs(wg), axis=1, keepdims=True), 1e-7)
            sample_chunks.append((wg / amax).ravel()[::16])
    wte = sd["model.embed_tokens.weight"].float().numpy()
    eval_mats["wte"] = wte[:8192]
    wg_w = wte[:8192].reshape(-1, 32)
    sample_chunks.append((wg_w / np.maximum(np.max(np.abs(wg_w), axis=1, keepdims=True), 1e-7)).ravel()[::16])
    samples = np.concatenate(sample_chunks)
    print(f"Fitted on {len(samples):,} normalized group-32 weights from hf_model")

    lut4_fit = fit_lloyd_max_lut7(samples, 16)
    lut3_fit = fit_lloyd_max_lut7(samples, 8)
    print(f"  Standard NF4_LUT7 (4b): {NF4_LUT7.astype(int).tolist()}")
    print(f"  Fitted   LUT4     (4b): {lut4_fit.astype(int).tolist()}")
    print(f"  Fitted   LUT3     (3b): {lut3_fit.astype(int).tolist()}")

    print(f"\n{'Matrix':<12} | {'NF4 SQNR':>9} {'H0':>6} | {'Fit4 SQNR':>9} {'H0':>6} {'Gain':>7} | {'Fit3 SQNR':>9} {'H0':>6}")
    print("-" * 78)
    s_nf4, s_f4, s_f3 = [], [], []
    for name, w in eval_mats.items():
        q0, _, h0 = eval_lut_on_matrix(w, NF4_LUT7)
        q4, _, h4 = eval_lut_on_matrix(w, lut4_fit)
        q3, _, h3 = eval_lut_on_matrix(w, lut3_fit)
        s_nf4.append(q0); s_f4.append(q4); s_f3.append(q3)
        print(f"{name:<12} | {q0:8.2f}dB {h0:5.3f} | {q4:8.2f}dB {h4:5.3f} {q4-q0:+6.2f}dB | {q3:8.2f}dB {h3:5.3f}")
    print("-" * 78)
    print(f"{'AVERAGE':<12} | {np.mean(s_nf4):8.2f}dB        | {np.mean(s_f4):8.2f}dB        {np.mean(s_f4)-np.mean(s_nf4):+6.2f}dB | {np.mean(s_f3):8.2f}dB")


def study_2a_lm_head():
    print("\n" + "=" * 72)
    print("STUDY 2a: LM-Head Coarse-to-Fine Pre-Filter (49,152 Vocab, 40 Golden Steps)")
    print("=" * 72)
    with open(GOLD_JSON) as f:
        gold = json.load(f)
    prompt_ids = gold["prompt_ids"]
    gen_ids = gold["gen_ids"]
    seq_ids = prompt_ids + gen_ids[:-1]  # 40 prefill + 39 decode inputs -> last 40 positions predict gen_ids[0..39]

    t0 = time.time()
    model = AutoModelForCausalLM.from_pretrained(MODEL_DIR, dtype=torch.float32)
    model.eval()
    with torch.no_grad():
        inp = torch.tensor([seq_ids], dtype=torch.long)
        out = model.model(inp)
        # Final RMSNorm output at the 40 prediction positions: [len(prompt_ids)-1 .. end]
        h_all = out.last_hidden_state[0, len(prompt_ids) - 1 :, :].numpy()  # [40, 576]
    print(f"Captured {h_all.shape[0]} final-RMSNorm hidden states in {time.time()-t0:.2f}s")

    wte = load_wte_nf4_dequant()  # [49152, 576] exact NF4 weights
    exact_logits = h_all @ wte.T  # [40, 49152]
    exact_top1 = np.argmax(exact_logits, axis=1)
    # Also check agreement vs golden_smol_nf4 gen_ids (FP32 hidden states vs integer hidden states)
    fp_vs_gold = int(np.sum(exact_top1 == np.array(gen_ids[:len(exact_top1)])))
    print(f"Reference sanity: FP32 hidden @ NF4 wte matches {fp_vs_gold}/{len(exact_top1)} golden IDs; evaluating pre-filters vs exact NF4 top-1:")

    # Pre-filter 1: 2-bit per-group-32 coarse weights (4 levels: -3, -1, +1, +3)
    wg = wte.reshape(49152, 18, 32)
    sc2 = np.maximum(np.max(np.abs(wg), axis=2, keepdims=True), 1e-7) / 3.0
    lut2 = np.array([-3.0, -1.0, 1.0, 3.0], dtype=np.float32)
    idx2 = np.searchsorted(np.array([-2.0, 0.0, 2.0], dtype=np.float32), wg / sc2)
    wte_2b = (lut2[idx2] * sc2).reshape(49152, 576)
    logits_2b = h_all @ wte_2b.T

    # Pre-filter 2: 1-bit sign weights (per-row mean abs scale * sign(w))
    row_sc = np.mean(np.abs(wte), axis=1, keepdims=True)
    wte_1b = np.where(wte >= 0, 1.0, -1.0).astype(np.float32) * row_sc
    logits_1b = h_all @ wte_1b.T

    # Pre-filter 3 & 4: Zero-extra-storage sub-dimension scan (first 144 dims = 25%, first 288 dims = 50% of existing wte!)
    logits_d144 = h_all[:, :144] @ wte[:, :144].T
    logits_d288 = h_all[:, :288] @ wte[:, :288].T

    # Pre-filter 5: Variance-ordered sub-dim (top 144 & 288 highest-energy channels of wte, zero extra storage if reordered!)
    ch_var = np.var(wte, axis=0)
    top_ch = np.argsort(ch_var)[::-1]
    logits_v144 = h_all[:, top_ch[:144]] @ wte[:, top_ch[:144]].T
    logits_v288 = h_all[:, top_ch[:288]] @ wte[:, top_ch[:288]].T

    schemes = [
        ("2-bit G32 (+7.1MB)",  logits_2b,   0.53, (16, 32, 64, 128, 256)),
        ("1-bit sign (+3.5MB)", logits_1b,   0.76, (32, 64, 128, 256, 512, 1024)),
        ("Sub-dim 144 (0B)",    logits_d144, 0.75, (64, 128, 256, 512, 1024, 2048)),
        ("Sub-dim 288 (0B)",    logits_d288, 0.50, (32, 64, 128, 256, 512, 1024)),
        ("TopVar 144 (0B)",     logits_v144, 0.75, (64, 128, 256, 512, 1024, 2048)),
        ("TopVar 288 (0B)",     logits_v288, 0.50, (32, 64, 128, 256, 512, 1024)),
    ]

    print(f"\n{'Pre-Filter Scheme':<22} | {'Top-K':>5} | {'Top-1 Hit':>10} | {'Worst Rank':>10} | {'LM Bytes Saved':>14}")
    print("-" * 76)
    for name, sc_mat, base_save, ks in schemes:
        # Rank of exact_top1 in pre-filter scores
        ranks = np.sum(sc_mat > sc_mat[np.arange(len(exact_top1)), exact_top1][:, None], axis=1) + 1
        worst_r = int(np.max(ranks))
        for k in ks:
            hits = int(np.sum(ranks <= k))
            # Net byte saving accounting for Top-K exact rescore
            net_save = (base_save - k / 49152.0) * 100.0
            print(f"{name:<22} | {k:5d} | {hits:4d}/{len(exact_top1):<4d} | {worst_r:10d} | {net_save:13.1f}%")
        print("-" * 76)


if __name__ == "__main__":
    study_2b_codebooks()
    study_2a_lm_head()
