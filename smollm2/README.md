# FLUID SmolLM2-135M Demonstration (2× Tang Primer 20K Cluster)

A full **30-layer, 135M-parameter LLM (`HuggingFaceTB/SmolLM2-135M-Instruct`, `NF4_LUT7_G32`, `71.58 MB`)** running purely as a **canonical 256-bit FLUID dataflow graph** across **two $35 Sipeed Tang Primer 20K FPGAs** (`GW2A-LV18PG256C8/I7`, 20K LUTs, 128 MB DDR3 each) connected by two PMOD ribbon cables (`PMOD0 + PMOD1`).

- **Zero CPU, zero soft core, zero program counter, zero OS/firmware, zero shared activation scratchpad.**
- **Zero proprietary IP:** uses the open-source Apache-2.0 [`QuickDDR3`](quickddr3/) controller ([nand2mario/quickddr3](https://github.com/nand2mario/quickddr3)).
- **All Processing Elements live in main [`rtl/fluid/`](../rtl/fluid/):** this `smollm2/` directory is purely the graph wiring ([`rtl/fluid_smol_fabric.v`](rtl/fluid_smol_fabric.v)), Tang Primer 20K top-level ([`rtl/top_tang20k_smol.v`](rtl/top_tang20k_smol.v)), demo-specific `quickddr3/`, constraints, testbenches, host tooling, and empirical logs.

---

## Live 2-Board Silicon Results (Hardened Security & Link Release)

| Metric | Single-Board Peak (M6) | M7 Phase 3 (`CRC-5`, `2efc9ae`) | **Hardened Release (`CRC-16` + Go-Back-N + Full Audit)** |
| :--- | ---: | ---: | ---: |
| **Decode (`39` tok, `pos=40..78`)** | `9.97 tok/s` (`100.3 ms`) | `15.00 tok/s` (`66.7 ms/tok`) | **`14.19 tok/s` (`70.5 ms/tok` — `142.3%` of M6)** |
| **Prefill (`40` tok)** | `12.70 tok/s` (`3.15 s`) | `18.36 tok/s` (`2.18 s`) | **`17.17 tok/s` (`2.33 s` hw)** |
| **Golden Bit-Exactness** | `2×40/40` | `2×40/40` | **`2×40/40` (`80/80`) 100% LSB-exact** |
| **Live Hardware Security (`--verify-caps`)** | `13/13` (1-board) | `2×13/13` | **`2×13/13` PASS in live 2-board TP + peer PID/cap check** |
| **Clock / Static Timing** | `84.375 MHz` / `0.000 TNS` | `81.000 MHz` (`81.912` Fmax) | **`81.000 MHz` (`81.167 MHz` Fmax, `0.000 TNS` all 8 clocks)** |
| **Per-Board Resources (`GW2A-18C`)** | `84%` LUT / `95%` CLS / `42` BSRAM | `83%` (`17,090`) / `55%` FF / `92%` CLS | **`86%` (`17,676`) / `57%` FF (`9,213`) / `94%` CLS (`9,665`) / `38/46` BSRAM** |
| **DSPs (`0` forbidden Gowin DSPs)** | `21/24` (`0` forb.) | `20.25/24` (`0` forb.) | **`20.25/24` (`27×M9, 15×M18, 3×M36`; `0` forb.)** |
| **EDA Core Power / Board** | `903.8 mW` (`53.9 °C`) | `738.8 mW` (`48.7 °C`) | **`739.8 mW` (`1.48 W` cluster, `9.59 tok/s/W`)** |
| **External DDR3 Traffic (`pos=78`)** | `~71.5 MB/tok` | `72.63 MB/tok` | **`72.63 MB/tok` (`37.96 MB` Master + `34.67 MB` Worker)** |
| **Ribbon Link Traffic (`PMOD0+PMOD1`)** | — | `235.8 KB/tok` (`11` sym/f) | **`235.8 KB` payload / `320.9 KB` wire (`14` sym/f, CRC-16, `0` err/retx)** |
| **Canonical 256-Bit Hops / Token** | `~276K` | `~445.6K` | **`~445.8K` (`231.6K` Master + `214.2K` Worker)** |
| **Autonomous Dual-MicroSD Boot** | `29.07 s` (`lfsr8=0x92`) | `30.28 s / 30.46 s` | **`30.28 s / 30.46 s` (SD CRC-16 + LBA-0 IEEE CRC-32 + `lfsr8=0x92`)** |

> **Honest Throughput Note:** Upgrading `PE_LINK` from 11-symbol CRC-5 to a hardened **14-symbol reliable framing protocol** (10-bit sequence/ACK/NAK/pause header + 16-bit CRC-16-CCITT + periodic 48-cycle idle resync gaps) adds `+3.8 ms/tok` (`15.00 → 14.19 tok/s` decode, `18.36 → 17.17 tok/s` prefill) at `TOG=12/8`, in exchange for full link-layer error detection, automatic Go-Back-N retransmit, mid-frame reset recovery, RX FIFO flow control, and hardware-enforced peer capability verification.

---

## Architecture: How the FLUID PEs Connect

All PEs are generic canonical 256-bit FLUID modules in [`../rtl/fluid/`](../rtl/fluid/):

- **Canonical FLUID Core ([`../rtl/fluid/`](../rtl/fluid/)):**
  - `token_defs.vh`, `pe_interface.vh`, `fluid_cap_defs.vh` — exact 256-bit token wire format (`dest`, `port`, `ttype`, `req_id`, `flags`, `seq_id`, `value[63:0]`, `cap_tail[127:0]`).
  - `router_fluid_256.v` — lossless 256-bit crossbar with tagged `TTYPE_ERROR` flush.
  - `pe_capmint.v` (`0xB000`) + `fluid_cap_check.v` — hardware capability root-of-trust with 16-bit LFSR nonce (non-cryptographic) & per-PE bounds/rights/PID enforcement; independently authenticates both local host ingress (exact tuple + nonce) and inter-board `PE_LINK` ingress (hardware-pinned `link_caller_pid`, exact `(owner, base, bound)` match, monotone rights attenuation).
  - `pe_fork.v` (unmodified) wrapped by `pe_fork_cap.v` (`0x6000`, `0x6001`) — capability-checked fan-out.
- **System / Storage / Inter-Board I/O PEs ([`../rtl/fluid/`](../rtl/fluid/)):**
  - `pe_boot.v` (`0xA000`) — autonomous post-calibration boot PE (`FLUIDGR1` descriptor → `CapMint` → `PE_SD_IO`); aborts cleanly if `FLUIDGR1` header or checksum verification fails.
  - `pe_sd_io.v` (`0xC100`) + `sd_ddr_loader.v` — capability-enforced MicroSD SPI loader (SDHC/SDXC block addressing + SDSC byte addressing, `1.0 s` ACMD41 timeout) verifying bit-serial **SD block CRC-16-CCITT** on every 512-byte sector, **IEEE CRC-32** on LBA-0 `FLUIDGR1` (`0xDEBB20E3` residue) and full payload (`[80..83]`), `FLSMOLN4` magic, and GF(2⁸) LFSR-8 (`0x92`). Inference (`0x04`) is strictly hardware-gated until both DDR3 calibration (`!ddr_calib_err`) and verified model boot (`model_loaded_ok`) succeed.
  - `pe_link.v` (`0xC200`) — full-duplex 7-bit + toggle inter-board link PE over `PMOD0 + PMOD1` with **14-symbol × 7-bit = 98-bit frames** (`10b` `{is_ctrl, rx_pause, nak, ack_seq[2:0], tx_seq[2:0], sync}` + `72b` `{tag, data}` + **`16b` CRC-16-CCITT**), idle-gap frame resync (`rx_synced` recovers automatically after mid-frame peer reset), 3-bit Go-Back-N retransmit (window `6`, piggybacked ACKs, NAK, `25 µs` RTO), hysteresis RX FIFO pause (`192/128`), and full 256-bit router-to-router FLUID token tunnel (`0xFC..0xFF`, preserving `[15:0]` nonce) plus capability-bound bulk activation streams (`0x00..0xFB`).
- **Tensor Dataflow PEs ([`../rtl/fluid/tensor/`](../rtl/fluid/tensor/)):**
  - `pe_embed.v` (`0xD000`), `pe_rmsnorm.v` (`0xD100`), `pe_linear_nf4.v` (`0xD200` 16-MAC + `0xD201` 8-MAC with double-buffered `85`-beat DDR3 prefetch), `pe_attn_gqa.v` (`0xD300`, 2:1 head-split + 3× GQA KV-tile reuse + 2-wide `V_MAC`), `pe_vec_add.v` (`0xD400`), `pe_rope.v` (`0xD600`), `pe_swiglu.v` (`0xD700`), plus shared services (`ddr3_bridge.v`, `tensor_mul_service.v`, `tensor_qdiv_service.v`).

### Known Hardware Boundaries (`QuickDDR3`)
- **Write DQS Preamble (`tWPRE`):** Fixed locally in [`quickddr3/ddr3_ctrl_core.v`](quickddr3/ddr3_ctrl_core.v) (`wr_dqs_oen 4'b0001 -> 4'b0000`, full `1.0 tCK >= 0.9 tCK` JEDEC preamble, noted per Apache-2.0 §4(b) for upstream reporting to `nand2mario/quickddr3`).
- **Boot-Only Read Calibration:** `QuickDDR3` calibrates per-lane read IDELAY taps once at power-on/reset and does not perform periodic VT re-tracking during runtime.
- **Commercial Temperature Refresh (`<= 85 °C`):** `QuickDDR3` issues standard `7.8 µs` `tREFI` refresh; extended `> 85 °C` `2×` refresh (`3.9 µs`) is not implemented.

---

## 2-Board Physical Wiring (`PMOD0` + `PMOD1`)

Connect **Board A (Master)** and **Board B (Worker)** 1-to-1 straight through with two standard 12-pin PMOD cables (or 16 data/toggle + GND jumper wires; **do NOT cross-connect `3V3` between boards** — connect `GND` only):

| Header | Signal Direction | Tang Primer 20K Pins | Role |
| :--- | :--- | :--- | :--- |
| **`PMOD0`** | Master → Worker (`[3:0]`) | `T6` (toggle), `T7, T8, T9` (`data[2:0]`) | Self-clocked `148 ns/sym` (`TOG=12`, `DRIVE=8`, `HYSTERESIS=HIGH`) |
| **`PMOD0`** | Worker → Master (`[7:4]`) | `P9` (toggle), `R8, P8, P6` (`data[2:0]`) | Self-clocked `99 ns/sym` (`TOG=8`, `DRIVE=8`, `HYSTERESIS=HIGH`) |
| **`PMOD1`** | Master → Worker (`[3:0]`) | `T11, T12, M14, J14` (`data[6:3]`) | Upper 4 data bits (`7` data bits/sym, `14` sym/f + CRC-16) |
| **`PMOD1`** | Worker → Master (`[7:4]`) | `P11, R11, M15, J16` (`data[6:3]`) | Upper 4 data bits (`7` data bits/sym, `14` sym/f + CRC-16) |

Both boards flash the **exact same single bitstream** and boot the **exact same MicroSD image** (`FLUIDGR1` + `FLSMOLN4`). Runtime rank (`Master` vs `Worker`) is configured automatically over UART by [`host/tang_smol_chat.py`](host/tang_smol_chat.py).

---

## Quick Start: Simulate, Build, Boot & Verify

### 1. Self-Contained RTL Simulation (`iverilog` + `vvp`, Zero Downloads)
```bash
# Runs ALL 4 smollm2 testbenches (auto-generates deterministic synthetic NF4 vectors via pure Python 3 stdlib
# if real SmolLM2 sim_data is absent; fails hard on any error and never skips a testbench)
./smollm2/scripts/sim_all.sh

# Also run the core reactive FLUID testbench:
./scripts/sim_reactive.sh
```

### 2. Synthesize & PnR Bitstream (Gowin EDA)
```bash
cd smollm2/scripts
gw_sh build_tang20k_smol.tcl
# Output bitstream: smollm2/scripts/impl/pnr/project.fs (0.000 TNS @ 81.0 MHz)
```

### 3. Export Weights & Prepare MicroSD Cards
Download `HuggingFaceTB/SmolLM2-135M-Instruct` into `smollm2/host/hf_model/`, then export the `AWQ + NF4_LUT7_G32` binary (`71.58 MB`, `lfsr8 = 0x92`) and Layer-0 simulation vectors:
```bash
python3 smollm2/host/export_smollm2_nf4.py

# Write identical FLUIDGR1 + FLSMOLN4 image to each board's MicroSD card
sudo python3 smollm2/host/make_sd_image.py --device /dev/sdX
```

### 4. Flash Both Boards & Run Live 2-Board Verification
```bash
# Flash both boards (use --busdev-num when multiple Tang boards are attached)
openFPGALoader -b tangprimer20k --busdev-num <MASTER_BUSDEV> smollm2/scripts/impl/pnr/project.fs
openFPGALoader -b tangprimer20k --busdev-num <WORKER_BUSDEV> smollm2/scripts/impl/pnr/project.fs

# Wait ~30s for autonomous dual-MicroSD PE_BOOT (LED3+LED4 blink), then verify:
python3 smollm2/host/tang_smol_chat.py \
  --port /dev/serial/by-path/<MASTER_PORT> \
  --tp-worker /dev/serial/by-path/<WORKER_PORT> \
  --clk-mhz 81.0 --sd-status --verify-caps --golden

# Interactive 2-board chat:
python3 smollm2/host/tang_smol_chat.py \
  --port /dev/serial/by-path/<MASTER_PORT> \
  --tp-worker /dev/serial/by-path/<WORKER_PORT> \
  --clk-mhz 81.0 --chat
```

---

## Documentation & Attribution
- [`RESEARCH-FACTS.md`](RESEARCH-FACTS.md) — Complete paper-grade factual ledger (Milestones 0–7, resource breakdowns, ablations, negative results, reproducibility commands).
- [`DEVLOG.md`](DEVLOG.md) — Chronological Milestone 7 engineering log (`QuickDDR3` integration, signal integrity characterization, Phase 3 optimizations).
- [`quickddr3/LICENSE`](quickddr3/LICENSE) — Open-source `QuickDDR3` controller by `nand2mario` (Apache-2.0 License).
