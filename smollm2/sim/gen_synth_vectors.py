#!/usr/bin/env python3
"""Self-contained deterministic NF4_LUT7_G32 Layer-0 + WTE vector & golden generator.

Runs with Python 3 standard library ONLY (zero PyTorch, zero HuggingFace, zero numpy).
Generates deterministic synthetic NF4 weights matching the exact `FLSMOLN4` DDR3 beat layout
and independently computes the exact bit-identical fixed-point Layer-0 forward pass
(`pos=0, tok=1` and `pos=1, tok=2`, plus 16-row `LM_HEAD` argmax) into `synth_golden.vh`
so `tb_smol_canonical.v` and `tb_smol_2board.v` run out of the box in any fresh clone.
"""

import math
import os
import struct
import sys

NF4_LUT7 = [-63, -44, -33, -25, -18, -12, -6, 0, 5, 10, 16, 21, 28, 35, 46, 63]
SIG_LUT = [
    min(32768, max(0, int(round((1.0 / (1.0 + math.exp(-x / 32.0))) * 32768.0))))
    for x in range(-256, 256)
]
EXP_LUT = [
    min(255, max(0, int(round(math.exp(-x / 16.0) * 255.0))))
    for x in range(256)
]
ROPE_FRAC = 14


def clamp(v, lo, hi):
    return lo if v < lo else (hi if v > hi else v)


def pack_nf4_matrix(rows, cols, seed):
    """Generate deterministic (idx, e, m) and exact 17-beat superblock hex lines."""
    n_grp = cols // 32
    total_grp = rows * n_grp
    assert total_grp % 16 == 0

    # Fast deterministic LCG per group (produces realistic non-zero NF4 distributions)
    st = seed & 0xFFFFFFFF
    wq_rows = []
    e_rows = []
    m_rows = []
    beats = []

    flat_e = []
    flat_m = []
    flat_idx = []

    for r in range(rows):
        row_wq = []
        row_e = []
        row_m = []
        for g in range(n_grp):
            st = (st * 1664525 + 1013904223) & 0xFFFFFFFF
            # Exponent e in 8..11 keeps Q15.16 activations cleanly in mid-range (no saturation!)
            e_val = 8 + ((st >> 28) & 3)
            m_val = (st >> 24) & 15
            row_e.append(e_val)
            row_m.append(m_val)
            flat_e.append(e_val)
            flat_m.append(m_val)

            grp_wq = []
            grp_idx = 0
            x = st ^ (r * 0x9E3779B1) ^ (g * 0x85EBCA6B)
            for k in range(32):
                x = (x * 1664525 + 1013904223) & 0xFFFFFFFF
                ni = (x >> 28) & 0xF
                grp_wq.append(NF4_LUT7[ni])
                grp_idx |= ni << (4 * k)
            row_wq.append(grp_wq)
            flat_idx.append(grp_idx)
        wq_rows.append(row_wq)
        e_rows.append(row_e)
        m_rows.append(row_m)

    # Pack 16 consecutive groups -> 17 beats (Beat 0 = 16 scale bytes, Beats 1..16 = 32x4b nibbles)
    for sb in range(0, total_grp, 16):
        sc_word = 0
        for j in range(16):
            sc_b = ((flat_e[sb + j] & 0xF) << 4) | (flat_m[sb + j] & 0xF)
            sc_word |= sc_b << (8 * j)
        beats.append(f"{sc_word:032x}")
        for j in range(16):
            beats.append(f"{flat_idx[sb + j]:032x}")

    return wq_rows, e_rows, m_rows, beats


def hw_embed(tok_id, wte_wq, wte_e, wte_m):
    out = []
    for g in range(18):
        M = 16 + wte_m[tok_id][g]
        e = wte_e[tok_id][g]
        for w in wte_wq[tok_id][g]:
            num = w * M
            v = (num << (9 - e)) if e <= 9 else (num >> (e - 9))
            out.append(v)
    return out


def hw_rmsnorm(x, gamma):
    s = 0
    for v in x:
        x14 = (v + 2) >> 2
        s += x14 * x14
    ms_q28 = s // len(x) + 2684
    rms_q14 = math.isqrt(max(ms_q28, 1))
    inv_rms_q16 = (1 << 30) // max(rms_q14, 1)
    out = []
    for v, gm in zip(x, gamma):
        xn = (v * inv_rms_q16 + (1 << 15)) >> 16
        y = (xn * gm + (1 << 11)) >> 12
        out.append(clamp(y, -(1 << 30), 1 << 30))
    return out


def hw_dyn_quant_g32(x):
    n_grp = len(x) // 32
    xq_all = []
    sx_all = []
    for g in range(n_grp):
        blk = x[g * 32 : (g + 1) * 32]
        a = max(abs(v) for v in blk)
        if a > 0:
            inv_step = (127 << 28) // a
            xq = [clamp((v * inv_step + (1 << 27)) >> 28, -127, 127) for v in blk]
            sx = ((a << 7) + 63) // 127
        else:
            xq = [0] * 32
            sx = 0
        xq_all.append(xq)
        sx_all.append(sx)
    return xq_all, sx_all


def hw_dyn_quant_vec(x):
    a = max(abs(v) for v in x)
    if a == 0:
        return [0] * len(x), 0
    inv_step = (127 << 28) // a
    xq = [clamp((v * inv_step + (1 << 27)) >> 28, -127, 127) for v in x]
    return xq, ((a << 7) + 63) // 127


def hw_linear_nf4(x, wq_rows, e_rows, m_rows):
    xq_all, sx_all = hw_dyn_quant_g32(x)
    n_grp = len(xq_all)
    out = []
    for r in range(len(wq_rows)):
        acc = 0
        rwq = wq_rows[r]
        re = e_rows[r]
        rm = m_rows[r]
        for g in range(n_grp):
            sx = sx_all[g]
            if sx == 0:
                continue
            wq = rwq[g]
            xq = xq_all[g]
            dot = sum(w * q for w, q in zip(wq, xq))
            acc += (dot * (16 + rm[g]) * sx) >> (re[g] + 10)
        out.append(clamp((acc + 8) >> 4, -(1 << 30), 1 << 30))
    return out


def hw_rope(vec, n_heads, cos_row, sin_row):
    out = [0] * len(vec)
    half = 1 << (ROPE_FRAC - 1)
    for h in range(n_heads):
        base = h * 64
        for i in range(32):
            x0 = vec[base + i]
            x1 = vec[base + 32 + i]
            c = cos_row[i]
            s = sin_row[i]
            out[base + i] = (x0 * c - x1 * s + half) >> ROPE_FRAC
            out[base + 32 + i] = (x1 * c + x0 * s + half) >> ROPE_FRAC
    return out


def hw_gqa_attn(q, k_cache, k_sc, v_cache, v_sc, pos):
    out = [0] * 576
    for h in range(9):
        kvh = h // 3
        qh = q[h * 64 : (h + 1) * 64]
        scores = []
        for t in range(pos + 1):
            dot = sum(kc * qv for kc, qv in zip(k_cache[kvh][t], qh)) >> 10
            sc = clamp((dot * k_sc[kvh][t] + (1 << 27)) >> 28, -32767, 32767)
            scores.append(sc)
        m = max(scores)
        ws = [EXP_LUT[clamp(m - sc, 0, 255)] for sc in scores]
        sum_w = max(sum(ws), 1)
        inv_sum_q20 = (1 << 20) // sum_w
        acc = [0] * 64
        for t in range(pos + 1):
            wv = (ws[t] * v_sc[kvh][t]) >> 7
            vc = v_cache[kvh][t]
            for j in range(64):
                acc[j] += wv * vc[j]
        for j in range(64):
            out[h * 64 + j] = clamp((acc[j] * inv_sum_q20 + (1 << 19)) >> 20, -(1 << 30), 1 << 30)
    return out


def hw_swiglu(gate, up):
    out = []
    for g, u in zip(gate, up):
        idx = clamp((g >> 11) + 256, 0, 511)
        silu = (g * SIG_LUT[idx] + (1 << 14)) >> 15
        out.append(clamp((silu * u + (1 << 15)) >> 16, -(1 << 30), 1 << 30))
    return out


def pack_int16_beats(vals):
    beats = []
    for i in range(0, len(vals), 8):
        w = 0
        for j in range(8):
            w |= (vals[i + j] & 0xFFFF) << (16 * j)
        beats.append(f"{w:032x}")
    return beats


def main():
    out_dir = sys.argv[1] if len(sys.argv) > 1 else "sim/build/sim_data"
    os.makedirs(out_dir, exist_ok=True)

    # 1. Gammas: slots 0 (LN1), 1 (LN2), 60 (LN_F); others zero
    g_ln1 = [3800 + ((i * 37) % 600) for i in range(576)]
    g_ln2 = [3700 + ((i * 53) % 700) for i in range(576)]
    g_lnf = [3900 + ((i * 29) % 500) for i in range(576)]
    zero_beat = "0" * 32

    l0_beats = [zero_beat] * 8  # beats 0..7 header
    l0_beats.extend(pack_int16_beats(g_ln1))  # slot 0
    l0_beats.extend(pack_int16_beats(g_ln2))  # slot 1
    l0_beats.extend([zero_beat] * (58 * 72))  # slots 2..59
    l0_beats.extend(pack_int16_beats(g_lnf))  # slot 60
    assert len(l0_beats) == 4400

    # 2. RoPE cos/sin table (512 x 8 beats; pos 0..511 exact Q1.14)
    freqs = [1.0 / (100000.0 ** (2.0 * i / 64.0)) for i in range(32)]
    cos_tab = []
    sin_tab = []
    for pos in range(512):
        crow = [clamp(int(round(math.cos(pos * f) * (1 << ROPE_FRAC))), -16384, 16384) for f in freqs]
        srow = [clamp(int(round(math.sin(pos * f) * (1 << ROPE_FRAC))), -16384, 16384) for f in freqs]
        cos_tab.append(crow)
        sin_tab.append(srow)
        # 8 beats/pos: 4 pairs {cos16, sin16} per beat
        for b in range(8):
            w = 0
            for p in range(4):
                idx = b * 4 + p
                pair = ((srow[idx] & 0xFFFF) << 16) | (crow[idx] & 0xFFFF)
                w |= pair << (32 * p)
            l0_beats.append(f"{w:032x}")
    assert len(l0_beats) == 8496

    # 3. Layer-0 NF4 matrices (exact order: WQ, WK, WV, WO, WGATE, WUP, WDOWN)
    wq = pack_nf4_matrix(576, 576, 0x1001)
    wk = pack_nf4_matrix(192, 576, 0x2002)
    wv = pack_nf4_matrix(192, 576, 0x3003)
    wo = pack_nf4_matrix(576, 576, 0x4004)
    wg = pack_nf4_matrix(1536, 576, 0x5005)
    wu = pack_nf4_matrix(1536, 576, 0x6006)
    wd = pack_nf4_matrix(576, 1536, 0x7007)
    for mat in (wq, wk, wv, wo, wg, wu, wd):
        l0_beats.extend(mat[3])
    assert len(l0_beats) == 126000

    # 4. WTE[0..15] (16 x 576 = 306 beats)
    wte = pack_nf4_matrix(16, 576, 0x8008)
    assert len(wte[3]) == 306

    with open(os.path.join(out_dir, "l0_nf4_beats.hex"), "w") as f:
        f.write("\n".join(l0_beats) + "\n")
    with open(os.path.join(out_dir, "wte16_nf4_beats.hex"), "w") as f:
        f.write("\n".join(wte[3]) + "\n")

    # 5. Independent exact integer Layer-0 reference forward pass (pos=0 tok=1, pos=1 tok=2)
    k_cache = [[None, None] for _ in range(3)]
    v_cache = [[None, None] for _ in range(3)]
    k_sc = [[0, 0] for _ in range(3)]
    v_sc = [[0, 0] for _ in range(3)]
    chk = {}

    for pos, tok_id in ((0, 1), (1, 2)):
        emb = hw_embed(tok_id, wte[0], wte[1], wte[2])
        ln1 = hw_rmsnorm(emb, g_ln1)
        q_raw = hw_linear_nf4(ln1, wq[0], wq[1], wq[2])
        k_raw = hw_linear_nf4(ln1, wk[0], wk[1], wk[2])
        v_raw = hw_linear_nf4(ln1, wv[0], wv[1], wv[2])
        q_rp = hw_rope(q_raw, 9, cos_tab[pos], sin_tab[pos])
        k_rp = hw_rope(k_raw, 3, cos_tab[pos], sin_tab[pos])
        for kvh in range(3):
            kq, ks = hw_dyn_quant_vec(k_rp[kvh * 64 : (kvh + 1) * 64])
            vq, vs = hw_dyn_quant_vec(v_raw[kvh * 64 : (kvh + 1) * 64])
            k_cache[kvh][pos] = kq
            k_sc[kvh][pos] = ks
            v_cache[kvh][pos] = vq
            v_sc[kvh][pos] = vs
        attn = hw_gqa_attn(q_rp, k_cache, k_sc, v_cache, v_sc, pos)
        wo_out = hw_linear_nf4(attn, wo[0], wo[1], wo[2])
        x1 = [clamp(a + b, -(1 << 30), 1 << 30) for a, b in zip(emb, wo_out)]
        ln2 = hw_rmsnorm(x1, g_ln2)
        g_out = hw_linear_nf4(ln2, wg[0], wg[1], wg[2])
        u_out = hw_linear_nf4(ln2, wu[0], wu[1], wu[2])
        sw = hw_swiglu(g_out, u_out)
        wd_out = hw_linear_nf4(sw, wd[0], wd[1], wd[2])
        l0_out = [clamp(a + b, -(1 << 30), 1 << 30) for a, b in zip(x1, wd_out)]
        lnf = hw_rmsnorm(l0_out, g_lnf)
        logits = hw_linear_nf4(lnf, wte[0], wte[1], wte[2])
        best_tok = 0
        best_logit = logits[0]
        for ti in range(1, 16):
            if logits[ti] > best_logit:
                best_logit = logits[ti]
                best_tok = ti
        if pos == 0:
            chk["EMBED"] = emb[:4]
            chk["LN1"] = ln1[:4]
            chk["Q_RAW"] = q_raw[:4]
            chk["Q_ROPE"] = q_rp[:4]
            chk["K_ROPE"] = k_rp[:4]
            chk["V_PROJ"] = v_raw[:4]
            chk["GQA_ATTN"] = attn[:4]
            chk["X1_RES"] = x1[:4]
            chk["LN2"] = ln2[:4]
            chk["W_GATE"] = g_out[:4]
            chk["W_UP"] = u_out[:4]
            chk["SWIGLU"] = sw[:4]
            chk["L0_OUT"] = l0_out[:4]
            chk["P0_TOK"] = best_tok
            chk["P0_LOGIT"] = best_logit
        else:
            chk["P1_EMBED"] = emb[:4]
            chk["P1_QROPE"] = q_rp[:4]
            chk["P1_KROPE"] = k_rp[:4]
            chk["P1_ATTN"] = attn[:4]
            chk["P1_L0OUT"] = l0_out[:4]
            chk["P1_TOK"] = best_tok
            chk["P1_LOGIT"] = best_logit

    lines = ["// Auto-generated deterministic synthetic Layer-0 golden expectations"]
    for name, val in chk.items():
        if isinstance(val, list):
            for idx, v in enumerate(val):
                lines.append(f"`define G_{name}_{idx} ({v})")
        else:
            lines.append(f"`define G_{name} ({val})")
    with open(os.path.join(out_dir, "synth_golden.vh"), "w") as f:
        f.write("\n".join(lines) + "\n")

    print(
        f"Generated synthetic NF4 vectors in {out_dir} "
        f"(pos=0: tok={chk['P0_TOK']} logit={chk['P0_LOGIT']}, "
        f"pos=1: tok={chk['P1_TOK']} logit={chk['P1_LOGIT']})"
    )


if __name__ == "__main__":
    main()
