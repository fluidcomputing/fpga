# FLUID Tang Primer 20K LLM — Engineering Devlog

Chronological, numbers-first engineering log for the FLUID `SmolLM2-135M` Tang Primer 20K demonstration (`smollm2/`).

---

## 2026-12-28 — Open-Source `QuickDDR3` Integration & Live 2-Board Full-FLUID Baseline

### Summary
Replaced Gowin's proprietary encrypted `DDR3MI` IP with open-source **`QuickDDR3`** (`nand2mario/quickddr3`, Apache-2.0) on our 2× Tang Primer 20K (`GW2A-LV18PG256C8/I7`) SmolLM2-135M cluster (`branch: milestone7-2board-tp`), preserving 100% Full FLUID architectural fidelity (canonical 256-bit tokens, `router_fluid_256.v`, unmodified `pe_fork.v` ×2, `pe_capmint 0xB000`, full 256-bit `PE_LINK 0xC200` router-to-router tunnel, mandatory `fluid_cap_check` on every PE, zero CPUs, zero forbidden DSPs).

**Honest bottom line:** Speed only improved **`+4.5%`** so far (`7.86 → 8.21 tok/s` decode, `9.42 → 10.22 tok/s` prefill on `PMOD0` `TOG_PERIOD=12`) because DDR3 is not the current bottleneck (`0.263 beats/cycle` = ~27% of QuickDDR3 bandwidth). What QuickDDR3 **did** achieve is breaking the `GW2A-18C` area/routing cliff that previously blocked every Phase 3 speedup.

### Direct Before vs. After (Same 2 Boards, Same `PMOD0` `TOG_PERIOD=12`)

| Metric | Encrypted Gowin `DDR3MI` (`23ea31d`) | Open-Source `QuickDDR3` (Dec 28) | Delta |
|---|---:|---:|---|
| **Cluster MACs / cycle** | `8+8` × 2 = `32` (`16+8` failed `DesRoute`) | **`16+8` × 2 = `48` MACs** | **+50% compute now routes** |
| **Fabric / DDR3 Clock** | `75.94 / 303.75 MHz` | **`81.00 / 324.00 MHz`** | `+6.7%` (`99/396 MHz` available) |
| **Logic (LUT/ALU)** | `17,132 / 20,736` (`83%`) | **`16,037 / 20,736` (`78%`)** | **`-1,095` Logic** |
| **Registers (FF)** | `10,905 / 16,173` (`68%`) | **`8,219 / 16,173` (`51%`)** | **`-2,686` FFs freed** |
| **CLS** | `9,775–9,819 / 10,368` (`95%` cliff) | **`9,173 / 10,368` (`89%`)** | **`-602` CLSs freed** |
| **BSRAM** | `38–42 / 46` (`83–92%`) | **`34 / 46` (`74%` — `12` FREE)** | **`0` BSRAM in DDR3 core** |
| **DSP (`0` forbidden)** | `17 / 24` | **`19.25 / 24`** (`27×9`, `13×18`, `3×36`) | Strictly `MULT9/18/36` |
| **IP / License** | Encrypted AES-128 Gowin IP | **100% open-source Apache-2.0** | Zero black-box IP |
| **Live 2-Board `--verify-caps`** | Bypassed `PE_LINK` | **`13/13 PASS` live in 2-board TP** | Unified cap & abort domain |
| **Autonomous Dual-SD Boot** | `32.30 s / 32.49 s` (`lfsr8=0x92`) | **`30.28 s / 30.46 s` (`lfsr8=0x92`)** | `4,473,648` beats (`71.58 MB`) |
| **Golden Bit-Exactness** | `40/40` | **`40/40` × 2 consecutive runs** | `100%` LSB-exact |
| **Prefill (40 tok)** | `9.42 tok/s` (`4.25 s` hw) | **`10.22 tok/s` (`3.91 s` hw)** | `+8.5%` |
| **Decode (39 tok, `pos=40..78`)** | `7.86 tok/s` (`127.3 ms/tok`) | **`8.21 tok/s` (`121.8 ms/tok`)** | `+4.5%` (still `< 15 tok/s` M7 bar) |
| **External DDR3 / tok** | — | **`32.73 MB/board` (`pos=0`), `43.06 MB/board` (`pos=78`)** | `65.46` / `86.12 MB/tok` combined |
| **Ribbon Link (`PMOD0`) / tok** | — | **`107.0 KB` TX + `107.0 KB` RX (`213.9 KB/tok`)** | `11,884` frames each way, `0` drops |

### Silicon Bugs Caught & Fixed Today
1. **MicroSD `S_WAIT_FE` Timeout (`sd_ddr_loader.v`):** Master's MicroSD card deterministically hit `SD_ERR_READ (0x84)` at `~13.8 s` (~32 MB) because `cnt` was 14-bit (`14'h3FFF` = `6.5 ms` @ `20.25 MHz` SPI, far below the SD spec `T_NAC = 100 ms`), and `ERR_READ` did not clear `card_ready`, wedging subsequent retries. Widened `cnt` to 18-bit (`18'h3FFFF = 103.5 ms`) and cleared `card_ready <= 0` on read error → both boards boot `71.58 MB` (`lfsr8=0x92`) cleanly in `30.3 s`.
2. **UART `PE_SD_IO` Error Flag Overwrite (`top_tang20k_smol.v`):** `fab_out_is_err_r` was overwritten on every clock cycle instead of gated by `if (fab_out_valid)`, clearing `PE_SD_IO`'s `0x01/0x02/0x03` error status before `ST_TX_RESP` sent `sd_word0`. Gated on `if (fab_out_valid)` → **`13/13` live 2-board `--verify-caps` PASS**.
3. **`PMOD0` Signal Integrity (`TOG_PERIOD=8` + `DRIVE=4` vs `TOG_PERIOD=12` + `DRIVE=8`):** At `DRIVE=4` + `TOG_PERIOD=8` (`HALF_TICK=3`), `19/20` `pos=0` runs matched `1,922,559` bit-exact while `1/20` suffered a single-bit flip (`1,922,650`, `~3×10⁻⁸` BER); restoring `DRIVE=8` + `TOG_PERIOD=12` (`HALF_TICK=5`) + `HYSTERESIS=HIGH` eliminated all bit errors (`40/40 × 2` bit-exact, `0` dropped frames across `938,836` frames).
4. **`pe_smol_link.v` `TUN_DONE` Handshake & `pe_smol_linear.v` `out_dst_sel_r`:** Fixed `TUN_DONE`/`TUN_DROP` to wait for `tun_tx_rtr_v` so `u_router` commits on re-arbitration (`tb_smol_2board.v` `8/8` PASS), and pre-loaded `out_dst_sel_r` on even rows (including `WK→WV` row 192) to keep `out_dst_sel_r` static for >=36 cycles before `out_valid_r`.
5. **STA Closure Note:** The `TOG_PERIOD=8` QuickDDR3 build closed strict **`0.000 TNS` Setup & Hold** across all 8 clock domains (`81.104 MHz`, WNS `+0.016 ns`). The quick `TOG_PERIOD=12` diagnostic build flashed for the `40/40 × 2` + `13/13` silicon proof had `-1.77 ns` slow-corner Setup slack on `u_link/rx_hd_st -> u_lin0/local_mem/DI`; this build is recorded strictly as a diagnostic baseline and **not** a Milestone 7 release.

### Measured Bottleneck Breakdown → Phase 3 Plan (`>= 15.0 tok/s` Target)
1. **`PMOD0` 3-bit link serialization (`~34 ms/tok` at `TOG_PERIOD=12`):** Measured `+13.35 ms/tok` just going from `TOG_PERIOD=8 → 12`. → **Fix:** `PMOD0 + PMOD1` (`7` data + `1` toggle + `CRC-5`, `11` sym vs `24` sym) → **`~-22 to -25 ms/tok`**.
2. **`6×` redundant GQA KV-cache reads (`+25.5 ms/tok` by `pos=78`):** Measured `+2,250` DDR3 beats/pos (`75` beats/layer/pos = `9 Q heads × 8` KV beats + scales) and `+35,000` cyc/pos (`+0.43 ms/pos`) because both boards compute all 9 Q heads and re-read each KV head `3×` from DDR3. → **Fix (uses our 12 free BSRAMs):** `2:1` head-split Attention (`B0`: KV 0,1 / Q 0..5; `B1`: KV 2 / Q 6..8) + `3×` GQA KV tile reuse (fetch each KV head once into BSRAM to score all 3 Q heads) → **`~-18 to -21 ms/tok`** and cuts combined DDR3 from **`86.1 MB/tok → ~73.5 MB/tok`**.
3. **8-MAC `WUP` imbalance (`~22 ms/tok`):** `2:1` balanced `WGATE+WUP` across `u_lin0` (16-MAC) and `u_lin1` (8-MAC) → **`~-7.4 ms/tok`**.
4. **`QuickDDR3 LOOKAHEAD=1` (`~4–5 ms/tok`):** Enables 4-deep bank `PRE`/`ACT` lookahead (`~+180` LUTs, `0` BSRAM) during `LM_HEAD` and linear ping-pong.
- **Projected Phase 3:** **`~15.5–16.5 tok/s`** @ `81 MHz` (**`~18.5–20 tok/s`** if `99 MHz` `FREQ_MODE=0` closes `0.000 TNS`), with `~13 MB/tok` less external DDR3 traffic.

---

## 2026-12-29 — Milestone 7 (Phase 3) Complete: `15.00 tok/s` Decode / `18.36 tok/s` Prefill (`150.5%` of M6, `0.000 TNS`, 100% Full FLUID)

### Summary
Completed **Milestone 7 (Phase 3)** on **2× Sipeed Tang Primer 20K Dock** (`GW2A-LV18PG256C8/I7`, 128 MB DDR3 each, connected 1-to-1 via `PMOD0 + PMOD1`) running **SmolLM2-135M (`NF4_LUT7_G32`)** with **100% Full FLUID Architectural Fidelity** and **strict `0.000 TNS` static timing closure** across all 8 clock domains (`81.0 MHz` `clk_x1` / `324.0 MHz` DDR3, `81.912 MHz` actual Fmax, `+0.137 ns` WNS).

**All non-negotiable Milestone 7 bars met on live 2-board silicon (2 consecutive runs):**
- **Decode (`39` tok, `pos=40..78`):** **`15.00 tok/s`** (`66.7 ms/tok`, `2.60 s` hw, `2.61–2.62 s` wall) = **`150.5%` of single-board M6 (`9.97 tok/s`)** and **`182.7%` of Dec 28 QuickDDR3 baseline (`8.21 tok/s`)**!
- **Prefill (`40` tok):** **`18.36 tok/s`** (`2.18 s` hw, `2.19 s` wall; `pos=0` `19.33 tok/s`) = **`144.6%` of M6 (`12.70 tok/s`)** and **`179.6%` of Dec 28 (`10.22 tok/s`)**!
- **100% LSB Bit-Exactness:** **`40/40 × 2` (`80/80`) tokens** exact vs Python `AWQ NF4_LUT7_G32` golden reference, plus `100%` bit-exact in `tb_smol_boot` (`7/7`), `tb_smol_canonical` (`ALL PASS`, `0` UG290 viol, `S1..S11`), and `tb_smol_2board` (`9/9`, `pos=0` `1.93×` / `pos=1` `1.85×`, incl. wire CRC-5 fault injection).
- **Live Multi-Board Hardware Security (`--verify-caps`):** **`13/13 × 2` PASS** in live 2-board TP mode (unified capability domain & synchronized `TTYPE_ERROR`/abort over full 256-bit `PE_LINK 0xC200` router-to-router tunnel, `0` desyncs/deadlocks, `0` CRC-5 errors).
- **Zero Forbidden Gowin DSPs & Zero Proprietary IP:** `0` `ALU54D`, `0` `MULTADDALU18X18`, `0` `MULTALU36X18`; 100% open-source Apache-2.0 `QuickDDR3`.

### Direct Progression: M6 Single-Board → Dec 28 QuickDDR3 Baseline → Dec 29 M7 Phase 3

| Metric | M6 Single-Board (`b71c4c6`) | M7 QuickDDR3 Baseline (Dec 28) | **M7 Phase 3 Final (Dec 29)** | Delta vs M6 / Dec 28 |
|---|---:|---:|---:|---|
| **Boards / Link** | `1` board | `2` boards (`PMOD0`, 3b) | **`2` boards (`PMOD0+PMOD1`, 7b + CRC-5)** | Asymmetric `M=12 / W=8` |
| **Fabric / DDR3 Clock** | `84.375 / 337.5 MHz` | `81.000 / 324.0 MHz` | **`81.000 / 324.0 MHz`** | `81.912 MHz` Fmax, **`0.000 TNS`** |
| **Cluster MACs / Cycle** | `16+16 = 32` | `(16+8)×2 = 48` | **`(16+8)×2 = 48` (`2:1` balanced)** | `+50%` MACs vs M6 |
| **Logic / FF / CLS** | `84%` / `67%` / `95%` | `78%` / `51%` / `89%` | **`83%` (`17,090`) / `55%` (`8,852`) / `92%` (`9,496`)** | `0` latches, clean PnR |
| **BSRAM / DSP (Forb.)** | `42/46` / `21.0` (`0`) | `34/46` / `19.25` (`0`) | **`38/46` (`8` free) / `20.25` (`0`)** | `27×M9, 15×M18, 3×M36` |
| **EDA Power / Board** | `903.8 mW` (`53.9 °C`) | — | **`738.8 mW` (`48.7 °C` Tj; `1.478 W` cluster)** | **`-165 mW`/board** vs M6 |
| **Prefill (`40` tok)** | `12.70 tok/s` (`3.15 s`) | `10.22 tok/s` (`3.91 s`) | **`18.36 tok/s` (`2.18 s` hw; `pos=0` `19.33`)** | **`144.6%` of M6** (`+79.6%` vs Dec 28) |
| **Decode (`39` tok, `pos=40..78`)** | `9.97 tok/s` (`100.3 ms`) | `8.21 tok/s` (`121.8 ms`) | **`15.00 tok/s` (`66.7 ms/tok`, `2.60 s` hw)** | **`150.5%` of M6** (`+82.7%` vs Dec 28) |
| **External DDR3 / tok (`pos=78`)** | `~71.5 MB` | `86.12 MB` (`43.06`×2) | **`72.63 MB` (`37.96` M + `34.67` W)** | **`-13.49 MB/tok` (`-15.7%`)** vs Dec 28 |
| **Ribbon Link / tok** | — | `213.9 KB` (`24` sym/f) | **`235.8 KB` (`11` sym/f; `0` CRC-5 err)** | `121.5 KB` TX + `114.2 KB` RX |
| **Canonical 256b Hops / tok** | `~276K` | `~493K` | **`~445.6K` (`231.5K` M + `214.1K` W)** | `100%` canonical 256b FLUID |
| **Golden Parity / Caps** | `2×40/40` / `13/13` | `2×40/40` / `13/13` | **`2×40/40` / `13/13` live 2-board TP** | `0` diffs, `0` drops |

### Phase 3 Engineering Optimizations & Root-Cause Fixes
1. **7-Bit `PMOD0+PMOD1` Self-Clocked `PE_LINK (0xC200)` with Hardware USB CRC-5 (`rtl/smol/pe_smol_link.v`):**
   - Widened physical wire from `3` data + `1` toggle (`24` sym/frame) to `7` data + `1` toggle + `5`-bit USB CRC-5 (`11` sym/frame, `DRIVE=8`, `HYSTERESIS=HIGH`), keeping exact 256-bit router-to-router tunnel (`0xFC..0xFF`) and cap-bound bulk streams (`0x00..0xFB`).
   - Empirical silicon SI sweeps proved `rx_s2[7:1]` center-offset sampling (`1` cycle after `rx_s3[0]` toggle edge) eliminates `Master → Worker` bit errors completely while `Worker → Master` runs error-free down to `83 ns/sym` (`TOG=7`). Asymmetric `Master TOG_PERIOD=12 / HALF_TICK=5` (`148.1 ns/sym`, `132` cyc/f) + `Worker TOG_PERIOD=8 / HALF_TICK=3` (`98.8 ns/sym`, `88` cyc/f) achieved **`0` CRC-5 errors** across `>2M` live frames (`80/80` golden tokens + `26/26` cap tests).
2. **`2:1` Head-Split + `3×` GQA KV-Tile-Reuse + 2-Wide `V_MAC` Attention (`rtl/smol/pe_smol_attn_gqa.v`):**
   - Master (`tp_rank==0`) computes `KV 0,1` / `Q 0..5`; Worker (`tp_rank==1`) computes `KV 2` / `Q 6..8`, eliminating `100%` of duplicate Q-head work and fetching each KV head once into BSRAM to score all 3 GQA Q heads (`-13.49 MB/tok` combined DDR3 traffic at `pos=78`, dropping `O(pos)` attention growth by `>2.5×`).
   - Reused the already-instantiated second `34×8` DSP lane during `S_V_MAC` (**`0` extra DSPs**, **`0` forbidden DSPs**!) by splitting `vacc` into even/odd banks (`+2` BSRAMs → `38/46` total), cutting `S_V_MAC` from `16 → 8` cycles/beat (`-96` cyc/pos/KV-head).
3. **2:1 Balanced `WGATE + WUP` & `WO/WDOWN/LM_HEAD` Sharding (`rtl/smol/pe_smol_linear.v`):**
   - Balanced `16`-MAC `u_lin0` and `8`-MAC `u_lin1` across `WGATE+WUP`, `WO`, `WDOWN`, and `LM_HEAD` (`48` cluster MACs/cyc fully utilized).
4. **Background Double-Buffered `85`-Beat (`5 × 17`) DDR3 Streaming Prefetch (`rtl/smol/pe_smol_linear.v`, `rtl/smol/ddr3_smol_bridge.v`):**
   - Issues the next `85`-beat superblock chunk while `burst_rem < 64` (max buffered+inflight `148 < 161` bridge `cur_qdiff3` 3-bit occupancy guard), eliminating inter-chunk DDR3 drain bubbles and lifting live sustained DDR3 utilization from `0.263 → 0.429 beats/cycle` (`pos=78`, `0.444 b/cyc` `pos=0`).
   - Fixed three subtle prefetch/bridge invariants caught in `tb_smol_canonical` and STA: added `b0_inflight` into `b0_empty_r`, added symmetric `ddr_rd_b0_stall` (`b0_stall_r`) + registered 1-FF `b1_pref_ok_r`, and added `b0_is_lin0_r` + direct `rd_q_valid` update.
5. **Strict `0.000 TNS` Timing & Routing Closure at `92%` CLS (`81.912 MHz` Fmax, `+0.137 ns` WNS):**
   - Deleted redundant `rem_beats` counter, moved `u_lin1` scale buffer to `SC_USE_BSRAM=1` (`4×32b`), folded 41-bit `p1_sum` directly in `u_attn` Stage M1→M2, severed `qimp_ready` from `u_qdiv_service/resp_valid_0`, added 1-FF `rx_head_v_r` / `div_denom_z_r` / `in0_sel_port_r`, and replaced `set_max_delay` on static `tp_mode_*` registers with hardware-proven `set_multicycle_path -setup 2 / -hold 1`.
   - Staying at `81.0 MHz` (`FREQ_MODE=2`, `LOOKAHEAD=0`) closed `0.000 TNS` effortlessly while saving `8%` link cycles vs `84.375 MHz` (`TOG 12/8` vs `13/9`), hitting exact **`15.00 tok/s`** decode and **`18.36 tok/s`** prefill.

---

## 2026-12-30 — Security, Link Reliability, Boot Integrity, DDR3 & Repo Hardening (Audit Findings #1–#11)

### Summary
Addressed all **11 findings** from an independent external security/DDR3/link/repo audit of `fluidcomputing/fpga` (`2efc9ae`), verified across **all 5 RTL testbenches** (zero skipped, zero failures), **strict `0.000 TNS` Setup & Hold across all 8 clock domains** (`81.167 MHz` Fmax, `+0.025 ns` WNS, `0` forbidden DSPs, `9,665` CLS, `739.8 mW`), and **live 2-board Tang Primer 20K silicon** (`2×40/40` bit-exact, `2×13/13` live `--verify-caps`, `0` link CRC-16 errors / `0` retransmits).

### Every Audit Finding Resolved & Verified
1. **#1 (HIGH — Inter-Board Peer Capability Authentication & Nonce Preservation):**
   - Severed `PE_LINK` ingress from `host_cap_sealed`; hardware-pinned `link_tun_rx_tok_auth[31:16] = host_caller_pid`, added 1-cycle registered `in0_lock_r == 2'b11` lookup through `pe_capmint`'s shared 0-ALU LUT comparator (`lookup_is_link`), enforcing exact `(owner == link_caller_pid, base, bound)` match + strict monotone rights attenuation `((rights & ~tbl_rights) == 0)`.
   - Preserved full 16-bit `[15:0]` nonce in `pe_link.v` tunnel serialization (`tun_w0_canon`/`rx_tun_w0_canon`).
   - Verified in `tb_smol_2board` TEST 10: injecting a forged peer wire frame (`PID 2, RWX, [0, 8M)`) while `host_cap_sealed == 1` is blocked with `0x01` and `0` DDR3 commands.
2. **#2, #3, #4, #9 (HIGH/MEDIUM — Hardened 14-Symbol `PE_LINK 0xC200` Protocol):**
   - Upgraded `pe_link.v` from 11-symbol CRC-5 to **14 symbols × 7 bits = 98 bits**: `10`-bit link header `{is_ctrl, rx_pause, nak, ack_seq[2:0], tx_seq[2:0], sync}` + `72`-bit `{tag, data}` + **16-bit CRC-16-CCITT** (`poly 0x1021`, init `0xFFFF`, compact 2-bit/cycle time-shared engine).
   - **Idle-gap resync (#2):** `rx_synced=0` on reset or 2 consecutive CRC errors drops all misaligned symbols until a `>= 36`-cycle idle gap; TX emits `48`-cycle idle gaps every `32` frames and on NAK/RTO/SYNC plus startup `CTRL_SYNC`. Verified in `tb_smol_2board` TEST 11 (mid-frame Board 1 reset auto-resyncs and finishes 100% bit-exact without re-arming Board 0).
   - **Go-Back-N retransmit (#4):** 3-bit `tx_seq`/`ack_seq` (window `6`) reading directly from `tx_fifo` BSRAM (`0` extra BSRAMs), piggybacked ACKs, immediate NAKs, `2,048`-cycle (`25 µs`) RTO. Verified in `tb_smol_2board` TEST 9 (wire bit-flip caught by CRC-16, auto-retransmitted, 100% bit-exact).
   - **RX FIFO flow control (#9):** Hysteresis `local_rx_pause` (`192/128` of `255` frames) + atomic `rx_wptr` commit on CRC-16 pass + hard overflow guard.
3. **#5, #6, #7, #8, #10 (MEDIUM/LOW — Boot, DDR3 Calibration, `tWPRE`, SD & Licensing):**
   - `sd_ddr_loader.v`: Added bit-serial **SD block CRC-16-CCITT** on every 512-byte sector (`tb_sd_loader` T6), fixed **SDSC (`CCS=0`) byte addressing** (`tb_sd_loader` T7), widened `acmd_retry` to 11 bits (`~1.0 s` SD spec timeout).
   - `pe_sd_io.v` & `pe_boot.v`: Added 1-bit/cycle **IEEE 802.3 CRC-32** verifying LBA-0 `FLUIDGR1` (`0xDEBB20E3` residue, `tb_smol_boot` T8) and full weight payload (`[80..83]`, written by updated `make_sd_image.py`), removed silent fallback on `!probe_valid` (aborts `0x86`), and never skips LFSR-8 when expected is `0`.
   - `top_tang20k_smol.v`: Wired `ddr_calib_err` to LEDs (`led[0..1]` off, `led[4]` fault), `u_fabric.calib_done`, UART `0x3F` (`"ERR"`) & `0x07` (`0x87`), latched `model_loaded_ok`, and strictly blocked `0x04` inference on `ddr_calib_err || !model_loaded_ok || tp_mode==0` (`0x0D`/`0x0E`/`0x0B`).
   - `quickddr3/`: Reverted unused `FREQ_MODE 3/4` to pristine upstream, fixed write DQS preamble `wr_dqs_oen` `4'b0001 -> 4'b0000` (full `1.0 tCK` JEDEC `tWPRE`), corrected `MR1` `RTT_NOM = RZQ/4` comment, added Apache-2.0 Section 4(b) modification notices. Documented boot-only read calibration (#8) and `<= 85 °C` refresh (#10) as known `QuickDDR3` hardware boundaries.
4. **#11 (LOW — Self-Contained Fail-Hard Simulations):**
   - Added pure-stdlib [`smollm2/sim/gen_synth_vectors.py`](sim/gen_synth_vectors.py) (zero downloads/dependencies, runs in ~1.5 s) and made [`smollm2/scripts/sim_all.sh`](scripts/sim_all.sh) auto-generate synthetic vectors if `sim_data/` is absent and fail hard (`exit 1`) on any error — **0 skipped testbenches** in any fresh clone.

### Honest Live 2-Board Silicon Benchmark (Post-Hardening, `TOG=12/8`, `81.0 MHz`, `0.000 TNS`)
- **Autonomous Dual-MicroSD Boot:** Master `30.28 s` / Worker `30.46 s` (`SD_OK`, `graph_valid=1`, `4,473,648` beats, SD block CRC-16 + LBA-0 IEEE CRC-32 + `lfsr8=0x92`).
- **Live 2-Board Security:** **`13/13 × 2` PASS** (`--verify-caps`).
- **Golden Parity:** **`40/40 × 2` 100% LSB bit-exact**, **`0` CRC-16 errors / `0` retransmits** (Master TX `13,504f` / RX `12,694f`, Worker TX `12,694f` / RX `13,500f`).
- **Throughput:** **`17.17 tok/s` prefill** (`2.33 s` hw) / **`14.19 tok/s` decode** (`70.5 ms/tok`, `142.3%` of M6 single-board `9.97 tok/s`; `+3.8 ms/tok` honest reliability overhead vs pre-hardening 11-symbol CRC-5 `15.00 tok/s`).
- **Resources & Power (`GW2A-18C`):** `17,676 / 20,736` Logic (`86%`: `14,590` LUT, `2,792` ALU, `49` SSRAM), `9,213` FF (`57%`, `0` latches), `9,665 / 10,368` CLS (`94%`), `38/46` BSRAM (`83%`), `20.25/24` DSP (`0` forbidden), `739.8 mW`/board EDA (`0.000 TNS` Setup & Hold, `81.167 MHz` Fmax).
