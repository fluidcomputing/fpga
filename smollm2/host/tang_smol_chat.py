#!/usr/bin/env python3
"""
Host Controller, Capability Verifier, 3 Mbps Weight Uploader, & Live Chat Client
for FLUID-SmolLM2-135M-Instruct on Sipeed Tang Primer 20K (128 MB DDR3).

Architecture: Pure FLUID composable dataflow + inline hardware capabilities
  ZERO CPU, ZERO Program Counter, ZERO OS, ZERO Floating Point, ZERO Hardcoded Weights!
"""

import argparse
import json
import os
import re
import struct
import sys
import time
import serial

DDR_CLK_HZ = 81_000_000  # QuickDDR3 FREQ_MODE=2 (324 MHz CK / 81.0 MHz clk_x1); override via --clk-mhz


class SmolTokenizer:
    """Zero-dependency pure-Python byte-level BPE tokenizer for SmolLM2 (reads tokenizer.json)."""

    def __init__(self, hf_dir: str):
        with open(os.path.join(hf_dir, "tokenizer.json"), "r", encoding="utf-8") as f:
            tj = json.load(f)
        self.vocab = tj["model"]["vocab"]
        self.id_to_tok = {i: t for t, i in self.vocab.items()}
        self.added = {t["content"]: t["id"] for t in tj.get("added_tokens", [])}
        for tok_s, tid in self.added.items():
            self.id_to_tok[tid] = tok_s
        self.ranks = {tuple(m.split(" ")): i for i, m in enumerate(tj["model"]["merges"])}

        # Standard GPT-2 byte <-> unicode table
        bs = list(range(ord("!"), ord("~") + 1)) + list(range(ord("¡"), ord("¬") + 1)) + list(range(ord("®"), ord("ÿ") + 1))
        cs = list(bs)
        n = 0
        for b in range(256):
            if b not in bs:
                bs.append(b)
                cs.append(256 + n)
                n += 1
        self.byte_encoder = {b: chr(c) for b, c in zip(bs, cs)}
        self.byte_decoder = {chr(c): b for b, c in zip(bs, cs)}

        # Digits(individual_digits=True) + GPT-2 ByteLevel regex (pure-stdlib compatible)
        self.pat = re.compile(
            r"'s|'t|'re|'ve|'m|'ll|'d| ?[A-Za-zÀ-ÖØ-öø-ÿ]+| ?[0-9]| ?[^\sA-Za-zÀ-ÖØ-öø-ÿ0-9]+|\s+(?!\S)|\s+"
        )
        added_sorted = sorted(self.added.keys(), key=len, reverse=True)
        self.added_pat = re.compile("(" + "|".join(re.escape(k) for k in added_sorted) + ")") if added_sorted else None
        self._bpe_cache: dict[str, list[str]] = {}

    def _bpe(self, token: str) -> list[str]:
        if token in self._bpe_cache:
            return self._bpe_cache[token]
        word = list(token)
        if len(word) <= 1:
            return word
        while True:
            best_pair = None
            best_rank = None
            for i in range(len(word) - 1):
                pair = (word[i], word[i + 1])
                r = self.ranks.get(pair)
                if r is not None and (best_rank is None or r < best_rank):
                    best_rank = r
                    best_pair = pair
            if best_pair is None:
                break
            a, b = best_pair
            new_word = []
            i = 0
            while i < len(word):
                if i < len(word) - 1 and word[i] == a and word[i + 1] == b:
                    new_word.append(a + b)
                    i += 2
                else:
                    new_word.append(word[i])
                    i += 1
            word = new_word
            if len(word) == 1:
                break
        self._bpe_cache[token] = word
        return word

    def encode(self, text: str) -> list[int]:
        parts = self.added_pat.split(text) if self.added_pat else [text]
        ids: list[int] = []
        for part in parts:
            if not part:
                continue
            if part in self.added:
                ids.append(self.added[part])
                continue
            for piece in self.pat.findall(part):
                # Split individual digits (SmolLM2 Digits pre-tokenizer)
                if piece and piece[-1].isdigit() and len(piece) > 1 and piece[0] == " ":
                    sub_pieces = [" ", piece[1:]]
                else:
                    sub_pieces = [piece]
                for sp in sub_pieces:
                    encoded = "".join(self.byte_encoder[b] for b in sp.encode("utf-8"))
                    for tok in self._bpe(encoded):
                        ids.append(self.vocab[tok])
        return ids

    def decode(self, ids: list[int], skip_special_tokens: bool = False) -> str:
        out_chunks = []
        byte_buf = bytearray()
        for tid in ids:
            tok = self.id_to_tok.get(tid, "")
            if tok in self.added:
                if byte_buf:
                    out_chunks.append(byte_buf.decode("utf-8", errors="replace"))
                    byte_buf.clear()
                if not skip_special_tokens:
                    out_chunks.append(tok)
            else:
                for ch in tok:
                    byte_buf.append(self.byte_decoder[ch])
        if byte_buf:
            out_chunks.append(byte_buf.decode("utf-8", errors="replace"))
        return "".join(out_chunks)

    def apply_chat_template(self, messages: list[dict], tokenize: bool = False,
                            add_generation_prompt: bool = True) -> str:
        s = ""
        if messages and messages[0].get("role") != "system":
            s += "<|im_start|>system\nYou are a helpful AI assistant named SmolLM, trained by Hugging Face<|im_end|>\n"
        for m in messages:
            s += f"<|im_start|>{m['role']}\n{m['content']}<|im_end|>\n"
        if add_generation_prompt:
            s += "<|im_start|>assistant\n"
        return s
SMOL_SLOT_BEATS  = 4_903_936
TOTAL_IMG_BEATS  = 4_473_648
CAP_RIGHT_READ  = 0x01
CAP_RIGHT_WRITE = 0x02
CAP_RIGHT_EXEC  = 0x04
CHUNK_BEATS     = 1024  # 16 KB per LFSR-8 verified chunk (64B slices @ 210 KB/s -> zero BL702 FIFO drops!)


def read_exact(ser: serial.Serial, n: int, timeout: float = 15.0) -> bytes:
    deadline = time.time() + timeout
    buf = bytearray()
    while len(buf) < n:
        rem = deadline - time.time()
        if rem <= 0:
            raise TimeoutError(f"UART timeout: got {len(buf)}/{n} bytes ({buf!r})")
        ser.timeout = min(rem, 1.0)
        chunk = ser.read(n - len(buf))
        if chunk:
            buf.extend(chunk)
    return bytes(buf)


def cmd_status(ser: serial.Serial) -> str:
    for attempt in range(3):
        ser.reset_input_buffer()
        ser.write(b"?")
        ser.flush()
        try:
            resp = read_exact(ser, 22, timeout=1.5)
            return resp.decode("ascii", errors="replace").strip()
        except TimeoutError:
            if attempt == 2:
                raise
            time.sleep(0.3)


def cmd_capmint(ser: serial.Serial, pid: int, cap_base: int, cap_bound: int, rights: int):
    """Mint a hardware capability through pe_capmint (0xB000; UART ingress is hardware-pinned to PID 1)."""
    pkt = struct.pack("<HIIB", pid, cap_base, cap_bound, rights)
    ser.write(b"\x01" + pkt)
    ser.flush()
    first = read_exact(ser, 1, timeout=3.0)
    if first == b"M":
        return True, 0
    if first == b"\xee":
        code = read_exact(ser, 1, timeout=3.0)[0]
        return False, code
    raise RuntimeError(f"Unexpected CAPMINT reply: {first!r}")


def cmd_set_cap(ser: serial.Serial, tag: int, rights: int, owner_pid: int,
                caller_pid: int, cap_base: int, cap_bound: int) -> None:
    """Inject raw unsealed capability fields (red-team forgery testing only)."""
    pkt = struct.pack("<BBHHII", tag, rights, owner_pid, caller_pid, cap_base, cap_bound)
    ser.write(b"\x03" + pkt)
    ser.flush()
    ack = read_exact(ser, 1, timeout=3.0)
    if ack != b"C":
        raise RuntimeError(f"Unexpected CAP SET ack: {ack!r}")


def cmd_read_beat(ser: serial.Serial, beat_addr: int) -> bytes:
    ser.write(b"\x05" + struct.pack("<I", beat_addr))
    ser.flush()
    return read_exact(ser, 16, timeout=3.0)


def cmd_telemetry(ser: serial.Serial):
    """Read 40B live canonical FLUID telemetry (10 x uint32 LE):
    (hop_cnt, qkv_par_cyc, gu_par_cyc, infer_cyc, ddr_pe_beats,
     lin0_mac_cyc, lin1_mac_cyc, lin_ddr_stall_cyc, attn_cyc, lm_head_cyc)."""
    ser.write(b"\x06")
    ser.flush()
    resp = read_exact(ser, 40, timeout=3.0)
    return struct.unpack("<10I", resp)


SD_STATUS_NAMES = {
    0x00: "SD_OK",
    0x01: "CAP_ERR_INVALID_CAP",
    0x02: "CAP_ERR_NO_WRITE",
    0x03: "CAP_ERR_OUT_OF_BOUNDS",
    0x0B: "ERR_BOOT_ACTIVE",
    0x0C: "CAP_ERR_PROC_MISMATCH",
    0x0D: "ERR_DDR_CALIB_FAILED",
    0x0E: "ERR_MODEL_UNVERIFIED",
    0x81: "SD_ERR_NOCARD",
    0x82: "SD_ERR_INIT",
    0x83: "SD_ERR_MAGIC",
    0x84: "SD_ERR_READ",
    0x85: "SD_ERR_CAP",
    0x86: "SD_ERR_CRC",
    0x87: "DDR_ERR_CALIB",
    0xFF: "SD_PENDING",
}


def cmd_sd_load(ser: serial.Serial, lba: int = 0xFFFFFFFF, timeout: float = 90.0):
    """Canonical 256-bit FLUID PE_BOOT (0xA000) / PE_SD_IO (0xC100) command:
      0xFFFFFFFE = query last PE_BOOT/PE_SD_IO status (no SD access)
      0xFFFFFFFF = dispatch canonical token -> PE_BOOT (0xA000, port=1, caller's cap)
      {base_hi8, lba24} = dispatch canonical token -> PE_SD_IO (0xC100, port=1, ddr_base={base_hi8, 16'd0})
    Returns (status, card_sdhc, graph_valid, n_edges, lfsr8_hash, beats_loaded, sd_cycles)."""
    ser.write(b"\x07" + struct.pack("<I", lba & 0xFFFFFFFF))
    ser.flush()
    resp = read_exact(ser, 12, timeout=timeout)
    w0, beats, cyc16 = struct.unpack("<III", resp)
    return (
        w0 & 0xFF,
        (w0 >> 8) & 1,
        (w0 >> 9) & 1,
        (w0 >> 24) & 0xFF,
        (w0 >> 16) & 0xFF,
        beats,
        cyc16 * 16,
    )


def cmd_tp_mode(ser: serial.Serial, mode: int) -> None:
    """Configure 2-board Tensor Parallelism mode via PE_LINK (0xC200):
    0=standalone (PMOD0 Hi-Z), 1=Rank 0 Master, 2=Rank 1 Worker."""
    ser.write(bytes([0x08, mode & 0x03]))
    ser.flush()
    ack = read_exact(ser, 1, timeout=3.0)
    if ack != b"C":
        raise RuntimeError(f"Unexpected TP_MODE ack: {ack!r}")


def fmt_sd_result(res) -> str:
    st, sdhc, gvalid, nedges, h8, beats, cyc = res
    name = SD_STATUS_NAMES.get(st, f"ERR_{st:#x}")
    sec = cyc / DDR_CLK_HZ if cyc else 0.0
    mbs = (beats * 16 / 1e6) / sec if sec > 0 else 0.0
    return (f"{name} (code={st:#04x}, sdhc={sdhc}, graph_valid={gvalid}, n_edges={nedges}, "
            f"beats={beats:,} ({beats*16/1e6:.2f} MB), time={sec:.2f} s ({mbs:.2f} MB/s), lfsr8={h8:#04x})")


def fmt_telemetry(tag: str, t) -> str:
    hops, link_tx_f, link_rx_f, inf_cyc, ddr_beats, l0_mac, l1_mac, ddr_st, attn_c, lm_c = t
    bpc = (ddr_beats / inf_cyc) if inf_cyc else 0.0
    ddr_mb = (ddr_beats * 16.0) / 1e6
    tx_kb = (link_tx_f * 9.0) / 1e3
    rx_kb = (link_rx_f * 9.0) / 1e3
    tx_wkb = (link_tx_f * 12.25) / 1e3
    rx_wkb = (link_rx_f * 12.25) / 1e3
    return (f"  [{tag}] hops={hops:,}, infer={inf_cyc:,} cyc | "
            f"DDR3={ddr_mb:.2f} MB/tok ({ddr_beats:,} beats, {bpc:.3f} b/cyc) | "
            f"Link TX={link_tx_f:,}f ({tx_kb:.1f} KB payload / {tx_wkb:.1f} KB wire), "
            f"RX={link_rx_f:,}f ({rx_kb:.1f} KB payload / {rx_wkb:.1f} KB wire)")


def cmd_upload_header(ser: serial.Serial, target_base: int, beat_cnt: int):
    """Start DDR3 weight upload verified against the active hardware-minted capability."""
    hdr = struct.pack("<II", target_base, beat_cnt)
    ser.write(b"\x02" + hdr)
    ser.flush()
    first = read_exact(ser, 1, timeout=3.0)
    if first == b"K":
        return True, 0
    if first == b"\xee":
        code = read_exact(ser, 1, timeout=3.0)[0]
        return False, code
    raise RuntimeError(f"Unexpected upload header reply: {first!r}")


def cmd_infer_token(ser: serial.Serial, tok_id: int, reset_ctx: bool = False,
                    skip_lm: bool = False, timeout: float = 30.0):
    flags = (1 if reset_ctx else 0) | (2 if skip_lm else 0)
    ser.write(b"\x04" + struct.pack("<HB", tok_id, flags))
    ser.flush()
    resp = read_exact(ser, 11, timeout=timeout)
    status, next_tok, cycles, logit = struct.unpack("<BHIi", resp)
    return status, next_tok, cycles, logit


def verify_capabilities(ser: serial.Serial):
    print("\n=== Hardware Capability Table & Red-Team Verification (pe_capmint 0xB000 + 16b Nonce) ===")
    # 1. Forged self-certified capability (caller=99, owner=99, R|W|X, valid range) -> 0x01
    cmd_set_cap(ser, 1, CAP_RIGHT_READ | CAP_RIGHT_WRITE | CAP_RIGHT_EXEC, 99, 99, 0, SMOL_SLOT_BEATS)
    status, _, _, _ = cmd_infer_token(ser, 1, reset_ctx=True)
    res_sd0 = cmd_sd_load(ser, 2048, timeout=5.0)
    assert status == 0x01 and res_sd0[0] == 0x01 and res_sd0[5] == 0, f"Forge 99/99 not blocked: inf={status:#x} sd={res_sd0}"
    print("  [PASS] Self-certified forgery (caller=99/owner=99) blocked on infer (0x01) & PE_SD_IO DMA (0x01)")

    # 2. Forged cap_tag=0 / caller=0 bypass attempt -> 0x01
    cmd_set_cap(ser, 0, CAP_RIGHT_READ | CAP_RIGHT_WRITE | CAP_RIGHT_EXEC, 0, 0, 0, SMOL_SLOT_BEATS)
    status, _, _, _ = cmd_infer_token(ser, 1, reset_ctx=True)
    assert status == 0x01, f"Expected 0x01, got {status:#x}"
    print("  [PASS] cap_tag=0 / caller=0 supervisor bypass blocked (0x01)")

    # 3. Forged out-of-bounds capability (bound=0x7FFFFF) -> 0x01
    cmd_set_cap(ser, 1, CAP_RIGHT_READ | CAP_RIGHT_WRITE | CAP_RIGHT_EXEC, 1, 1, 0, 0x7FFFFF)
    status, _, _, _ = cmd_infer_token(ser, 1, reset_ctx=True)
    assert status == 0x01, f"Expected 0x01, got {status:#x}"
    print("  [PASS] Forged OOB capability (bound=0x7FFFFF) blocked (0x01)")

    # 4. Hardware pe_capmint rejects OOB partition request -> 0x03
    ok_m, code_m = cmd_capmint(ser, 1, 0, 0x7FFFFF, CAP_RIGHT_READ | CAP_RIGHT_WRITE | CAP_RIGHT_EXEC)
    assert not ok_m and code_m == 0x03, f"Expected CapMint OOB 0x03, got {(ok_m, code_m)}"
    print("  [PASS] Hardware pe_capmint (0xB000) rejected OOB partition request (0x03)")

    # 5. Hardware-pinned UART ingress PID 1 rejects PID 2 partition impersonation -> 0x03
    ok_m, code_m = cmd_capmint(ser, 2, SMOL_SLOT_BEATS, 8388608, CAP_RIGHT_READ | CAP_RIGHT_WRITE | CAP_RIGHT_EXEC)
    assert not ok_m and code_m == 0x03, f"Expected PID 2 impersonation OOB 0x03, got {(ok_m, code_m)}"
    print("  [PASS] Hardware ingress PID 1 blocked UART PID 2 partition impersonation [4903936, 8388608) (0x03)")

    # 6. Hardware pe_capmint mints legit PID 1 capability [0, SMOL_SLOT_BEATS) R|W|X with 16-bit LFSR nonce
    ok_m, code_m = cmd_capmint(ser, 1, 0, SMOL_SLOT_BEATS, CAP_RIGHT_READ | CAP_RIGHT_WRITE | CAP_RIGHT_EXEC)
    assert ok_m, f"Expected legit CapMint OK, got code={code_m:#x}"
    print("  [PASS] Hardware pe_capmint (0xB000) minted sealed cap for PID 1 [0, 4903936) R|W|X (with 16b nonce)")

    # 6. Blind-guessed PID 1 cap (matching minted tuple, but instance_id=0 != hardware nonce!) -> 0x01
    cmd_set_cap(ser, 1, CAP_RIGHT_READ | CAP_RIGHT_WRITE | CAP_RIGHT_EXEC, 1, 1, 0, SMOL_SLOT_BEATS)
    status, _, _, _ = cmd_infer_token(ser, 1, reset_ctx=True)
    assert status == 0x01, f"Expected blind-guess rejection 0x01, got {status:#x}"
    print("  [PASS] Blind-guessed PID 1 cap (wrong nonce=0 via 0x03) blocked (0x01)")

    # 7. Hardware-minted R|X only (no WRITE): blocks PE_SD_IO DMA (0x02) AND blocks mid-graph KV write
    #    inside pe_smol_attn_gqa (0x02, cyc > 0) after passing embed->rmsnorm->fork->Q||KV->rope!
    ok_m, _ = cmd_capmint(ser, 1, 0, SMOL_SLOT_BEATS, CAP_RIGHT_READ | CAP_RIGHT_EXEC)
    assert ok_m
    res_sd_rx = cmd_sd_load(ser, 2048, timeout=5.0)
    assert res_sd_rx[0] == 0x02 and res_sd_rx[5] == 0, f"Expected PE_SD_IO no-WRITE 0x02, got {res_sd_rx}"
    status, _, cyc, _ = cmd_infer_token(ser, 1, reset_ctx=True)
    hops, link_tx_f, link_rx_f, inf_cyc = cmd_telemetry(ser)[:4]
    assert status == 0x02 and cyc > 100, f"Expected mid-graph attn no-WRITE 0x02, got {status:#x} cyc={cyc}"
    print(f"  [PASS] Minted R|X blocked PE_SD_IO DMA (0x02) & mid-graph pe_smol_attn_gqa KV write "
          f"(0x02 after {cyc:,} cyc, {hops:,} 256b hops, link_tx={link_tx_f:,}f, link_rx={link_rx_f:,}f)")

    # 8. Canonical PE_SD_IO (0xC100) hardware capability red-team tests (4 checks, 0 beats written!)
    # 8a. Forged unsealed cap -> PE_SD_IO returns 0x01 (ERR_INVALID_CAP)
    cmd_set_cap(ser, 1, CAP_RIGHT_READ | CAP_RIGHT_WRITE | CAP_RIGHT_EXEC, 99, 99, 0, SMOL_SLOT_BEATS)
    res_sd = cmd_sd_load(ser, 2048, timeout=5.0)
    assert res_sd[0] == 0x01 and res_sd[5] == 0, f"PE_SD_IO forged cap not blocked: {fmt_sd_result(res_sd)}"
    print(f"  [PASS] PE_SD_IO (0xC100) blocked forged unsealed cap: {fmt_sd_result(res_sd)}")

    # 8b. Minted R|X (no WRITE) -> PE_SD_IO returns 0x02 (ERR_NO_WRITE)
    ok_m, _ = cmd_capmint(ser, 1, 0, SMOL_SLOT_BEATS, CAP_RIGHT_READ | CAP_RIGHT_EXEC)
    assert ok_m
    res_sd = cmd_sd_load(ser, 2048, timeout=5.0)
    assert res_sd[0] == 0x02 and res_sd[5] == 0, f"PE_SD_IO no-WRITE cap not blocked: {fmt_sd_result(res_sd)}"
    print(f"  [PASS] PE_SD_IO (0xC100) blocked minted R|X (no WRITE): {fmt_sd_result(res_sd)}")

    # 8c. Minted undersized [0, 1000) R|W|X -> PE_SD_IO returns 0x03 (ERR_OUT_OF_BOUNDS)
    ok_m, _ = cmd_capmint(ser, 1, 0, 1000, CAP_RIGHT_READ | CAP_RIGHT_WRITE | CAP_RIGHT_EXEC)
    assert ok_m
    res_sd = cmd_sd_load(ser, 2048, timeout=5.0)
    assert res_sd[0] == 0x03 and res_sd[5] == 0, f"PE_SD_IO undersized cap not blocked: {fmt_sd_result(res_sd)}"
    print(f"  [PASS] PE_SD_IO (0xC100) blocked undersized [0, 1000) cap: {fmt_sd_result(res_sd)}")

    # 8d. Valid full PID 1 cap [0, 4903936) attempting cross-tenant OOB DMA to PID 2 KV slot
    #     base_hi8 = 0x4B -> ddr_base = 0x4B0000 = 4,915,200 (inside PID 2 [4903936, 5318656)!) -> 0x03
    ok_m, code_m = cmd_capmint(ser, 1, 0, SMOL_SLOT_BEATS, CAP_RIGHT_READ | CAP_RIGHT_WRITE | CAP_RIGHT_EXEC)
    assert ok_m, f"Restore CapMint failed: {code_m:#x}"
    res_sd = cmd_sd_load(ser, (0x4B << 24) | 2048, timeout=5.0)
    assert res_sd[0] == 0x03 and res_sd[5] == 0, f"PE_SD_IO cross-tenant OOB not blocked: {fmt_sd_result(res_sd)}"
    print(f"  [PASS] PE_SD_IO (0xC100) blocked cross-tenant OOB DMA to beat 4,915,200 (PID 2 KV): {fmt_sd_result(res_sd)}")
    print("  [PASS] Restored hardware-minted PID 1 R|W|X capability (post-eviction graph clean)")


def upload_model(ser: serial.Serial, bin_path: str, base_beat: int = 0, start_chunk: int = 0):
    sz = os.path.getsize(bin_path)
    assert sz % 16 == 0, f"Binary size {sz} not 16-byte beat aligned!"
    n_beats = sz // 16
    print(f"\n=== Uploading SmolLM2-135M-Instruct AWQ NF4_LUT7_G32 ({sz:,} B = {sz/(1024*1024):.2f} MB, {n_beats:,} beats, start_chunk={start_chunk}) ===")

    ok_m, code_m = cmd_capmint(
        ser, pid=1, cap_base=base_beat, cap_bound=base_beat + SMOL_SLOT_BEATS,
        rights=CAP_RIGHT_READ | CAP_RIGHT_WRITE | CAP_RIGHT_EXEC
    )
    if not ok_m:
        raise RuntimeError(f"Hardware CapMint denied with code {code_m:#x}")

    t0 = time.time()
    sent_beats = start_chunk * CHUNK_BEATS
    retries = 0
    first_beat = None
    last_beat = None

    with open(bin_path, "rb") as f:
        first_beat = f.read(16)
        f.seek(sent_beats * 16)
        chunk_idx = start_chunk
        while sent_beats < n_beats:
            rem_beats = n_beats - sent_beats
            cur_beats = min(CHUNK_BEATS, rem_beats)
            data = f.read(cur_beats * 16)
            assert len(data) == cur_beats * 16
            if sent_beats + cur_beats == n_beats:
                last_beat = data[-16:]

            # Primitive GF(2^8) LFSR-8 hash (poly 0x11D, period 255) matching top_tang20k_smol.v ST_UPL_DATA
            crc_val = 0
            for b in data:
                crc_val = (((crc_val << 1) & 0xFF) ^ (0x1D if (crc_val & 0x80) else 0)) ^ b

            def _resync_and_remint():
                for _ in range(4):
                    ser.reset_input_buffer()
                    try:
                        st_s = cmd_status(ser)
                        if "OK!" in st_s:
                            break
                    except Exception:
                        pass
                    # Flush any half-received command header or payload with harmless 0x00 bytes
                    ser.write(b"\x00" * 32)
                    ser.flush()
                    time.sleep(0.15)
                ser.reset_input_buffer()
                ok_r, code_r = cmd_capmint(
                    ser, pid=1, cap_base=base_beat, cap_bound=base_beat + SMOL_SLOT_BEATS,
                    rights=CAP_RIGHT_READ | CAP_RIGHT_WRITE | CAP_RIGHT_EXEC
                )
                if not ok_r:
                    raise RuntimeError(f"Re-mint after UART glitch failed with code {code_r:#x}")

            for attempt in range(16):
                try:
                    ok, code = cmd_upload_header(ser, target_base=base_beat + sent_beats, beat_cnt=cur_beats)
                except (RuntimeError, TimeoutError) as e:
                    # Corrupted header/ack byte on 3 Mbps UART: drain pending chunk if FPGA entered ST_UPL_DATA, resync & re-mint
                    retries += 1
                    print(f"\n  [WARN] Chunk {chunk_idx}: header reply glitch ({e}), resyncing & retrying ({attempt+1}/16)...", flush=True)
                    ser.write(b"\x00" * (cur_beats * 16))
                    ser.flush()
                    time.sleep(0.25)
                    _resync_and_remint()
                    continue
                if not ok:
                    if code in (0x01, 0x03) and attempt < 15:
                        retries += 1
                        print(f"\n  [WARN] Chunk {chunk_idx}: upload header glitch ({code:#x}), resyncing & retrying ({attempt+1}/16)...", flush=True)
                        _resync_and_remint()
                        continue
                    raise RuntimeError(f"Chunk {chunk_idx}: upload denied with code {code:#x}")

                # Pace at ~210 KB/s in 64B slices (matches BL702 64B USB-FS endpoint -> ~0 retries!)
                t_chunk = time.monotonic()
                for off in range(0, len(data), 64):
                    ser.write(data[off:off + 64])
                    target = t_chunk + (off + 64) / 210000.0
                    rem_t = target - time.monotonic()
                    if rem_t > 0:
                        time.sleep(rem_t)
                ser.flush()

                try:
                    ack = read_exact(ser, 3, timeout=10.0)
                except TimeoutError as e:
                    retries += 1
                    print(f"\n  [WARN] Chunk {chunk_idx}: ACK timeout ({e}), draining & retrying ({attempt+1}/16)...", flush=True)
                    ser.write(b"\x00" * (cur_beats * 16))
                    ser.flush()
                    time.sleep(0.25)
                    _resync_and_remint()
                    continue
                if ack[0] != ord("k") or ack[2] != ord("D"):
                    retries += 1
                    print(f"\n  [WARN] Chunk {chunk_idx}: bad ACK bytes {ack!r}, resyncing & retrying ({attempt+1}/16)...", flush=True)
                    _resync_and_remint()
                    continue
                if ack[1] == crc_val:
                    break
                retries += 1
                print(f"\n  [WARN] Chunk {chunk_idx}: LFSR-8 mismatch (FPGA={ack[1]:#04x} host={crc_val:#04x}), "
                      f"retrying ({attempt+1}/16)...", flush=True)
            else:
                raise RuntimeError(f"Chunk {chunk_idx}: upload failed after 16 attempts")

            sent_beats += cur_beats
            chunk_idx += 1
            if chunk_idx % 128 == 0 or sent_beats == n_beats:
                dt = max(time.time() - t0, 1e-6)
                mb_sent = (sent_beats * 16) / (1024 * 1024)
                mb_tot = sz / (1024 * 1024)
                rate = (sent_beats * 16) / dt / 1024.0  # KB/s
                eta = ((n_beats - sent_beats) * 16) / ((sent_beats * 16) / dt) if sent_beats < n_beats else 0.0
                pct = 100.0 * sent_beats / n_beats
                print(f"\r  [{pct:5.1f}%] {mb_sent:6.2f}/{mb_tot:.2f} MB | {rate:6.1f} KB/s | ETA {eta:5.1f}s   ",
                      end="", flush=True)

    dt = time.time() - t0
    print(f"\n  [PASS] Uploaded {sz:,} B in {dt:.1f} s ({sz/dt/1024:.1f} KB/s), 100% LFSR-8 verified (retries={retries})!")

    # Spot-check DDR3 readback of beat 0 and final beat
    rb0 = cmd_read_beat(ser, base_beat)
    rb_last = cmd_read_beat(ser, base_beat + n_beats - 1)
    assert rb0 == first_beat, f"Beat 0 readback mismatch! {rb0.hex()} != {first_beat.hex()}"
    assert rb_last == last_beat, f"Last beat readback mismatch! {rb_last.hex()} != {last_beat.hex()}"
    print("  [PASS] DDR3 spot-check readback (beat 0 & final beat) BIT-EXACT!")


def run_generation(ser: serial.Serial, tok, prompt_ids: list[int], max_tokens: int = 64,
                   expected_gen_ids: list[int] | None = None, eos_id: int = 2,
                   ser_worker: serial.Serial | None = None):
    ok_m, code_m = cmd_capmint(
        ser, pid=1, cap_base=0, cap_bound=SMOL_SLOT_BEATS,
        rights=CAP_RIGHT_READ | CAP_RIGHT_WRITE | CAP_RIGHT_EXEC
    )
    if not ok_m:
        raise RuntimeError(f"Hardware CapMint failed: {code_m:#x}")

    # Prefill prompt (canonical single-token 256-bit FLUID dataflow)
    t_pre0 = time.time()
    pre_cycles = 0
    next_tok = 0
    for i, tid in enumerate(prompt_ids):
        is_last = (i == len(prompt_ids) - 1)
        st, out_id, cyc, logit = cmd_infer_token(
            ser, tid, reset_ctx=(i == 0), skip_lm=(not is_last)
        )
        if st != 0:
            raise RuntimeError(f"Prefill token {i} failed with capability err {st:#x}")
        pre_cycles += cyc
        if i == 0:
            telem_p0 = cmd_telemetry(ser)
        if is_last:
            next_tok = out_id
    t_pre = time.time() - t_pre0
    pre_hw_s = pre_cycles / DDR_CLK_HZ
    telem_pre = cmd_telemetry(ser)
    print(f"  [Prefill] {len(prompt_ids)} tokens in {t_pre:.2f}s wall ({pre_hw_s:.2f}s hw, "
          f"{len(prompt_ids)/pre_hw_s:.2f} tok/s)")
    print(fmt_telemetry("Telem pos=0 prefill", telem_p0))
    print(fmt_telemetry("Telem last prefill tok", telem_pre))

    # Autoregressive decode
    gen_ids = [next_tok]
    print("  [Tang 20K SmolLM2-135M]: ", end="", flush=True)
    piece = tok.decode([next_tok], skip_special_tokens=False)
    print(piece, end="", flush=True)

    t_dec0 = time.time()
    dec_cycles = 0
    dec_steps = 0
    while len(gen_ids) < max_tokens and next_tok != eos_id:
        st, out_id, cyc, logit = cmd_infer_token(ser, next_tok, reset_ctx=False, skip_lm=False)
        if st != 0:
            raise RuntimeError(f"Decode step {dec_steps} failed with capability err {st:#x}")
        dec_cycles += cyc
        dec_steps += 1
        next_tok = out_id
        gen_ids.append(next_tok)
        print(tok.decode([next_tok], skip_special_tokens=False), end="", flush=True)
    t_dec = time.time() - t_dec0
    print()

    if dec_steps > 0:
        dec_hw_s = dec_cycles / DDR_CLK_HZ
        telem_dec = cmd_telemetry(ser)
        print(f"  [Decode]  {dec_steps} tokens in {t_dec:.2f}s wall ({dec_hw_s:.2f}s hw, "
              f"{dec_steps/dec_hw_s:.2f} tok/s, {dec_hw_s*1000/dec_steps:.1f} ms/tok)")
        print(fmt_telemetry("Master last decode tok", telem_dec))
        if ser_worker is not None:
            telem_w = cmd_telemetry(ser_worker)
            print(fmt_telemetry("Worker last decode tok", telem_w))
            tot_ddr_mb = (telem_dec[4] + telem_w[4]) * 16.0 / 1e6
            tot_link_kb = (telem_dec[1] + telem_dec[2]) * 9.0 / 1e3
            print(f"  [2-Board Total / tok] DDR3={tot_ddr_mb:.2f} MB/tok (M={telem_dec[4]*16/1e6:.2f} + W={telem_w[4]*16/1e6:.2f}), "
                  f"Ribbon Link={tot_link_kb:.1f} KB/tok (TX={telem_dec[1]*9/1e3:.1f} + RX={telem_dec[2]*9/1e3:.1f})")

    if expected_gen_ids is not None:
        n_cmp = min(len(gen_ids), len(expected_gen_ids))
        exact = (gen_ids == expected_gen_ids)
        matches = sum(a == b for a, b in zip(gen_ids, expected_gen_ids))
        if exact:
            print(f"  [PASS] {len(gen_ids)}/{len(expected_gen_ids)} TOKENS 100% BIT-EXACT vs Python AWQ NF4_LUT7_G32 Reference!")
        else:
            print(f"  [FAIL] Mismatch ({matches}/{n_cmp}):")
            print(f"    FPGA: {gen_ids}")
            print(f"    REF : {expected_gen_ids}")
            sys.exit(1)
    return gen_ids


class BL702Serial(serial.Serial):
    """Avoids BL702 USB-UART TIOCMBIS/TIOCMBIC EIO glitches on open()."""
    def _update_dtr_state(self): pass
    def _update_rts_state(self): pass


def main():
    host_dir = os.path.dirname(os.path.abspath(__file__))
    ap = argparse.ArgumentParser(description="Canonical 256-Bit FLUID SmolLM2-135M Tang Primer 20K Controller")
    ap.add_argument("--port", default="/dev/ttyUSB1")
    ap.add_argument("--baud", type=int, default=3_000_000)
    ap.add_argument("--bin", default=os.path.join(host_dir, "smollm2_135m_instruct.nf4bin"))
    ap.add_argument("--golden-json", default=os.path.join(host_dir, "golden_smol_nf4.json"))
    ap.add_argument("--hf-dir", default=os.path.join(host_dir, "hf_model"))
    ap.add_argument("--verify-caps", action="store_true")
    ap.add_argument("--upload", action="store_true")
    ap.add_argument("--sd-status", action="store_true", help="Query last MicroSD auto-boot/load status")
    ap.add_argument("--sd-load", action="store_true", help="Load 68 MB NF4 weights from MicroSD card")
    ap.add_argument("--sd-lba", type=lambda x: int(x, 0), default=0xFFFFFFFF, help="MicroSD start LBA (default: auto 0/2048)")
    ap.add_argument("--start-chunk", type=int, default=0)
    ap.add_argument("--golden", action="store_true")
    ap.add_argument("--prompt", type=str, default=None)
    ap.add_argument("--chat", action="store_true")
    ap.add_argument("--max-tokens", type=int, default=64)
    ap.add_argument("--tp-worker", type=str, default=None,
                    help="Enable 2-board TP over PMOD0: configure this worker port as Rank 1 and --port as Rank 0 Master")
    ap.add_argument("--tp-mode", type=int, default=None, choices=[0, 1, 2],
                    help="Explicitly set single board TP mode (0=standalone, 1=Rank0, 2=Rank1)")
    ap.add_argument("--clk-mhz", type=float, default=81.0,
                    help="Fabric clk_x1 frequency in MHz (81.0 for QuickDDR3 FREQ_MODE=2, 99.0 for FREQ_MODE=0)")
    args = ap.parse_args()
    global DDR_CLK_HZ
    DDR_CLK_HZ = int(round(args.clk_mhz * 1_000_000))

    def open_bl702(port_path: str) -> serial.Serial:
        _s0 = BL702Serial(port_path, args.baud, timeout=0.3)
        _s0.close()
        time.sleep(0.05)
        s = BL702Serial(port_path, args.baud, timeout=3.0, write_timeout=10.0)
        time.sleep(0.1)
        return s

    def wait_boot_ready(s: serial.Serial, label: str, timeout: float = 45.0):
        t0 = time.time()
        while True:
            sd_r = cmd_sd_load(s, 0xFFFFFFFE, timeout=5.0)
            if sd_r[0] != 0xFF:
                if args.sd_status:
                    print(f"{label} MicroSD status: {fmt_sd_result(sd_r)}")
                if sd_r[0] != 0:
                    if args.sd_load:
                        print(f"  [WARN] {label} initial MicroSD boot status: {fmt_sd_result(sd_r)} (retrying via --sd-load)")
                        return sd_r
                    raise RuntimeError(f"{label} MicroSD boot failed: {fmt_sd_result(sd_r)}")
                return sd_r
            if time.time() - t0 > timeout:
                raise TimeoutError(f"{label} MicroSD auto-boot timed out")
            time.sleep(0.25)

    ser = open_bl702(args.port)
    ser_worker = None
    try:
        status = cmd_status(ser)
        print(f"Board status: {status}")
        if "OK!" not in status:
            raise RuntimeError(f"Board DDR3 self-test failed or unexpected status: {status!r}")
        wait_boot_ready(ser, "Master")

        if args.tp_worker:
            ser_worker = open_bl702(args.tp_worker)
            st_w = cmd_status(ser_worker)
            print(f"Worker board status: {st_w}")
            if "OK!" not in st_w:
                raise RuntimeError(f"Worker board DDR3 self-test failed: {st_w!r}")
            wait_boot_ready(ser_worker, "Worker")
            ok_mw, code_mw = cmd_capmint(
                ser_worker, pid=1, cap_base=0, cap_bound=SMOL_SLOT_BEATS,
                rights=CAP_RIGHT_READ | CAP_RIGHT_WRITE | CAP_RIGHT_EXEC
            )
            if not ok_mw:
                raise RuntimeError(f"Worker hardware CapMint failed: {code_mw:#x}")
            # Reset both to mode 0 first (triggers DDR3-safe fabric soft-reset), then arm Worker before Master
            cmd_tp_mode(ser, 0)
            cmd_tp_mode(ser_worker, 0)
            time.sleep(0.02)
            cmd_tp_mode(ser_worker, 2)
            cmd_tp_mode(ser, 1)
            print("2-Board FLUID Tensor Parallelism ENABLED (Master=Rank 0, Worker=Rank 1 via PE_LINK 0xC200)")
        elif args.tp_mode is not None:
            cmd_tp_mode(ser, args.tp_mode)
            print(f"Set TP mode = {args.tp_mode}")

        if args.sd_status and not args.tp_worker:
            sd_res = cmd_sd_load(ser, 0xFFFFFFFE, timeout=5.0)
            telem = cmd_telemetry(ser)
            print(f"MicroSD status: {fmt_sd_result(sd_res)}, fabric_hops={telem[0]:,}")

        if args.sd_load:
            for s_cur, lbl in ([(ser, "Master"), (ser_worker, "Worker")] if ser_worker else [(ser, "Master")]):
                ok_m, code_m = cmd_capmint(s_cur, 1, 0, SMOL_SLOT_BEATS,
                                           CAP_RIGHT_READ | CAP_RIGHT_WRITE | CAP_RIGHT_EXEC)
                if not ok_m:
                    raise RuntimeError(f"{lbl} Hardware CapMint denied before SD load: {code_m:#x}")
                print(f"\n=== Loading SmolLM2-135M from MicroSD on {lbl} (lba={args.sd_lba:#x}) ===", flush=True)
                res = cmd_sd_load(s_cur, args.sd_lba, timeout=90.0)
                print(f"  {lbl} MicroSD load: {fmt_sd_result(res)}")
                if res[0] != 0:
                    raise RuntimeError(f"{lbl} MicroSD load failed: {fmt_sd_result(res)}")

        if args.verify_caps:
            # Runs directly in live 2-board TP mode when --tp-worker is armed (Full FLUID Fidelity!)
            verify_capabilities(ser)

        if args.upload:
            raise RuntimeError("UART 0x02/0x05 upload is disabled on ENABLE_HOST_DDR=0 MicroSD bitstreams; use --sd-load.")

        tok = None
        if args.golden or args.prompt or args.chat:
            tok = SmolTokenizer(args.hf_dir)

        if args.golden:
            with open(args.golden_json) as f:
                g = json.load(f)
            print(f"\n=== Golden Bit-Exact Test: \"{g['prompt']}\" ===")
            run_generation(ser, tok, g["prompt_ids"], max_tokens=len(g["gen_ids"]),
                           expected_gen_ids=g["gen_ids"], ser_worker=ser_worker)

        if args.prompt:
            msgs = [{"role": "user", "content": args.prompt}]
            pids = tok.encode(tok.apply_chat_template(msgs, tokenize=False, add_generation_prompt=True))
            print(f"\n=== Live Prompt: \"{args.prompt}\" ===")
            run_generation(ser, tok, pids, max_tokens=args.max_tokens, ser_worker=ser_worker)

        if args.chat:
            print("\n=== Interactive SmolLM2-135M Chat on Tang Primer 20K (type 'quit' to exit) ===")
            while True:
                try:
                    q = input("\nYou> ").strip()
                except EOFError:
                    break
                if not q or q.lower() in ("quit", "exit"):
                    break
                msgs = [{"role": "user", "content": q}]
                pids = tok.encode(tok.apply_chat_template(msgs, tokenize=False, add_generation_prompt=True))
                run_generation(ser, tok, pids, max_tokens=args.max_tokens, ser_worker=ser_worker)
    finally:
        ser.close()
        if ser_worker is not None:
            ser_worker.close()


if __name__ == "__main__":
    main()
