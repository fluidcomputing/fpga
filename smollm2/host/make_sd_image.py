#!/usr/bin/env python3
"""Prepare a Tang Primer 20K MicroSD card for Canonical 256-Bit FLUID SmolLM2-135M.

SD Card Layout:
  - LBA 0 (512 B):      "FLUIDGR1" Graph & Boot Program Descriptor + Canonical PE Edge Table + CRC32
  - LBA 1..2047:        Reserved (zeroed header sectors 1..7; 1 MB total for future graph programs)
  - LBA 2048+ (68.26MB): Exact smollm2_135m_instruct.nf4bin ("FLSMOLN4", 4,473,648 DDR3 beats)
"""

import argparse
import os
import struct
import zlib

# Canonical FLUID PE IDs (matching fpga/rtl/fluid/pe_interface.vh & rtl/smol/smol_defs.vh)
PE_BOOT     = 0xA000
PE_CAPMINT  = 0xB000
PE_SD_IO    = 0xC100
PE_EMBED    = 0xD000
PE_FORK_RES = 0x6000
PE_RMSNORM  = 0xD100
PE_FORK_QKV = 0x6001
PE_MATMUL_Q = 0xD200
PE_MATMUL_K = 0xD201
PE_ROPE     = 0xD600
PE_ATTN_KV  = 0xD300
PE_SWIGLU   = 0xD700
PE_VEC_ADD  = 0xD400
PE_SINK     = 0xFFFF

# Canonical SmolLM2-135M Dataflow Graph Edges: (src_pe, src_port, dst_pe, dst_port)
SMOL_GRAPH_EDGES = [
    (PE_BOOT,     0, PE_CAPMINT,  0),  # Boot PE -> Hardware Root-of-Trust CapMint
    (PE_BOOT,     1, PE_SD_IO,    0),  # Boot PE -> Capability-checked SD I/O PE
    (PE_EMBED,    0, PE_FORK_RES, 0),  # Embed -> Residual Fork
    (PE_FORK_RES, 0, PE_VEC_ADD,  0),  # Residual Fork p0 -> VecAdd (always-ready residual)
    (PE_FORK_RES, 1, PE_RMSNORM,  0),  # Residual Fork p1 -> RMSNorm
    (PE_RMSNORM,  0, PE_FORK_QKV, 0),  # RMSNorm -> Parallel Linear Fork (Q||KV, GATE||UP, LM_HEAD)
    (PE_FORK_QKV, 0, PE_MATMUL_Q, 0),  # Linear 0 (16 MACs)
    (PE_FORK_QKV, 1, PE_MATMUL_K, 0),  # Linear 1 (16 MACs)
    (PE_MATMUL_Q, 0, PE_ROPE,     0),  # WQ -> RoPE p0
    (PE_MATMUL_K, 0, PE_ROPE,     1),  # WK -> RoPE p1
    (PE_MATMUL_K, 1, PE_ATTN_KV,  2),  # WV -> Attn GQA p2
    (PE_ROPE,     0, PE_ATTN_KV,  0),  # RoPE(Q,K) -> Attn GQA
    (PE_ATTN_KV,  0, PE_FORK_QKV, 1),  # Attn Out -> 1:1 Split WO across Lin0||Lin1
    (PE_MATMUL_Q, 1, PE_VEC_ADD,  1),  # WO/WDOWN lo -> VecAdd p1
    (PE_MATMUL_K, 2, PE_VEC_ADD,  1),  # WO/WDOWN hi -> VecAdd p1
    (PE_MATMUL_Q, 2, PE_SWIGLU,   0),  # WGATE -> SwiGLU p0
    (PE_MATMUL_K, 3, PE_SWIGLU,   1),  # WUP   -> SwiGLU p1
    (PE_SWIGLU,   0, PE_FORK_QKV, 2),  # SwiGLU -> 1:1 Split WDOWN across Lin0||Lin1
    (PE_VEC_ADD,  0, PE_FORK_RES, 0),  # Next sub-phase / layer loop
    (PE_VEC_ADD,  1, PE_SINK,     0),  # Argmax prediction token -> Host Sink
]


def lfsr8_file(path: str) -> int:
    lut = [(((i << 1) & 0xFF) ^ (0x1D if (i & 0x80) else 0)) for i in range(256)]
    h = 0
    with open(path, "rb") as f:
        while True:
            buf = f.read(1 << 20)
            if not buf:
                break
            for b in buf:
                h = lut[h] ^ b
    return h


def crc32_file(path: str) -> int:
    c = 0
    with open(path, "rb") as f:
        while True:
            buf = f.read(1 << 20)
            if not buf:
                break
            c = zlib.crc32(buf, c)
    return c & 0xFFFFFFFF


def build_graph_sector(weights_path: str, weights_lba: int = 2048) -> bytes:
    sz = os.path.getsize(weights_path)
    assert sz % 16 == 0, f"Weight file size {sz} not 16-byte aligned"
    total_beats = sz // 16
    with open(weights_path, "rb") as f:
        hdr = f.read(64)
    assert hdr[:8] == b"FLSMOLN4", f"Unexpected weight magic: {hdr[:8]!r}"
    h8 = lfsr8_file(weights_path)
    w_crc32 = crc32_file(weights_path)

    # Pack 128-byte fixed header + canonical PE graph edge list + trailing CRC32 at bytes [508..511]
    fixed = struct.pack(
        "<8sIIIIIIIIIIIIIII",
        b"FLUIDGR1",   # [0..7]   Magic: FLUID Graph & Boot Program v1
        1,             # [8..11]  Format version
        30,            # [12..15] num_layers
        576,           # [16..19] d_model
        9,             # [20..23] n_heads
        3,             # [24..27] n_kv_heads
        1536,          # [28..31] d_ff
        49152,         # [32..35] vocab_size
        512,           # [36..39] max_seq
        weights_lba,   # [40..43] weights start LBA (2048)
        total_beats,   # [44..47] weights beat count (4,473,648)
        h8,            # [48..51] full-image GF(2^8) LFSR-8 checksum (0x92)
        0,             # [52..55] PID 1 cap base (weights + KV slot 0)
        4903936,       # [56..59] PID 1 cap bound
        4903936,       # [60..63] PID 2 cap base (private KV slot 1 for B=2)
        5318656,       # [64..67] PID 2 cap bound
    )
    meta2 = struct.pack("<IIII", 2, len(SMOL_GRAPH_EDGES), 0x07, w_crc32)  # max_batch=2, n_edges, rights=RWX, weights IEEE CRC32!
    edges_bytes = b"".join(struct.pack("<HBHBxx", sp, sport, dp, dport) for sp, sport, dp, dport in SMOL_GRAPH_EDGES)
    body = fixed + meta2 + edges_bytes
    assert len(body) <= 508, f"Graph sector overflow: {len(body)} bytes"
    body = body.ljust(508, b"\x00")
    crc = zlib.crc32(body) & 0xFFFFFFFF
    return body + struct.pack("<I", crc)


def main():
    host_dir = os.path.dirname(os.path.abspath(__file__))
    ap = argparse.ArgumentParser(description="Build & flash FLUIDGR1 + SmolLM2-135M MicroSD image")
    ap.add_argument("--weights", default=os.path.join(host_dir, "smollm2_135m_instruct.nf4bin"))
    ap.add_argument("--device", required=True, help="Target block device (e.g. /dev/sda) or output image file")
    ap.add_argument("--weights-lba", type=int, default=2048)
    ap.add_argument("--verify", action="store_true", default=True)
    args = ap.parse_args()

    sector0 = build_graph_sector(args.weights, args.weights_lba)
    sz = os.path.getsize(args.weights)
    w_off = args.weights_lba * 512
    print(f"Built FLUIDGR1 graph sector (512 B, {len(SMOL_GRAPH_EDGES)} canonical PE edges, CRC32={struct.unpack('<I', sector0[508:])[0]:#010x})")
    print(f"Writing to {args.device}: LBA 0 (FLUIDGR1) + LBA {args.weights_lba} ({sz:,} B / {sz//16:,} beats)...")

    with open(args.device, "r+b", buffering=0) as dev:
        # Write FLUIDGR1 at LBA 0 and zero LBA 1..7 (clears any stale MBR/GPT signature)
        dev.seek(0)
        dev.write(sector0 + b"\x00" * (7 * 512))

        # Stream weights at LBA 2048 in 1 MB chunks
        dev.seek(w_off)
        written = 0
        with open(args.weights, "rb") as wf:
            while True:
                chunk = wf.read(1 << 20)
                if not chunk:
                    break
                if len(chunk) % 512:
                    chunk = chunk + b"\x00" * (512 - (len(chunk) % 512))
                dev.write(chunk)
                written += len(chunk)
                print(f"\r  Written {min(written, sz)/1e6:6.2f} / {sz/1e6:.2f} MB", end="", flush=True)
        os.fsync(dev.fileno())
    print("\n  Write + fsync complete!")

    if args.verify:
        print("Verifying readback from device...")
        lut = [(((i << 1) & 0xFF) ^ (0x1D if (i & 0x80) else 0)) for i in range(256)]
        with open(args.device, "rb", buffering=0) as dev:
            dev.seek(0)
            rb0 = dev.read(512)
            assert rb0 == sector0, "LBA 0 FLUIDGR1 readback mismatch!"
            dev.seek(w_off)
            h = 0
            rem = sz
            first16 = None
            while rem > 0:
                to_read = min(1 << 20, ((rem + 511) // 512) * 512)
                buf = dev.read(to_read)
                take = buf[:min(len(buf), rem)]
                if first16 is None:
                    first16 = take[:16]
                for b in take:
                    h = lut[h] ^ b
                rem -= len(take)
        exp_h = struct.unpack("<I", sector0[48:52])[0]
        assert first16[:8] == b"FLSMOLN4", f"Weight magic mismatch at LBA {args.weights_lba}: {first16!r}"
        assert h == exp_h, f"LFSR-8 readback mismatch: got {h:#04x}, expected {exp_h:#04x}"
        print(f"  [PASS] Verified LBA 0 (FLUIDGR1) + LBA {args.weights_lba} ({sz:,} B, magic=FLSMOLN4, LFSR-8={h:#04x})!")


if __name__ == "__main__":
    main()
