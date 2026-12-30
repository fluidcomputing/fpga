#!/usr/bin/env python3
"""
Bit-Exact Exporter & Hardware Golden Vector Generator for FLUID-SmolLM2-135M (P4b AWQ + NF4_LUT7_G32).

Format: NF4_LUT7_G32 (4.25 bits/weight, 0 padding across ALL SmolLM2-135M dimensions!):
  - Every 16 consecutive groups of 32 weights (512 weights) = 17 x 128-bit DDR3 beats:
      Beat 0     : 16 x 8-bit E4M4 scales (byte g = {e[3:0], m[3:0]}, M = 16 + m, scale = M / 2^(e + 7))
      Beats 1..16: 32 x 4-bit NF4 indices per beat (bits [4*k +: 4] -> NF4_LUT7[idx] in [-63..+63])
  - NF4_LUT7[0..15] = [-63, -44, -33, -25, -18, -12, -6, 0, 5, 10, 16, 21, 28, 35, 46, 63]
  - Zero-overhead AWQ channel scaling (gamma1 <-> QKV, gamma2 <-> Gate/Up, W_up <-> W_down).

DDR3 Beat Layout (1 beat = 16 bytes, relative to cap_base):
  Beat 0 .. 7                 : Header (128 B, magic "FLSMOLN4")
  Beat 8 .. 4,399             : ln_gamma (61 x 576 x int16 = 4,392 beats; 72 beats/vector)
  Beat 4,400 .. 8,495         : rope_cos_sin (512 x 32 x {cos16, sin16} = 4,096 beats; 8 beats/pos)
  Beat 8,496 .. 3,533,615     : 30 layers x 117,504 beats/layer (Wq, Wk, Wv, Wo, Wgate, Wup, Wdown)
  Beat 3,533,616 .. 4,473,647 : Tied wte (49,152 x 18 groups = 55,296 x 17 = 940,032 beats)
  Total weights image         : 4,473,648 beats = 71,578,368 B = 68.26 MB (-20.3% vs Q5_B128!)
"""
import json
import math
import os
import struct
import time
import numpy as np
from safetensors.torch import load_file
from transformers import AutoTokenizer

HOST_DIR  = os.path.dirname(os.path.abspath(__file__))
MODEL_DIR = os.path.join(HOST_DIR, "hf_model")
OUT_BIN   = os.path.join(HOST_DIR, "smollm2_135m_instruct.nf4bin")
OUT_GOLD  = os.path.join(HOST_DIR, "golden_smol_nf4.json")
SIM_DIR   = os.path.normpath(os.path.join(HOST_DIR, "..", "sim", "sim_data"))

GAM_FRAC         = 12
ROPE_FRAC        = 14
SCALE_BASE_SHIFT = 7  # scale = (16 + m) / 2^(e + 7) for NF4_LUT7 [-63..+63]

NF4_LUT7 = np.array([-63, -44, -33, -25, -18, -12, -6, 0, 5, 10, 16, 21, 28, 35, 46, 63], dtype=np.int8)
SIG_LUT  = np.clip(np.round((1.0 / (1.0 + np.exp(-np.arange(-256, 256) / 32.0))) * 32768.0), 0, 32768).astype(np.int64)
EXP_LUT  = np.clip(np.round(np.exp(-np.arange(256, dtype=np.float64) / 16.0) * 255.0), 0, 255).astype(np.int64)

# Exact 128-bit beat offsets (relative to cap_base in beats!)
BEAT_OFF_GAMMA  = 8
BEAT_OFF_ROPE   = 4400
BEAT_OFF_LAYERS = 8496
LAYER_BEATS     = 117504  # 11016 + 3672 + 3672 + 11016 + 29376 + 29376 + 29376
BEAT_OFF_WTE    = BEAT_OFF_LAYERS + 30 * LAYER_BEATS  # 3,533,616
WTE_BEATS       = (49152 * 18 // 16) * 17             # 940,032
TOTAL_IMG_BEATS = BEAT_OFF_WTE + WTE_BEATS            # 4,473,648


def encode_e4m4_scale(scale_f: np.ndarray):
    s = np.clip(scale_f, 16.0 / (1 << (15 + SCALE_BASE_SHIFT)), 31.0 / (1 << SCALE_BASE_SHIFT))
    e = np.clip(np.floor(4.0 - SCALE_BASE_SHIFT - np.log2(s)).astype(np.int32), 0, 15)
    M = np.round(s * (1 << (e + SCALE_BASE_SHIFT))).astype(np.int32)
    over = M >= 32
    M = np.where(over & (e > 0), 16, np.clip(M, 16, 31))
    e = np.where(over & (e > 0), e - 1, e)
    m = (M - 16).astype(np.uint8)
    e = e.astype(np.uint8)
    eff = M.astype(np.float32) / (1 << (e.astype(np.int32) + SCALE_BASE_SHIFT))
    return e, m, eff


def quantize_nf4_g32(w_f32: np.ndarray):
    out_d, in_d = w_f32.shape
    assert in_d % 32 == 0 and (out_d * (in_d // 32)) % 16 == 0
    n_grp = in_d // 32
    wg = w_f32.reshape(out_d, n_grp, 32)
    lut_f = NF4_LUT7.astype(np.float32)
    amax = np.max(np.abs(wg), axis=2)

    def map_to_lut(eff):
        norm = wg / eff[:, :, None]
        idx = np.empty((out_d, n_grp, 32), dtype=np.uint8)
        for r0 in range(0, out_d, 4096):
            r1 = min(r0 + 4096, out_d)
            d = np.abs(norm[r0:r1, :, :, None] - lut_f[None, None, None, :])
            idx[r0:r1] = np.argmin(d, axis=-1).astype(np.uint8)
        return idx

    best_e, best_m, best_eff = encode_e4m4_scale(np.maximum(amax / 63.0, 1e-7))
    best_idx = map_to_lut(best_eff)
    best_err = np.sum((wg - lut_f[best_idx] * best_eff[:, :, None]) ** 2, axis=2)
    for alpha in (0.94, 0.88, 0.82):
        e, m, eff = encode_e4m4_scale(np.maximum((amax * alpha) / 63.0, 1e-7))
        idx = map_to_lut(eff)
        err = np.sum((wg - lut_f[idx] * eff[:, :, None]) ** 2, axis=2)
        better = err < best_err
        best_err = np.where(better, err, best_err)
        best_e = np.where(better, e, best_e)
        best_m = np.where(better, m, best_m)
        best_idx = np.where(better[:, :, None], idx, best_idx)
    wq = NF4_LUT7[best_idx].astype(np.int8)
    return best_idx, wq, best_e, best_m


def pack_nf4_g32_bytes(idx: np.ndarray, e: np.ndarray, m: np.ndarray) -> bytes:
    """Pack [out_d, n_grp, 32] uint8 (0..15) + (e, m) into 17-beat superblocks."""
    out_d, n_grp, _ = idx.shape
    total_grps = out_d * n_grp
    assert total_grps % 16 == 0
    n_blk = total_grps // 16

    idx_b = idx.reshape(n_blk, 16, 32)
    e_b = e.reshape(n_blk, 16)
    m_b = m.reshape(n_blk, 16)

    # Beat 0: 16 scale bytes (byte g = (e << 4) | m)
    sc_bytes = ((e_b << 4) | m_b).astype(np.uint8)  # [n_blk, 16]
    # Beats 1..16: 32 nibbles -> 16 bytes (byte j = (idx[2j+1] << 4) | idx[2j])
    w_bytes = ((idx_b[:, :, 1::2] << 4) | idx_b[:, :, 0::2]).astype(np.uint8)  # [n_blk, 16, 16]

    out = np.empty((n_blk, 17, 16), dtype=np.uint8)
    out[:, 0, :] = sc_bytes
    out[:, 1:, :] = w_bytes
    return out.tobytes()


def collect_awq_scales(sd, tok):
    calib_texts = [
        "An FPGA (Field-Programmable Gate Array) is an integrated circuit designed to be configured by a customer or a designer after manufacturing.",
        "Gravity is a fundamental interaction which causes mutual attraction between all things that have mass or energy.",
        "Photosynthesis is the biological process by which plants, algae, and some bacteria convert light energy into chemical energy.",
        "The sky appears blue because shorter wavelengths of sunlight are scattered more strongly by gases in Earth's atmosphere.",
        "Computer architecture defines the rules and methods that describe the functionality and implementation of computer systems.",
        "In mathematics, a prime number is a natural number greater than 1 that is not a product of two smaller natural numbers.",
    ]
    wte = sd["model.embed_tokens.weight"].float().numpy()
    layers_fp = []
    for l in range(30):
        p = f"model.layers.{l}."
        layers_fp.append({
            "g1": sd[p + "input_layernorm.weight"].float().numpy(),
            "g2": sd[p + "post_attention_layernorm.weight"].float().numpy(),
            "wq": sd[p + "self_attn.q_proj.weight"].float().numpy(),
            "wk": sd[p + "self_attn.k_proj.weight"].float().numpy(),
            "wv": sd[p + "self_attn.v_proj.weight"].float().numpy(),
            "wo": sd[p + "self_attn.o_proj.weight"].float().numpy(),
            "wg": sd[p + "mlp.gate_proj.weight"].float().numpy(),
            "wu": sd[p + "mlp.up_proj.weight"].float().numpy(),
            "wd": sd[p + "mlp.down_proj.weight"].float().numpy(),
        })

    def rms(x, g):
        return x * (1.0 / np.sqrt(np.mean(x * x, axis=-1, keepdims=True) + 1e-5)) * g

    freqs = 1.0 / (100000.0 ** (np.arange(0, 32, dtype=np.float32) * 2.0 / 64.0))
    def rope_fp(v, n_h, seq_len):
        ang = np.arange(seq_len, dtype=np.float32)[:, None] * freqs[None, :]
        c, s = np.cos(ang)[:, None, :], np.sin(ang)[:, None, :]
        vh = v.reshape(seq_len, n_h, 64)
        x0, x1 = vh[:, :, :32], vh[:, :, 32:]
        return np.concatenate([x0 * c - x1 * s, x1 * c + x0 * s], axis=-1).reshape(seq_len, -1)

    s_ln1 = [np.zeros(576, dtype=np.float64) for _ in range(30)]
    s_ln2 = [np.zeros(576, dtype=np.float64) for _ in range(30)]
    s_sw  = [np.zeros(1536, dtype=np.float64) for _ in range(30)]
    n_tok = 0
    for txt in calib_texts:
        ids = tok.encode(txt)
        T = len(ids)
        n_tok += T
        x = wte[ids]
        for l in range(30):
            L = layers_fp[l]
            h1 = rms(x, L["g1"])
            s_ln1[l] += np.sum(np.abs(h1), axis=0)
            q = rope_fp(h1 @ L["wq"].T, 9, T).reshape(T, 9, 64)
            k = rope_fp(h1 @ L["wk"].T, 3, T).reshape(T, 3, 64)
            v = (h1 @ L["wv"].T).reshape(T, 3, 64)
            ao = np.zeros((T, 9, 64), dtype=np.float32)
            mask = np.triu(np.full((T, T), -1e9, dtype=np.float32), 1)
            for h in range(9):
                kvh = h // 3
                sc = (q[:, h, :] @ k[:, kvh, :].T) / 8.0 + mask
                sc -= sc.max(axis=-1, keepdims=True)
                w = np.exp(sc)
                w /= w.sum(axis=-1, keepdims=True)
                ao[:, h, :] = w @ v[:, kvh, :]
            x = x + ao.reshape(T, 576) @ L["wo"].T
            h2 = rms(x, L["g2"])
            s_ln2[l] += np.sum(np.abs(h2), axis=0)
            g = h2 @ L["wg"].T
            u = h2 @ L["wu"].T
            sw = (g / (1.0 + np.exp(-g))) * u
            s_sw[l] += np.sum(np.abs(sw), axis=0)
            x = x + sw @ L["wd"].T

    def mk_sc(mag):
        s = np.maximum(mag / n_tok, 1e-4) ** 0.5
        s = s / np.sqrt(np.max(s) * np.min(s))
        return np.clip(s, 0.25, 4.0).astype(np.float32)

    return [mk_sc(s) for s in s_ln1], [mk_sc(s) for s in s_ln2], [mk_sc(s) for s in s_sw]


# ---- Exact Hardware-Matched Integer Ops (100% identical to Verilog RTL!) ----

def hw_dyn_quant_g32(x_q16: np.ndarray):
    n_grp = len(x_q16) // 32
    xg = x_q16.reshape(n_grp, 32).astype(np.int64)
    amax = np.max(np.abs(xg), axis=1)
    xq = np.zeros((n_grp, 32), dtype=np.int8)
    sx = np.zeros(n_grp, dtype=np.int64)
    for g in range(n_grp):
        a = int(amax[g])
        if a > 0:
            inv_step = (127 << 28) // a
            q = (xg[g] * inv_step + (1 << 27)) >> 28
            xq[g] = np.clip(q, -127, 127).astype(np.int8)
            sx[g] = ((a << 7) + 63) // 127
    return xq, sx


def hw_dyn_quant_vec(x_q16: np.ndarray):
    x = x_q16.astype(np.int64)
    a = int(np.max(np.abs(x)))
    if a == 0:
        return np.zeros_like(x_q16, dtype=np.int8), 0
    inv_step = (127 << 28) // a
    q = (x * inv_step + (1 << 27)) >> 28
    return np.clip(q, -127, 127).astype(np.int8), ((a << 7) + 63) // 127


def hw_linear_nf4(x_q16: np.ndarray, wq: np.ndarray, e: np.ndarray, m: np.ndarray) -> np.ndarray:
    xg, sx = hw_dyn_quant_g32(x_q16)
    dot32 = np.einsum("ogk,gk->og", wq.astype(np.int32), xg.astype(np.int32), optimize=True).astype(np.int64)
    M = 16 + m.astype(np.int64)
    sh = e.astype(np.int64) + 10  # SCALE_BASE_SHIFT(7) + 7(sx) - 4(guard) = 10!
    term = (dot32 * M * sx[None, :]) >> sh
    y_q16 = (np.sum(term, axis=1) + 8) >> 4
    return np.clip(y_q16, -(1 << 30), (1 << 30)).astype(np.int32)


def hw_embed_nf4(tok_id: int, wte_wq, wte_e, wte_m) -> np.ndarray:
    M = (16 + wte_m[tok_id].astype(np.int64))[:, None]
    e = wte_e[tok_id].astype(np.int64)[:, None]
    num = wte_wq[tok_id].astype(np.int64) * M
    # Q15.16 = num * 2^(16 - (e + 7)) = num * 2^(9 - e)
    return np.where(e <= 9, num << np.maximum(9 - e, 0), num >> np.maximum(e - 9, 0)).reshape(-1).astype(np.int32)


def hw_rmsnorm(x_q16: np.ndarray, gamma_q12: np.ndarray) -> np.ndarray:
    x14 = (x_q16.astype(np.int64) + 2) >> 2
    ms_q28 = int(np.sum(x14 * x14)) // len(x_q16) + 2684
    rms_q14 = math.isqrt(max(ms_q28, 1))
    inv_rms_q16 = (1 << 30) // max(rms_q14, 1)
    x_norm_q16 = (x_q16.astype(np.int64) * inv_rms_q16 + (1 << 15)) >> 16
    y_q16 = (x_norm_q16 * gamma_q12.astype(np.int64) + (1 << 11)) >> 12
    return np.clip(y_q16, -(1 << 30), (1 << 30)).astype(np.int32)


def hw_rope(vec_q16: np.ndarray, n_heads: int, cos_row: np.ndarray, sin_row: np.ndarray) -> np.ndarray:
    out = vec_q16.reshape(n_heads, 64).astype(np.int64)
    x0, x1 = out[:, :32], out[:, 32:]
    c, s = cos_row[None, :].astype(np.int64), sin_row[None, :].astype(np.int64)
    y0 = (x0 * c - x1 * s + (1 << (ROPE_FRAC - 1))) >> ROPE_FRAC
    y1 = (x1 * c + x0 * s + (1 << (ROPE_FRAC - 1))) >> ROPE_FRAC
    return np.concatenate([y0, y1], axis=1).reshape(-1).astype(np.int32)


def hw_swiglu(gate_q16: np.ndarray, up_q16: np.ndarray) -> np.ndarray:
    g = gate_q16.astype(np.int64)
    idx = np.clip((g >> 11) + 256, 0, 511)
    silu_q16 = (g * SIG_LUT[idx] + (1 << 14)) >> 15
    prod_q16 = (silu_q16 * up_q16.astype(np.int64) + (1 << 15)) >> 16
    return np.clip(prod_q16, -(1 << 30), (1 << 30)).astype(np.int32)


def hw_gqa_attention(q_q16, k_cache_q8, k_sc, v_cache_q8, v_sc, pos):
    out = np.zeros(9 * 64, dtype=np.int32)
    q_h = q_q16.reshape(9, 64)
    for h in range(9):
        kvh = h // 3
        qh = q_h[h].astype(np.int64)
        dots = (k_cache_q8[kvh, :pos+1].astype(np.int64) @ qh) >> 10
        scores_q4 = np.clip((dots * k_sc[kvh, :pos+1] + (1 << 27)) >> 28, -32767, 32767)
        m = int(np.max(scores_q4))
        w = EXP_LUT[np.clip(m - scores_q4, 0, 255)]
        sum_w = max(int(np.sum(w)), 1)
        inv_sum_q20 = (1 << 20) // sum_w
        wv = (w * v_sc[kvh, :pos+1]) >> 7
        acc = (wv[:, None] * v_cache_q8[kvh, :pos+1].astype(np.int64)).sum(axis=0)
        out[h*64:(h+1)*64] = np.clip((acc * inv_sum_q20 + (1 << 19)) >> 20, -(1 << 30), (1 << 30))
    return out


def main():
    os.makedirs(SIM_DIR, exist_ok=True)
    t0 = time.time()
    tok = AutoTokenizer.from_pretrained(MODEL_DIR)
    sd = load_file(f"{MODEL_DIR}/model.safetensors")

    sc_ln1, sc_ln2, sc_sw = collect_awq_scales(sd, tok)
    print(f"Collected AWQ scales in {time.time()-t0:.2f} s")

    t1 = time.time()
    wte_idx, wte_wq, wte_e, wte_m = quantize_nf4_g32(sd["model.embed_tokens.weight"].float().numpy())
    ln_f_g = np.clip(np.round(sd["model.norm.weight"].float().numpy() * 4096), -32767, 32767).astype(np.int16)

    freqs = 1.0 / (100000.0 ** (np.arange(0, 32, dtype=np.float64) * 2.0 / 64.0))
    ang = np.arange(512, dtype=np.float64)[:, None] * freqs[None, :]
    cos_q14 = np.clip(np.round(np.cos(ang) * (1 << ROPE_FRAC)), -16384, 16384).astype(np.int16)
    sin_q14 = np.clip(np.round(np.sin(ang) * (1 << ROPE_FRAC)), -16384, 16384).astype(np.int16)

    layers = []
    for l in range(30):
        p = f"model.layers.{l}"
        s1, s2, ssw = sc_ln1[l], sc_ln2[l], sc_sw[l]
        L = {
            "ln1": np.clip(np.round((sd[f"{p}.input_layernorm.weight"].float().numpy() / s1) * 4096), -32767, 32767).astype(np.int16),
            "ln2": np.clip(np.round((sd[f"{p}.post_attention_layernorm.weight"].float().numpy() / s2) * 4096), -32767, 32767).astype(np.int16),
            "q":    quantize_nf4_g32(sd[f"{p}.self_attn.q_proj.weight"].float().numpy() * s1[None, :]),
            "k":    quantize_nf4_g32(sd[f"{p}.self_attn.k_proj.weight"].float().numpy() * s1[None, :]),
            "v":    quantize_nf4_g32(sd[f"{p}.self_attn.v_proj.weight"].float().numpy() * s1[None, :]),
            "o":    quantize_nf4_g32(sd[f"{p}.self_attn.o_proj.weight"].float().numpy()),
            "gate": quantize_nf4_g32(sd[f"{p}.mlp.gate_proj.weight"].float().numpy() * s2[None, :]),
            "up":   quantize_nf4_g32((sd[f"{p}.mlp.up_proj.weight"].float().numpy() * s2[None, :]) / ssw[:, None]),
            "down": quantize_nf4_g32(sd[f"{p}.mlp.down_proj.weight"].float().numpy() * ssw[None, :]),
        }
        layers.append(L)
    print(f"Quantized all 30 AWQ NF4_LUT7_G32 layers + WTE in {time.time()-t1:.2f} s")

    # Write 128-bit beat-aligned NF4 binary image
    t2 = time.time()
    with open(OUT_BIN, "wb") as f:
        hdr = struct.pack("<8sIIIIIIII", b"FLSMOLN4", 30, 576, 9, 3, 1536, 49152, 512, TOTAL_IMG_BEATS)
        f.write(hdr + b"\x00" * (128 - len(hdr)))
        assert f.tell() == BEAT_OFF_GAMMA * 16

        for l in range(30):
            f.write(layers[l]["ln1"].astype("<i2").tobytes())
            f.write(layers[l]["ln2"].astype("<i2").tobytes())
        f.write(ln_f_g.astype("<i2").tobytes())
        assert f.tell() == BEAT_OFF_ROPE * 16

        rope_inter = np.empty((512, 32, 2), dtype="<i2")
        rope_inter[:, :, 0] = cos_q14
        rope_inter[:, :, 1] = sin_q14
        f.write(rope_inter.tobytes())
        assert f.tell() == BEAT_OFF_LAYERS * 16

        for l in range(30):
            for name in ("q", "k", "v", "o", "gate", "up", "down"):
                idx, _, e, m = layers[l][name]
                f.write(pack_nf4_g32_bytes(idx, e, m))
        assert f.tell() == BEAT_OFF_WTE * 16

        f.write(pack_nf4_g32_bytes(wte_idx, wte_e, wte_m))
        assert f.tell() == TOTAL_IMG_BEATS * 16

    sz = os.path.getsize(OUT_BIN)
    print(f"Wrote {OUT_BIN}: {sz:,} bytes ({sz/(1024*1024):.2f} MB, {TOTAL_IMG_BEATS:,} beats) in {time.time()-t2:.2f} s!")

    # Write compact Layer-0 + WTE[0..15] hex slices for iverilog!
    data = open(OUT_BIN, "rb").read()
    def write_beats_hex(path, start_beat, count):
        arr = np.frombuffer(data, dtype="<u8", count=count*2, offset=start_beat*16).reshape(count, 2)
        with open(path, "w") as f:
            for lo, hi in arr:
                f.write(f"{int(hi):016x}{int(lo):016x}\n")

    write_beats_hex(f"{SIM_DIR}/l0_nf4_beats.hex", 0, BEAT_OFF_LAYERS + LAYER_BEATS)
    write_beats_hex(f"{SIM_DIR}/wte16_nf4_beats.hex", BEAT_OFF_WTE, (16 * 18 // 16) * 17)  # 306 beats
    print(f"Wrote sim hex slices: l0_nf4_beats.hex ({BEAT_OFF_LAYERS + LAYER_BEATS} beats), wte16_nf4_beats.hex (306 beats)")

    # Compute exact Layer-0 1-layer traces for tb_smol_verify.v (tok=1 pos=0, tok=2 pos=1, VOCAB=16!)
    kc1 = np.zeros((3, 512, 64), np.int8); vc1 = np.zeros((3, 512, 64), np.int8)
    ks1 = np.zeros((3, 512), np.int64);    vs1 = np.zeros((3, 512), np.int64)
    sim_traces = {}
    for pos, tid in [(0, 1), (1, 2)]:
        x = hw_embed_nf4(tid, wte_wq, wte_e, wte_m)
        L = layers[0]
        xn = hw_rmsnorm(x, L["ln1"])
        q_raw = hw_linear_nf4(xn, *L["q"][1:])
        k_raw = hw_linear_nf4(xn, *L["k"][1:])
        v     = hw_linear_nf4(xn, *L["v"][1:])
        q = hw_rope(q_raw, 9, cos_q14[pos], sin_q14[pos])
        k = hw_rope(k_raw, 3, cos_q14[pos], sin_q14[pos])
        for kvh in range(3):
            kc1[kvh, pos], ks1[kvh, pos] = hw_dyn_quant_vec(k[kvh*64:(kvh+1)*64])
            vc1[kvh, pos], vs1[kvh, pos] = hw_dyn_quant_vec(v[kvh*64:(kvh+1)*64])
        attn = hw_gqa_attention(q, kc1, ks1, vc1, vs1, pos)
        wo = hw_linear_nf4(attn, *L["o"][1:])
        x1 = (x.astype(np.int64) + wo.astype(np.int64)).astype(np.int32)
        xn2 = hw_rmsnorm(x1, L["ln2"])
        gate = hw_linear_nf4(xn2, *L["gate"][1:])
        up = hw_linear_nf4(xn2, *L["up"][1:])
        sw = hw_swiglu(gate, up)
        dn = hw_linear_nf4(sw, *L["down"][1:])
        l0_out = (x1.astype(np.int64) + dn.astype(np.int64)).astype(np.int32)
        xf = hw_rmsnorm(l0_out, ln_f_g)
        logits16 = hw_linear_nf4(xf, wte_wq[:16], wte_e[:16], wte_m[:16])
        best16 = int(np.argmax(logits16))
        sim_traces[f"pos{pos}"] = {
            "tok_id": tid, "pos": pos,
            "embed": x[:4].tolist(), "ln1": xn[:4].tolist(), "q_raw": q_raw[:4].tolist(),
            "q_rope": q[:4].tolist(), "k_rope": k[:4].tolist(), "v": v[:4].tolist(),
            "attn": attn[:4].tolist(), "x1": x1[:4].tolist(), "ln2": xn2[:4].tolist(),
            "gate": gate[:4].tolist(), "up": up[:4].tolist(), "swiglu": sw[:4].tolist(),
            "l0_out": l0_out[:4].tolist(), "best16_id": best16, "best16_logit": int(logits16[best16]),
        }
        print(f"SIM L0 pos={pos} tok={tid}: embed={x[:4].tolist()} l0_out={l0_out[:4].tolist()} best16=({best16}, {int(logits16[best16])})")

    # Run full 30-layer golden prompt verification
    msgs = [{"role": "user", "content": "What is an FPGA in two short sentences?"}]
    prompt_ids = tok.encode(tok.apply_chat_template(msgs, tokenize=False, add_generation_prompt=True))
    k_c = np.zeros((30,3,512,64), np.int8); v_c = np.zeros((30,3,512,64), np.int8)
    k_s = np.zeros((30,3,512), np.int64);   v_s = np.zeros((30,3,512), np.int64)

    def step30(tid, pos, run_lm):
        x = hw_embed_nf4(tid, wte_wq, wte_e, wte_m)
        c_row, s_row = cos_q14[pos], sin_q14[pos]
        for l in range(30):
            L = layers[l]
            xn = hw_rmsnorm(x, L["ln1"])
            q = hw_rope(hw_linear_nf4(xn, *L["q"][1:]), 9, c_row, s_row)
            k = hw_rope(hw_linear_nf4(xn, *L["k"][1:]), 3, c_row, s_row)
            v = hw_linear_nf4(xn, *L["v"][1:])
            for kvh in range(3):
                k_c[l,kvh,pos], k_s[l,kvh,pos] = hw_dyn_quant_vec(k[kvh*64:(kvh+1)*64])
                v_c[l,kvh,pos], v_s[l,kvh,pos] = hw_dyn_quant_vec(v[kvh*64:(kvh+1)*64])
            attn = hw_gqa_attention(q, k_c[l], k_s[l], v_c[l], v_s[l], pos)
            x1 = np.clip(x.astype(np.int64) + hw_linear_nf4(attn, *L["o"][1:]).astype(np.int64), -(1 << 30), (1 << 30)).astype(np.int32)
            xn2 = hw_rmsnorm(x1, L["ln2"])
            sw = hw_swiglu(hw_linear_nf4(xn2, *L["gate"][1:]), hw_linear_nf4(xn2, *L["up"][1:]))
            x = np.clip(x1.astype(np.int64) + hw_linear_nf4(sw, *L["down"][1:]).astype(np.int64), -(1 << 30), (1 << 30)).astype(np.int32)
        if not run_lm:
            return 0
        xf = hw_rmsnorm(x, ln_f_g)
        logits = hw_linear_nf4(xf, wte_wq, wte_e, wte_m)
        return int(np.argmax(logits))

    t3 = time.time()
    for pos, tid in enumerate(prompt_ids[:-1]):
        step30(tid, pos, False)
    nxt = step30(prompt_ids[-1], len(prompt_ids) - 1, True)
    gen_ids = [nxt]
    for s in range(39):
        if nxt == tok.eos_token_id:
            break
        nxt = step30(nxt, len(prompt_ids) + s, True)
        gen_ids.append(nxt)
    ans = tok.decode(gen_ids)
    print(f"\n[HW-EXACT P4b AWQ NF4_LUT7_G32] ({len(gen_ids)} tok in {time.time()-t3:.1f}s):")
    print(" ", ans)

    with open(OUT_GOLD, "w") as f:
        json.dump({
            "format": "AWQ_NF4_LUT7_G32",
            "prompt": msgs[0]["content"],
            "prompt_ids": prompt_ids,
            "gen_ids": gen_ids,
            "gen_text": ans,
            "sim_l0_traces": sim_traces,
        }, f, indent=2)
    print(f"Saved golden vectors to {OUT_GOLD}")


if __name__ == "__main__":
    main()
