# FLUID SmolLM2-135M Demonstration (2× Tang Primer 20K Cluster)

A full **30-layer, 135M-parameter LLM (`HuggingFaceTB/SmolLM2-135M-Instruct`, `NF4_LUT7_G32`, `71.58 MB`)** running purely as a **canonical 256-bit FLUID dataflow graph** across **two $35 Sipeed Tang Primer 20K FPGAs** (`GW2A-LV18PG256C8/I7`, 20K LUTs, 128 MB DDR3 each) connected by two PMOD ribbon cables (`PMOD0 + PMOD1`).

- **Zero CPU, zero soft core, zero program counter, zero OS/firmware, zero shared activation scratchpad.**
- **Zero proprietary IP:** uses the open-source Apache-2.0 [`QuickDDR3`](quickddr3/) controller ([nand2mario/quickddr3](https://github.com/nand2mario/quickddr3)).
- **All Processing Elements live in main [`rtl/fluid/`](../rtl/fluid/):** this `smollm2/` directory is purely the graph wiring ([`rtl/fluid_smol_fabric.v`](rtl/fluid_smol_fabric.v)), Tang Primer 20K top-level ([`rtl/top_tang20k_smol.v`](rtl/top_tang20k_smol.v)), demo-specific `quickddr3/`, constraints, testbenches, host tooling, and empirical logs.

---

## Live 2-Board Silicon Results (Milestone 7 Phase 3)

| Metric | Single-Board Peak (M6) | First 2-Board `PMOD0` (`DDR3MI`) | **2-Board `PMOD0+PMOD1` (`QuickDDR3`)** |
| :--- | ---: | ---: | ---: |
| **Decode (`39` tok, `pos=40..78`)** | `9.97 tok/s` (`100.3 ms`) | `7.86 tok/s` (`127.3 ms`) | **`15.00 tok/s` (`66.7 ms/tok` — `150.5%` of M6)** |
| **Prefill (`40` tok)** | `12.70 tok/s` (`3.15 s`) | `9.42 tok/s` (`4.25 s`) | **`18.36 tok/s` (`2.18 s`; `pos=0` `19.33 tok/s`)** |
| **Golden Bit-Exactness** | `2×40/40` | `5×40/40` | **`2×40/40` (`80/80`) 100% LSB-exact** |
| **Live Hardware Security (`--verify-caps`)** | `13/13` (1-board) | `13/13` | **`2×13/13` PASS in live 2-board TP** |
| **Clock / Static Timing** | `84.375 MHz` / `0.000 TNS` | `75.938 MHz` / `0.000 TNS` | **`81.000 MHz` (`81.912 MHz` Fmax, `0.000 TNS` all 8 clocks)** |
| **Per-Board Resources (`GW2A-18C`)** | `84%` LUT / `95%` CLS / `42` BSRAM | `83%` LUT / `95%` CLS / `38` BSRAM | **`83%` (`17,090`) / `55%` FF / `92%` CLS / `38/46` BSRAM** |
| **DSPs (`0` forbidden Gowin DSPs)** | `21/24` (`0` forb.) | `17/24` (`0` forb.) | **`20.25/24` (`27×M9, 15×M18, 3×M36`; `0` forb.)** |
| **EDA Core Power / Board (`Tj`)** | `903.8 mW` (`53.9 °C`) | `774.7 mW` | **`738.8 mW` (`48.7 °C`; `1.48 W` cluster, `10.15 tok/s/W`)** |
| **External DDR3 Traffic (`pos=78`)** | `~71.5 MB/tok` | `86.12 MB/tok` (Dec 28) | **`72.63 MB/tok` (`37.96 MB` Master + `34.67 MB` Worker)** |
| **Ribbon Link Traffic (`PMOD0+PMOD1`)** | — | `213.9 KB/tok` | **`235.8 KB/tok` (`121.5 KB` TX + `114.2 KB` RX, `0` CRC-5 err)** |
| **Canonical 256-Bit Hops / Token** | `~276K` | `~493K` | **`~445.6K` (`231.5K` Master + `214.1K` Worker)** |
| **Autonomous Dual-MicroSD Boot** | `29.07 s` (`lfsr8=0x92`) | `32.30 s` (`lfsr8=0x92`) | **`30.28 s / 30.46 s` (`4,473,648` beats, `lfsr8=0x92`)** |

---

## Architecture: How the FLUID PEs Connect

All PEs are generic canonical 256-bit FLUID modules in [`../rtl/fluid/`](../rtl/fluid/):

- **Canonical FLUID Core ([`../rtl/fluid/`](../rtl/fluid/)):**
  - `token_defs.vh`, `pe_interface.vh`, `fluid_cap_defs.vh` — exact 256-bit token wire format (`dest`, `port`, `ttype`, `req_id`, `flags`, `seq_id`, `value[63:0]`, `cap_tail[127:0]`).
  - `router_fluid_256.v` — lossless 256-bit crossbar with tagged `TTYPE_ERROR` flush.
  - `pe_capmint.v` (`0xB000`) + `fluid_cap_check.v` — hardware capability root-of-trust with 16-bit LFSR nonce & per-PE bounds/rights/PID enforcement.
  - `pe_fork.v` (unmodified) wrapped by `pe_fork_cap.v` (`0x6000`, `0x6001`) — capability-checked fan-out.
- **System / Storage / Inter-Board I/O PEs ([`../rtl/fluid/`](../rtl/fluid/)):**
  - `pe_smol_boot.v` (`0xA000`) — autonomous post-calibration boot PE (`FLUIDGR1` descriptor → `CapMint` → `PE_SD_IO`).
  - `pe_smol_sd_io.v` (`0xC100`) + `sd_ddr_loader.v` — capability-enforced MicroSD SPI weight loader with GF(2⁸) LFSR-8 integrity check (`0x92`).
  - `pe_smol_link.v` (`0xC200`) — full-duplex 7-bit + toggle + USB CRC-5 inter-board link PE over `PMOD0 + PMOD1`, carrying full 256-bit router-to-router FLUID tokens (`0xFC..0xFF`) for control, capabilities, and synchronized aborts plus capability-bound bulk activation streams (`0x00..0xFB`).
- **Tensor Dataflow PEs ([`../rtl/fluid/tensor/`](../rtl/fluid/tensor/)):**
  - `pe_smol_embed.v` (`0xD000`), `pe_smol_rmsnorm.v` (`0xD100`), `pe_smol_linear.v` (`0xD200` 16-MAC + `0xD201` 8-MAC with double-buffered `85`-beat DDR3 prefetch), `pe_smol_attn_gqa.v` (`0xD300`, 2:1 head-split + 3× GQA KV-tile reuse + 2-wide `V_MAC`), `pe_smol_vec_add.v` (`0xD400`), `pe_smol_rope.v` (`0xD600`), `pe_smol_swiglu.v` (`0xD700`), plus shared services (`ddr3_smol_bridge.v`, `smol_mul_service.v`, `smol_qdiv_service.v`).

---

## 2-Board Physical Wiring (`PMOD0` + `PMOD1`)

Connect **Board A (Master)** and **Board B (Worker)** 1-to-1 straight through with two standard 12-pin PMOD cables (or 16 data/toggle + GND jumper wires; **do NOT cross-connect `3V3` between boards** — connect `GND` only):

| Header | Signal Direction | Tang Primer 20K Pins | Role |
| :--- | :--- | :--- | :--- |
| **`PMOD0`** | Master → Worker (`[3:0]`) | `T6` (toggle), `T7, T8, T9` (`data[2:0]`) | Self-clocked `148 ns/sym` (`TOG=12`, `DRIVE=8`) |
| **`PMOD0`** | Worker → Master (`[7:4]`) | `P6` (toggle), `R8, P8, P9` (`data[2:0]`) | Self-clocked `99 ns/sym` (`TOG=8`, `DRIVE=8`) |
| **`PMOD1`** | Master → Worker (`[3:0]`) | `T11, P11, R11, T12` (`data[6:3]`) | Upper 4 data bits (`7` data bits/sym + USB CRC-5) |
| **`PMOD1`** | Worker → Master (`[7:4]`) | `N7, N6, A11, E10` (`data[6:3]`) | Upper 4 data bits (`7` data bits/sym + USB CRC-5) |

Both boards flash the **exact same single bitstream** and boot the **exact same MicroSD image** (`FLUIDGR1` + `FLSMOLN4`). Runtime rank (`Master` vs `Worker`) is configured automatically over UART by [`host/tang_smol_chat.py`](host/tang_smol_chat.py).

---

## Quick Start: Simulate, Build, Boot & Verify

### 1. RTL Simulation (`iverilog` + `vvp`)
```bash
# Runs tb_sd_loader + tb_smol_boot immediately (and tb_smol_canonical + tb_smol_2board once sim_data is exported)
./smollm2/scripts/sim_all.sh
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
