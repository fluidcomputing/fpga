# FLUID-SmolLM2-135M on Commodity FPGA Silicon: Research Fact Sheet & Empirical Ledger

**Document Type:** Research & paper-grade factual technical dossier (no prose; verified measurements, formal specifications, ablations, negative results, and reproducibility records only).  
**Last Updated:** 2026-12-30  
**Repository:** `github.com/fluidcomputing/fpga` (`smollm2/` demo + shared canonical PEs in `rtl/fluid/` & `rtl/fluid/tensor/`)  
**Verified Release Milestones:**
- **2-Board Full-FLUID Hardened Release (`main`, 2026-12-30):** All 11 external audit findings resolved (`81.000 MHz` `QuickDDR3` Apache-2.0 with `tWPRE=1.0 tCK` fix, `81.167 MHz` Fmax, **`0.000 TNS`** across all 8 clocks, `ddr_calib_err` & `model_loaded_ok` inference gates, SD block CRC-16 + LBA-0/image IEEE CRC-32 + `lfsr8=0x92`, 14-sym `PE_LINK` with CRC-16 + Go-Back-N + idle-gap resync + RX pause + hardware-pinned peer cap check, **`14.19 tok/s` decode (`142.3%` of M6) / `17.17 tok/s` prefill**, `2×40/40` bit-exact, `2×13/13` live 2-board caps, `0` link errors/retx, `72.63 MB/tok` DDR3, `235.8 KB` payload / `320.9 KB` wire link, `739.8 mW`/board EDA, self-contained 5/5 RTL sims with `0` skipped)
- **2-Board Full-FLUID Tensor-Parallel Cluster over `PMOD0+PMOD1` (Milestone 7 Phase 3, `2efc9ae`):** (`81.000 MHz` `QuickDDR3` Apache-2.0, `81.912 MHz` Fmax, **`0.000 TNS`** across all 8 clocks, dual autonomous MicroSD boot `lfsr8=0x92`, full 256-bit `PE_LINK 0xC200` + USB CRC-5, **`15.00 tok/s` decode (`150.5%` of M6) / `18.36 tok/s` prefill (`144.6%` of M6)**, `2×40/40` bit-exact, `2×13/13` live 2-board capability proofs, `72.63 MB/tok` DDR3, `235.8 KB/tok` link, `738.8 mW`/board EDA)
- **Single-Board `B=1` Peak Performance (Milestone 6):** branch `milestone6-10tok-b1`, commit `b71c4c6` (`84.375 MHz`, `9.97 tok/s` decode / `12.70 tok/s` prefill, `0.000 TNS`)
- **Multi-Tenant `B=2` Hardware KV Isolation (Milestone 5 / Phase 2B):** branch `main` & `milestone5-b2-multitenant`, commit `e92f730` (`77.625 MHz`, `PID 1 || PID 2` concurrent decode, `14/14` live capability proofs, `0.000 TNS`)
- **Self-Booting `PE_BOOT` + `PE_SD_IO` Baseline (Milestone 4 / Phase 2A):** commit `31a46f4` (`77.625 MHz`, `32 MAC/cyc`, `13/13` live capability proofs, `0.000 TNS`)

---

## 1. Hardware Platform, Toolchain & Architectural Invariants

### 1.1 Physical Target & EDA Toolchain
| Item | Specification |
| :--- | :--- |
| **Board** | Sipeed Tang Primer 20K Dock (~$35 commodity dev kit) |
| **FPGA Die** | Gowin `GW2A-LV18PG256C8/I7` (`GW2A-18C`, speed grade `C8/I7`) |
| **Die Capacity** | `20,736` LUT4/ALU, `15,552` Logic FFs (`16,173` total Regs incl. I/O), `10,368` CLSs, `46` BSRAMs (`18 Kb` each, `828 Kb` total), `24` DSP macros (rows `R19` & `R37`, 12/row) |
| **External DRAM** | 128 MB DDR3-1600 (`16-bit` bus, `8,388,608` × 128-bit beats via Gowin `DDR3MI` 1:4 hard-PHY IP) |
| **Non-Volatile Storage** | Onboard MicroSD slot (SPI mode, SDHC CCS=1, `SCK = clk_x1 / 4`) |
| **Host Interface** | USB-UART (`3,000,000` baud via onboard BL702/FT2232H bridge) |
| **Synthesis / PnR / STA** | Gowin EDA `V1.9.11.03 Education` (`gw_sh`, `place_option 1`, `route_option 0`, `-rw_check_on_ram 0`) |
| **RTL Simulation** | Icarus Verilog (`iverilog -g2012` + `vvp`) |

### 1.2 Hard Architectural & Verification Invariants (Enforced Across Milestones 0–7)
1. **Zero Von Neumann Control Plane:** `0` soft-core CPUs, `0` program counters, `0` instruction fetches, `0` OS/firmware, `0` central inference sequencer, `0` floating-point units.
2. **100% Canonical 256-Bit FLUID Transport:** Exact `fpga/rtl/fluid/token_defs.vh` 256-bit token wire format across lossless `router_fluid_256.v` and unmodified `fpga/rtl/fluid/pe_fork.v` × 2.
3. **Zero Shared Activation Scratchpad:** `0` `smol_tensor_mem` instances; all inter-PE activations stream inline as `2 × Q15.16` elements inside `token.value[63:0]`.
4. **Hardware Capability Enforcement in Every PE:** Root-of-trust `pe_capmint` (`0xB000`) + `fluid_cap_check` inside every compute, fork, and storage I/O PE + hardware-pinned ingress `caller_pid`.
5. **Gowin DSP Silicon Errata Guard:** `T_ALU54D = 0`, `T_MULTADDALU18X18 = 0`, `T_MULTALU36X18 = 0` chip-wide (only standalone `MULT9X9`, `MULT18X18`, `MULT36X36` permitted; enforced via `(* syn_keep = 1 *)` partial-product barriers).
6. **Strict Static Timing Closure:** `0.000 ns` Total Negative Slack (`TNS`) for both Setup and Hold across all clock domains (`clk`, `mem_clk`, `clk_x1`) with `0.15–0.20 ns` setup uncertainty and strictly scoped hardware-enforced multicycle constraints.
7. **Bit-Exact Determinism:** `100%` LSB-exact integer match (`40/40` tokens on golden prompt, `18/18` Layer-0 tensors in sim) against pure-Python fixed-point AWQ `NF4_LUT7_G32` reference.

---

## 2. Workload, Quantization & Memory Layout

### 2.1 Primary Workload: `SmolLM2-135M-Instruct`
| Parameter | Symbol | Value |
| :--- | :--- | ---: |
| Layers | `SMOL_LAYERS` | `30` |
| Hidden dimension | `SMOL_D` | `576` (`288` FLUID chunks @ 2 elem/chunk) |
| Query heads / Head dim | `SMOL_HEADS` / `SMOL_HEAD_DIM` | `9` / `64` |
| GQA KV heads / KV dim | `SMOL_KV_HEADS` / `SMOL_D_KV` | `3` (3:1 GQA) / `192` (`96` FLUID chunks) |
| FFN intermediate dim | `SMOL_D_FF` | `1,536` (`768` FLUID chunks) |
| Vocabulary size (tied `WTE`/`LM_HEAD`) | `SMOL_VOCAB` | `49,152` |
| Context length per tenant | `SMOL_MAX_SEQ` | `512` |
| Total quantized model size | `smollm2_135m_instruct.nf4bin` | `71,578,368` B (`68.26 MiB`, `4,473,648` DDR3 beats) |
| Full-image integrity checksum | GF(2⁸) LFSR-8 (`poly 0x11D`) | `0x92` |

### 2.2 Secondary Workload: Canonical 256-Bit Micro-GPT (`tb_fluid_llm.v`, `tb_fluid_security.v`)
- 2-layer INT4 transformer (`d=64`, `T=64`, `MODEL_SLOT_BEATS=2,612`, `MODEL_KV_END_WORDS=32,768` = `64 KB` slot).
- Verification: `64/64` bit-exact generated tokens (`60,774` cyc/tok = `~444 tok/s @ 27 MHz`, `266,868` simultaneous `Q || K || V` parallel cycles, lossless `request_id=63`).

### 2.3 Pure-Integer Fixed-Point Arithmetic & `AWQ + NF4_LUT7_G32` Encoding
- **Activations:** Signed 32-bit `Q15.16`, clamped to `[-2^30, +2^30]` (`±16,384.0`).
- **Dynamic Group-32 Input Quantization (inside `pe_smol_linear.v`):**
  - `amax = max_{i=0..31} |x[i]|`; `inv_step = floor((127 << 28) / amax)` via `smol_qdiv_service.v`; `sx = floor((amax + 63) / 127)`.
  - `xq[i] = clamp(round(x[i] * inv_step >> 28), -127, +127)` (8-bit signed).
- **Weight Superblock Format (`17` DDR3 beats = `272` B per `16` groups of `32` weights = `512` weights = `4.25` bits/weight):**
  - Beat `0`: `16 × 8-bit` superblock scale bytes `sc_b = {e[3:0], m[3:0]}` (`exp` + `4b` mantissa).
  - Beats `1..16`: `32 × 4-bit` NF4 nibbles per beat (`128` bits).
  - **`NF4_LUT7` 16-entry signed 7-bit codebook (`[-63..+63]`):**
    `[-63, -44, -33, -25, -18, -12, -6, 0, 5, 10, 16, 21, 28, 35, 46, 63]` (Avg SQNR `21.00 dB` across 951,552 `hf_model` group-32 weights).
- **Non-Linear LUTs & Precision:**
  - `RMSNorm` (`pe_smol_rmsnorm.v`): `int16 Q3.12` gamma (`72` beats/norm), exact 52-bit integer `isqrt` + 31-bit reciprocal, `eps` constant `2684`.
  - `RoPE` (`pe_smol_rope.v`): `int16 Q1.14` precomputed `cos/sin` table (`512 × 8` beats).
  - `GQA Attention` (`pe_smol_attn_gqa.v`): `INT8` symmetric per-head KV cache (`4` beats K + `4` beats V + `1` beat `{v_sc, k_sc}` per `(layer, kvh, pos)`), `256 × 8-bit` `exp(-d/16)` pROM (`exp_lut.mem`), `inv_sum_q20 = floor(2^20 / sum_w)` offloaded to `smol_qdiv_service.v`.
  - `SwiGLU` (`pe_smol_swiglu.v`): `512 × 16-bit` `sigmoid` pROM (`sig_lut.mem`), `silu(g) = round(g * sig_lut[clamp((g>>>11)+256,0,511)] >> 15)`.

### 2.4 DDR3 Beat Memory Map (`128 MiB = 8,388,608` × 128-Bit Beats)
| Region | Start Beat | Beat Count | Size (MiB) | Access / Owner |
| :--- | ---: | ---: | ---: | :--- |
| File Header (`"FLSMOLN4"`) | `0` | `8` | `0.0001` | RO (Shared) |
| RMSNorm Gamma (`61 × 72`) | `8` | `4,392` | `0.067` | RO (Shared) |
| RoPE `cos/sin` (`512 × 8`) | `4,400` | `4,096` | `0.063` | RO (Shared) |
| 30 Transformer Layers (`30 × 117,504`) | `8,496` | `3,525,120` | `53.789` | RO (Shared) |
| — per layer: `WQ / WK / WV / WO` | `+0 / +11,016 / +14,688 / +18,360` | `11,016 / 3,672 / 3,672 / 11,016` | `0.448` | RO |
| — per layer: `WGATE / WUP / WDOWN` | `+29,376 / +58,752 / +88,128` | `29,376 / 29,376 / 29,376` | `1.345` | RO |
| Tied Embedding / `LM_HEAD` (`WTE`, `49,152 × 576`) | `3,533,616` | `940,032` | `14.344` | RO (Shared) |
| Alignment Pad (`4,473,648 .. 4,489,215`) | `4,473,648` | `15,568` | `0.238` | Unused |
| **Tenant 0 (`PID 1`) KV Cache** (`K / V / SC`) | `4,489,216` / `4,673,536` / `4,857,856` | `414,720` (`184,320 + 184,320 + 46,080`) | `6.328` | **RWX `PID 1` only** |
| **Tenant 1 (`PID 2`) KV Cache** (Milestone 5) | `4,903,936` | `414,720` (`..5,318,655`) | `6.328` | **RWX `PID 2` only** |
| Free DDR3 Headroom (`5,318,656 .. 8,388,607`) | `5,318,656` | `3,069,952` | `46.844` | Available (up to 7+ more KV slots) |

### 2.5 MicroSD Card Layout (`make_sd_image.py`)
| Sector Range | Size | Magic / Contents |
| :--- | ---: | :--- |
| **LBA `0`** | `512 B` | `"FLUIDGR1"` descriptor: version, model geometry, `weights_lba=2048`, `weights_beats=4,473,648`, `expected_lfsr8=0x92`, `pid1_base=0`, `pid1_bound=4,903,936`, `pid2_base=4,903,936`, `pid2_bound=5,318,656`, `max_batch=2`, `n_edges=20`, canonical 20-edge PE graph table, trailing IEEE `CRC32` (`[508..511]`) |
| **LBA `1..2047`** | `~1 MiB` | Reserved (zeroed header sectors 1..7) |
| **LBA `2048..141849`** | `71,578,368 B` | Exact `"FLSMOLN4"` weight binary (`139,802` sectors × 512 B) |

---

## 3. Canonical 256-Bit FLUID Protocol & Fabric Topology

### 3.1 Lossless 256-Bit Token Wire Format (`fpga/rtl/fluid/token_defs.vh`)
| Bit Range | Width | Field | SmolLM2 / FLUID Usage |
| :--- | ---: | :--- | :--- |
| `[255:240]` | `16` | `destination` | 16-bit canonical PE ID (Table 3.2) |
| `[239:232]` | `8` | `port` | PE input port / logical graph node on multi-node linear PE |
| `[231:224]` | `8` | `type_tag` | `TTYPE_UINT64 (0x02)`, `TTYPE_CAP_REQ (0x06)`, `TTYPE_CAP_RESP (0x07)`, `TTYPE_ERROR (0x08)` |
| `[223:216]` | `8` | `request_id` | Tagged request ID (preserved losslessly across all hops; matched on `err_flush_valid`) |
| `[215:208]` | `8` | `flags` | `[0]=reset_ctx`, `[1]=skip_lm`, `[6:2]=layer_id (0..30)`, `[7]=sub_phase (0=Attn, 1=FFN)` |
| `[207:192]` | `16` | `sequence_id` | `[11:0]=chunk_idx` (`0..287` / `0..95` / `0..767`); M5 `B=2` tags: `[15]=b2`, `[14]=slot`, `[13]=tenant`, `[12]=unpark` |
| `[191:128]` | `64` | `value` | Actual tensor data chunk (`2 × signed Q15.16`) or argmax `{logit[31:0], 16'd0, tok_id[15:0]}` or error code |
| `[127:120]` | `8` | `cap_tag` | `1 = MEM` |
| `[119:112]` | `8` | `cap_rights` | Bitmask: `0x01=READ`, `0x02=WRITE`, `0x04=EXEC` |
| `[111:80]` | `32` | `cap_base` | DDR3 beat base (24-bit enforced at bridge & PE checks) |
| `[79:48]` | `32` | `cap_bound` | DDR3 beat exclusive bound (24-bit enforced; handles `2^23 = 8,388,608` without wrap) |
| `[47:32]` | `16` | `owner_pid` | Hardware-minted owner PID (`1` or `2`) |
| `[31:16]` | `16` | `caller_pid` | Hardware-stamped ingress PID (never trusted from UART payload) |
| `[15:0]` | `16` | `instance_id` | 16-bit hardware LFSR nonce (minted by `pe_capmint`) |

*Sideband signal (1-bit hardware wire, non-software-accessible):* `cap_sealed` (asserted solely by `pe_capmint` on mint or by `pe_capmint` lookup-hit at host ingress, propagated strictly by `router_fluid_256` and verified PEs; stripped on any error token).

### 3.2 Complete Canonical PE Catalog (`fluid_smol_fabric.v`)
| PE ID | Module | Role | Key Hardware Implementation (M6 `b71c4c6`) |
| :--- | :--- | :--- | :--- |
| `0x6000` | `pe_fork_cap` (`pe_fork.v`) | Residual Fork | Unmodified `pe_fork.v` + `fluid_cap_check`; `MERGE_OUT=0`: `p0` direct always-ready to `u_vec_add`, `p1` to `u_rmsnorm` |
| `0x6001` | `pe_fork_cap` (`pe_fork.v`) | Parallel Linear Fork | Unmodified `pe_fork.v` + `fluid_cap_check`; fans out `RMSNorm`, `Attn`, `SwiGLU` to `u_lin0 || u_lin1` |
| `0xA000` | `pe_smol_boot` | Autonomous Boot PE | On `calib_done`, sends canonical 256b tokens to `PE_SD_IO` (probe `"FLUIDGR1"`), `PE_CAPMINT` (mint PID 1/2), `PE_SD_IO` (cap-checked DMA) |
| `0xB000` | `pe_capmint` | Capability Root-of-Trust | Hardware partition table, 16-bit Galois LFSR nonce generator, `PIN_BY_PID` (M5), lookup validator for host ingress, 2-cycle `chk_settle` |
| `0xC100` | `pe_smol_sd_io` | Storage I/O PE | Wraps zero-BSRAM `sd_ddr_loader.v` + internal `fluid_cap_check` (2-cycle `S_CAP_CHK`), `"FLSMOLN4"` magic check, hardware GF(2⁸) LFSR-8 |
| `0xD000` | `pe_smol_embed` | Token Embedding PE | Pure-fabric `0`-DSP sequential shift-add NF4 dequantizer (`36` beats → `288` chunks) |
| `0xD100` | `pe_smol_rmsnorm` | RMSNorm PE | `x_even/x_odd` + `gamma_mem` (`3` BSRAMs), 1-op/cyc `sum_sq`/scale, 27-bit unified `div`/`isqrt`/`inv`, 1.0 chunk/cyc emit |
| `0xD200` | `pe_smol_linear` (`ROLE=0`) | Parallel Linear PE 0 | **16 NF4×INT8 MAC/cyc** (`16 MULT9X9`, `4 MULT18X18`, `1 MULT36X36`), local 1-elem/cyc `MULT36X36` activation quant, `255`-beat zero-drain DDR3 bursts (`WQ`, `WO[0:287]`, `WGATE`, `WDOWN[0:287]`, `LM[0:24575]`) |
| `0xD201` | `pe_smol_linear` (`ROLE=1`) | Parallel Linear PE 1 | **16 NF4×INT8 MAC/cyc** (M6) / **4 MAC/cyc** (M5 `B=2`); balanced 1:1 split (`WK+WV`, `WO[288:575]`, `WUP`, `WDOWN[288:575]`, `LM[24576:49151]`) |
| `0xD300` | `pe_smol_attn_gqa` | GQA Attention + KV PE | 3-port join (`Q/K/V`), 2-wide parallel K-dot (`4×MULT18X18`, `0` forbidden DSPs), overlapped `S_K_SC_MUL`, 1-cyc `S_EXP`, 4-cyc `S_V_SKIP`, `vacc`+`layer_pos` folded into `kv_mem`/`score_buf` (`7` BSRAMs total) |
| `0xD400` | `pe_smol_vec_add` | Residual Join & Argmax PE | Dedicated always-ready `p0` residual port + router `p1` (`WO`/`WDOWN`) + `p2/p3` 2-PE LM argmax join (`res_even/odd[288]`) |
| `0xD600` | `pe_smol_rope` | Rotary Position PE | Unified 1-BSRAM `rope_mem[0:127]` (`cos/sin` + `Q/K` + folded `layer_pos[96:127]`), registered `pos_we_r` |
| `0xD700` | `pe_smol_swiglu` | SwiGLU Activation PE | 2-port join (`GATE || UP`), `sig_lut` pROM + split `1024+512` `gate`/`up` (`7` BSRAMs), 1-op/cyc in-place Pass 1 & Pass 2 |
| `0xFFFF` | `PE_SINK` | Host Sink | Terminates final predicted token (`tok_id`, `logit`) or `TTYPE_ERROR` to host UART/controller |

**Shared Arbitrated Infrastructure Modules (Non-PE Services):**
- `router_fluid_256.v`: 4-cycle registered pipeline (`Cycle 0` parallel 2-LUT-level dual-priority RR arbiter using registered `out_readys_r` → `Cycle 1` `grant_settle_r` 2-cycle crossbar settle → `Cycle 2` `grant_v_r` live `xfer_fire` / `grant_is_err_r` → `Cycle 3` `grant_ack_r` registered `in_readys`).
- `ddr3_smol_bridge.v`: 6-port arbitrated UG290 DDR3MI bridge (`4` SDPB `512×128b` split into zero-FF ping-pong dual-bank `Bank 0 [0:255]` || `Bank 1 [256:511]` with 1-cycle `will_pop` lookahead + 2-bit quadrant overflow guard + inline 24-bit capability bounds check).
- `smol_mul_service.v` (`smol_shared_mul.v`): 4-port arbitrated 5-cycle `48×37` signed DSP multiplier (`1×MULT36X36 + 2×MULT18X18`, `0` forbidden DSPs).
- `smol_qdiv_service.v`: 3-port arbitrated 39-bit group-quantization + softmax `inv20` integer divider.

**Token Hops per Single-Token Forward Pass (Exact Hardware Counter):**
- Prefill (`skip_lm=1`): `288,002` canonical 256-bit hops/token (deterministic, zero jitter).
- Decode (`skip_lm=0`): `289,156` canonical 256-bit hops/token (deterministic, zero jitter).
- Autonomous Boot (`PE_BOOT`): `9` canonical 256-bit hops (M4/M6 `B=1`) / `13` canonical 256-bit hops (M5 dual-tenant `PID 1 + PID 2`).

---

## 4. Hardware Capability Security & Fault-Recovery Proof Matrix

### 4.1 Error Codes (`fluid_llm_defs.vh`)
| Code | Constant | Trigger Condition |
| :---: | :--- | :--- |
| `0x01` | `ERR_INVALID_CAP` | `cap_sealed == 0` (unminted/forged/tampered/wrong 16-bit nonce) or `cap_tag != 1` |
| `0x02` | `ERR_RIGHTS_DENIED` | Missing required `READ` (`0x01`), `WRITE` (`0x02`), or `EXEC` (`0x04`) bit |
| `0x03` | `ERR_OUT_OF_BOUNDS` | `[req_base, req_base + req_len)` outside `[cap_base, cap_bound)`, overflow, or cross-tenant RO/KV violation |
| `0x0C` | `ERR_PROC_MISMATCH` | Full 16-bit `caller_pid != owner_pid` or `caller_pid == 0` (no 8-bit truncation wrap) |

### 4.2 Verified Adversarial & Fault-Recovery Matrix (Live Silicon + RTL Simulation)
| # | Scenario / Attack Vector | Expected Hardware Action | Error Code | Live Silicon | RTL Sim |
| :-: | :--- | :--- | :---: | :---: | :---: |
| 1 | Self-certified forgery (`caller=99, owner=99`, R\|W\|X, valid range) on infer & `PE_SD_IO` | `cap_sealed=0` → reject, `0` DDR3/SPI ops | `0x01` | PASS (M0–M6) | PASS (`tb_smol_canonical`, `tb_fluid_security`) |
| 2 | `cap_tag=0 / caller=0` supervisor bypass | Reject (`0` bypass), `0` DDR3 ops | `0x01` | PASS (M0–M6) | PASS |
| 3 | Tampered/forged OOB capability (`bound=0x7FFFFF`) | `cap_sealed=0` → reject, `0` DDR3 ops | `0x01` | PASS (M0–M6) | PASS |
| 4 | `PE_CAPMINT` OOB partition request (`PID 1` requests `0x7FFFFF`) | Reject at `pe_capmint (0xB000)` | `0x03` | PASS (M0–M6) | PASS |
| 5 | UART `PID 2` partition impersonation (`pid=2, [4903936, 8388608)`) | Ingress pins `caller_pid=1` → reject | `0x03` | PASS (M0–M6) | PASS |
| 6 | Blind-guessed `PID 1` cap (exact minted tuple, wrong `nonce=0`) | Lookup miss (`cap_sealed=0`) → reject | `0x01` | PASS (M0–M6) | PASS |
| 7 | 8-bit PID truncation spoof (`caller=0x0100, owner=1`) | Full 16-bit compare → reject | `0x0C` | — | PASS (`tb_smol_canonical`, `tb_fluid_security`) |
| 8 | Cross-PID replay (`hw_pid=2` replays valid `PID 1` cap+nonce with `tok.caller=1`) | Ingress stamps `caller_pid=2 != owner_pid=1` | `0x0C` | — | PASS (`S5c`, `T8`) |
| 9 | Mid-graph rights fault (minted `R\|X` cap lacks `WRITE`) | Blocks `PE_SD_IO` & blocks KV write inside `pe_smol_attn_gqa` (`18,563` cyc, `1,763` hops in M6); `err_flush_valid` + `err_abort_r` drains active linear bursts cleanly (`187` cyc) | `0x02` | PASS (M0–M6) | PASS (`S8`) |
| 10 | `PE_SD_IO (0xC100)` forged unsealed DMA token | Reject before SPI/DDR3 (`0` beats) | `0x01` | PASS (M4–M6) | PASS (`tb_smol_boot T2`) |
| 11 | `PE_SD_IO (0xC100)` minted `R\|X` (no `WRITE`) DMA token | Reject before SPI/DDR3 (`0` beats) | `0x02` | PASS (M4–M6) | PASS (`tb_smol_boot T3`) |
| 12 | `PE_SD_IO (0xC100)` undersized `[0, 1000)` DMA cap | Reject before SPI/DDR3 (`0` beats) | `0x03` | PASS (M4–M6) | PASS (`tb_smol_boot T4`) |
| 13 | `PE_SD_IO (0xC100)` cross-tenant OOB DMA (`beat 4,915,200`) / `PID 2` RO weights | Reject before SPI/DDR3 (`0` beats) | `0x03` | PASS (M4–M6) | PASS (`tb_smol_boot T5, T8`) |
| 14 | **Live Cross-Tenant KV Bank Isolation (`PID 1` targeting `PID 2` KV Bank 1)** | Blocked inside `pe_smol_attn_gqa` (`16,983` cyc, `0` DDR3 KV writes) + bi-directional `PID 2 → PID 1` in sim | `0x03` | **PASS (M5 `e92f730`)** | **PASS (`T4C-1`, `T4C-2`)** |
| 15 | Direct forged mid-graph injection into every PE (`S6a–S6i`, `T10a–T10f`) | All 9 SmolLM2 PEs & 6 Micro-GPT PEs reject, `0` DDR3 cmds | `0x01` | — | PASS |
| 16 | Orphaned chunk eviction (`S7`), twin `S_ERR` flush (`S9`), 24-bit `2^23` bound (`S10`), post-fault recovery (`S11`) | Zero poison, zero `err_abort_r` leak, next inference `100%` bit-exact | — | PASS (post-attack `40/40`) | PASS (`S7–S11`) |
| 17 | Corrupted MicroSD byte during `PE_SD_IO` DMA (`tb_smol_boot T6`) | Caught by hardware GF(2⁸) LFSR-8 mismatch | `0x86` | Verified via `lfsr8=0x92` | PASS (`T6`) |

**Live Security Proof Totals:** `9/9` (M0–M2) → `12/12` (M3) → `13/13` (M4 & M6) → **`14/14`** (M5 Multi-Tenant).

---

## 5. Complete Silicon Progression & Controlled A/B Comparison

All measurements on identical **Sipeed Tang Primer 20K (`GW2A-LV18PG256C8/I7`, 128 MB DDR3)** running identical **`SmolLM2-135M-Instruct` (`AWQ NF4_LUT7_G32`, `68.26 MiB`)**.

| Milestone / Commit | Architecture & Key Changes | `clk_x1` / DDR3 (MHz) | Actual Fmax / TNS (ns) | Logic / FF / CLS | BSRAM / DSP (Forb.) | EDA Power (mW) | 40-Tok Prefill (`pos=0`) | 39-Tok Decode (`pos=0`) | Decode `tok/s/W` (EDA) | Boot / Live Security / Parity |
| :--- | :--- | :---: | :---: | :---: | :---: | :---: | :---: | :---: | :---: | :--- |
| **Non-Canonical P4b** (`2cacf66`, Superseded) | Custom 201b baton (`router_smol`), shared `smol_tensor_mem`, 32 MAC, `B=1..4`, self-certified caps | `84.375` / `337.5` | `84.534` / `0.000` | `77%` / `72%` / `93%` | `40/46` / `17.75` (`0`) | `868.2` | `16.04` (`B=4`) | `6.12` (`B=1`, `163.4 ms`) | `7.05` (`B=1`) | UART 5.5m / Self-cert / `40/40` |
| **Canonical v1** (`b257da3`) | Exact 256b FLUID, `0` scratchpad, `pe_fork` × 2, `pe_capmint`, unpipelined `4+4` MAC | `75.600` / `302.4` | `61.63` (Hold `0.000`) | `82%` / `68%` / `94%` | `42/46` / `7.25` (`0`) | `750.4` | `0.81` | `0.64` (`1,570 ms`) | `0.85` | UART / `8/8` / `3×40/40` |
| **Canonical v2 / Phase 0** (`15ab385` / `d6e9a94`) | Pipelined `16+8` MAC, hw ingress `caller_pid`, 40B `0x06` telemetry, 1-BSRAM RoPE | `63.000` / `252.0` | `63.057` / `0.000` | `17,380` (`84%`) / `68%` / `9,804` (`95%`) | `42/46` / `15.25` (`0`) | `687.0` (`1.2–1.3 W` USB) | `4.14` (`4.41`) | `3.30` (`3.81`, `303.5 ms`) | `4.80` (`2.54–2.75` wall) | UART / `9/9` / `2×40/40` |
| **Phase 1a-Alt** (`85af3ee`) | Zero-BSRAM Dual-Bank `ddr3_smol_bridge` FIFO (`-72.9%` DDR stall) | `63.000` / `252.0` | `63.176` / `0.000` | `17,407` (`84%`) / `68%` / `9,768` (`95%`) | `42/46` / `15.25` (`0`) | `687.0` (`1.2–1.3 W` USB) | `4.74` (`5.09`) | `3.68` (`4.34`, `271.7 ms`) | `5.36` (`2.95` wall) | UART / `9/9` / `2×40/40` |
| **Phase 1b+** (`13127bc`) | All-4-Phases 2:1 balance, local `MULT36X36` 1-elem/cyc quant, direct `fres_p0`, LFSR-8 upload | `69.750` / `279.0` | `69.834` / `0.000` | `17,563` (`85%`) / `10,861` (`68%`) / `9,836` (`95%`) | `42/46` / `15.25` (`0`) | `747.8` | `6.33` (`6.91`) | `4.70` (`5.70`, `212.8 ms`) | `6.29` | UART / `9/9` / `2×40/40` |
| **Milestone 1** (`9821fbc`) | 1-op/cyc `SwiGLU`/`RMSNorm`/`Attn`, exact `V`-skip, 2:1 sharded `LM_HEAD` + `vec_add` argmax | `69.750` / `279.0` | `70.158` / `0.000` | `17,970` (`87%`) / `10,666` (`66%`) / `9,928` (`96%`) | `42/46` / `15.25` (`0`) | `~750` | `7.76` (`8.46`) | `5.89` (`7.03`, `169.9 ms`) | `~7.85` | UART / `9/9` / `2×40/40` |
| **Milestone 2** (`980356a`) | Balanced `16+16 = 32` MACs, zero-FF dual-bank prefetch, `0`-DSP `embed`, `qdiv inv20` | `77.625` / `310.5` | `77.695` / `0.000` | `17,306` (`84%`) / `10,272` (`64%`) / `9,762` (`95%`) | `43/46` / `20/24` (`0`) | `849.5` | `10.56` (`11.71`) | `7.90` (`9.80`, `126.5 ms`) | `9.30` (`12.43` pref) | UART / `9/9` / `2×40/40` |
| **Milestone 3 (Phase 1)** (`8de4b83`) | Zero-BSRAM autonomous MicroSD SPI loader (`31.60 s`), `vacc` folded into `kv_mem`/`score_buf` (`42` BSRAM), `3`-DSP `shared_mul` | `77.625` / `310.5` | `78.085` / `0.000` | `17,196` (`83%`) / `10,340` (`64%`) / `9,741` (`94%`) | `42/46` / `20/24` (`0`) | `839.6` | `10.56` (`11.71`) | `7.90` (`9.80`, `126.5 ms`) | `9.41` | **SD `31.60 s`** / `12/12` / `2×40/40` |
| **Milestone 4 (Phase 2A)** (`31a46f4`) | Canonical 256-bit `PE_BOOT (0xA000)` + `PE_SD_IO (0xC100)` (`9` boot hops, `"FLUIDGR1"` LBA 0) | `77.625` / `310.5` | `77.704` / `0.000` | `17,251` (`84%`) / `10,614` (`66%`) / `9,797` (`95%`) | `42/46` / `20/24` (`0`) | `839.8` | `10.56` (`11.71`) | `7.90` (`9.80`, `126.5 ms`) | `9.41` | **PE_BOOT `31.60 s` (`9` hops)** / `13/13` / `2×40/40` |
| **Milestone 5 (Phase 2B)** (`e92f730`, `main`) | Canonical Tagged `B=2` batching (`16+4` 4:1 split, `20` MACs), **hardware multi-tenant `PID 1 \|\| PID 2` KV isolation** (`13` boot hops) | `77.625` / `310.5` | `77.626` / `0.000` | `17,507` (`85%`) / `10,894` (`68%`) / `9,881` (`96%`) | `42/46` / `17/24` (`0`) | `830.9` | `8.43` (`B=2`), `8.45` (2-ten) | `6.07` (2-ten agg, `164.8 ms/tok`), `5.73` (`B=1`) | `7.31` (2-ten) | **PE_BOOT `31.60 s` (`13` hops)** / **`14/14`** / `40/40` (`B=2`, 2-ten, `B=1`) |
| **Milestone 6** (`b71c4c6`, `milestone6-10tok-b1`) | **Turbo Attention** (`2`-wide K-dot, overlapped `S_K_SC_MUL`, 1-cyc `S_EXP`, 4-cyc `S_V_SKIP`) + **`255`-beat zero-drain linear** + **`84.375 MHz`** | **`84.375` / `337.5`** | **`84.520` / `0.000`** | **`17,258` (`84%`) / `10,717` (`67%`) / `9,770` (`95%`)** | **`42/46` / `21/24` (`0`)** | **`903.8`** (`53.9 °C` Tj) | **`12.70` (`13.62`)** | **`9.97` (`10.30` tok0, `~11.4` pos0, `100.3 ms`)** | **`11.03` (`14.05` pref)** | **PE_BOOT `29.07 s` (`9` hops)** / **`13/13`** / **`2×40/40`** |
| **Milestone 7 Phase 3** (`2efc9ae`, **2 Boards**) | **Open-source `QuickDDR3`**, full 256b `PE_LINK (0xC200)` (`PMOD0+1`, 7b+CRC-5), `48` cluster MACs (`2:1`), `2:1` GQA KV-reuse + **2-wide `V_MAC`**, `85`-beat double-buf DDR3 prefetch | **`81.000` / `324.0`** | **`81.912` / `0.000`** | **`17,090` (`83%`) / `8,852` (`55%`) / `9,496` (`92%`)** | **`38/46` / `20.25/24` (`0`)** | **`738.8` / board** (`1,477.6` cluster, `48.7 °C` Tj) | **`18.36` (`19.33`)** | **`15.00` (`66.7 ms/tok`, `150.5%` of M6)** | **`10.15` (`12.43` pref)** | **Dual PE_BOOT `30.3 s` (`9` hops)** / **`2×13/13` live 2-board** / **`2×40/40`** |
| **Hardened Release** (Dec 30, **2 Boards**) | **Audit #1–#11:** 14-sym `PE_LINK` (CRC-16 + Go-Back-N + idle-gap resync + RX pause + peer PID/cap check), SD CRC-16 + IEEE CRC-32, `ddr_calib_err`/`model_loaded_ok` gates, `QuickDDR3` `tWPRE=1.0 tCK` | **`81.000` / `324.0`** | **`81.167` / `0.000`** | **`17,676` (`86%`) / `9,213` (`57%`) / `9,665` (`94%`)** | **`38/46` / `20.25/24` (`0`)** | **`739.8` / board** (`1,479.5` cluster) | **`17.17`** | **`14.19` (`70.5 ms/tok`, `142.3%` of M6)** | **`9.59` (`11.60` pref)** | **Dual PE_BOOT `30.3 s` (CRC-16+CRC-32)** / **`2×13/13` live 2-board** / **`2×40/40`** |

**Headline Speedup Ratios (All 100% Canonical 256-Bit FLUID, 100% Bit-Exact `40/40`):**
- Canonical v1 (`0.64 tok/s`) → Milestone 6 (`9.97 tok/s`): **`15.58×` decode speedup** (`15.68×` prefill: `0.81 → 12.70 tok/s`).
- Canonical v1 (`0.64 tok/s`) → Milestone 7 Phase 3 2-Board (`15.00 tok/s`): **`23.44×` decode speedup** (`22.67×` prefill: `0.81 → 18.36 tok/s`).
- Milestone 6 single-board (`9.97 tok/s` decode / `12.70 tok/s` prefill @ `84.375 MHz`) → Milestone 7 Phase 3 2-Board (`15.00 tok/s` decode / `18.36 tok/s` prefill @ `81.000 MHz`): **`150.5%` decode scaling (`1.505×`) / `144.6%` prefill scaling (`1.446×`)** at **`-165 mW`/board lower FPGA power** and `0` proprietary IP.
- Canonical v2 Phase-0 (`3.30 tok/s`) → Milestone 6 (`9.97 tok/s`): **`3.02×` decode speedup** (`3.07×` prefill: `4.14 → 12.70 tok/s`).
- Superseded Non-Canonical Command-Baton P4b (`6.12 tok/s` `B=1` @ `84.375 MHz`) → Canonical 256-Bit Milestone 6 (`9.97 tok/s` `B=1` @ `84.375 MHz`): **`+62.9%` faster at the identical `84.375 MHz` clock**, refuting the early Phase-0 hypothesis that strict 256-bit FLUID must sacrifice `B=1` throughput or Fmax on a 20K-LUT FPGA.

---

## 6. Post-Synthesis & Post-PnR Resource Breakdown (Milestone 6 `b71c4c6`)

### 6.1 Chip-Wide Post-PnR Summary (`rtl/impl/pnr/project.rpt.txt`)
- **Logic:** `17,258 / 20,736` (`84%`): `14,485` LUT, `2,635` ALU, `0` ROM16, `23` SSRAM (`RAM16`)
- **Registers:** `10,717 / 16,173` (`67%`): `10,710` Logic FF (`69%`), `7` I/O FF, `0` Latches
- **CLSs:** `9,770 / 10,368` (`95%`), `0` unrouted nets (Placement `1m 01s`, Routing `1m 13s`, Total PnR `2m 14s`)
- **BSRAM:** `42 / 46` (`92%`): `36` SDPB, `4` SDPX9B, `2` pROM (`4` BSRAMs free)
- **DSP:** `21 / 24` (`88%`): `32` `MULT9X9` (`8` macros), `14` `MULT18X18` (`7` macros), `3` `MULT36X36` (`6` macros), **`0` `ALU54D`, `0` `MULTADDALU18X18`, `0` `MULTALU36X18`**
- **Static Timing (`-setup 0.20` uncertainty on `clk_x1`):**
  - `clk` (`27.000 MHz`): `215.551 MHz` Fmax, `0.000 TNS` Setup & Hold
  - `mem_clk` (`337.500 MHz`): `2016.128 MHz` Fmax, `0.000 TNS` Setup & Hold
  - `clk_x1` (`84.375 MHz`): `84.520 MHz` Fmax (`+0.020 ns` WNS Setup, `0.000 TNS` Setup & Hold across all 6 clocks)
- **Power (`project.power.html`):** `903.783 mW` total (`782.447 mW` dynamic, `121.336 mW` quiescent, `53.94 °C` Tj @ `32.02 °C/W`).

### 6.2 Per-Module Synthesis Resource Table (`rtl/impl/gwsynthesis/project_syn_rsc.xml`, `b71c4c6`)
| Module | LUT | ALU | Reg (FF) | SSRAM | BSRAM | DSP Primitives | Notes |
| :--- | ---: | ---: | ---: | ---: | ---: | :--- | :--- |
| `top_tang20k_smol` (self) | `781` | `71` | `530` | `0` | `0` | — | UART 3 Mbps, ingress `caller_pid=1`, cap cache, telemetry |
| `u_ddr3` (`DDR3MI` IP) | `1,844` | `124` | `3,050` | `12` | `8` | — | Official Gowin 1:4 DDR3 controller + PHY |
| `u_fabric` (glue/mux) | `966` | `16` | `23` | `0` | `0` | — | Direct channels, `dir_err_gnt_r`, `fqkv_in_tok` mux |
| `u_router` (`router_fluid_256`) | `1,142` | `26` | `82` | `0` | `0` | — | 256-bit crossbar + 2-LUT-level parallel RR arbiter |
| `u_mul_service` + `u_mul` | `605` | `38` | `409` | `0` | `0` | `2 M18 + 1 M36` (`3.0`) | 4-port arbitrated 5-cyc `48×37` signed mul |
| `u_qdiv_service` | `299` | `37` | `189` | `0` | `0` | — | 3-port 39-bit quant + softmax `inv20` divider |
| `u_ddr_bridge` | `740` | `127` | `342` | `0` | `4` | — | 6-port UG290 bridge, zero-FF dual-bank `512×128b` FIFO |
| `u_capmint` (`0xB000`) | `54` | `32` | `287` | `0` | `0` | — | Hardware partition table + 16b LFSR nonce + ingress validator |
| `u_boot` (`0xA000`) | `153` | `0` | `91` | `0` | `0` | — | Autonomous `PE_BOOT` FSM (`FLUIDGR1` → `CapMint` → `PE_SD_IO`) |
| `u_sd_io` (`0xC100`, incl. `u_sd`, `u_cap`) | `643` | `53` | `406` | `0` | `0` | — | SDHC SPI loader (`227` LUT) + `fluid_cap_check` (`69` LUT) + LFSR-8 |
| `u_embed` (`0xD000`, incl. `u_cap`) | `482` | `125` | `407` | `0` | `0` | `0` | Pure-fabric shift-add NF4 dequantizer |
| `u_fork_res` (`0x6000`, `pe_fork.v`) | `24` | `16` | `232` | `0` | `0` | — | Unmodified `pe_fork.v` (`9` LUT, `210` FF) + `u_cap` |
| `u_rmsnorm` (`0xD100`, incl. `u_cap`) | `1,095` | `163` | `469` | `0` | `3` | — | `x_even`, `x_odd`, `gamma_mem`; 1-op/cyc pipeline |
| `u_fork_qkv` (`0x6001`, `pe_fork.v`) | `28` | `16` | `235` | `0` | `0` | — | Unmodified `pe_fork.v` (`10` LUT, `210` FF) + `u_cap` |
| `u_lin0` (`0xD200`, 16 MAC/cyc) | `1,341` | `447` | `989` | `3` | `5` | `16 M9 + 4 M18 + 1 M36` (`8.0`) | `local_mem` (1) + `xq_0..3` (4); `255`-beat zero-drain |
| `u_lin1` (`0xD201`, 16 MAC/cyc) | `1,315` | `448` | `986` | `2` | `5` | `16 M9 + 4 M18 + 1 M36` (`8.0`) | `local_mem` (1) + `xq_0..3` (4); `255`-beat zero-drain |
| `u_rope` (`0xD600`, incl. `u_cap`) | `499` | `131` | `495` | `0` | `1` | — | Unified `rope_mem[0:127]` (`cos/sin` + `Q/K` + `layer_pos`) |
| `u_attn` (`0xD300`, incl. `u_cap`) | `1,695` | `345` | `931` | `6` | `7` | `4 M18` (`2.0`) | 2-wide K-dot, overlapped `S_K_SC_MUL`, 1-cyc `S_EXP`, 4-cyc `S_V_SKIP` |
| `u_swiglu` (`0xD700`, incl. `u_cap`) | `498` | `43` | `337` | `0` | `7` | — | `sig_lut` (1) + `gate_lo/hi` (3) + `up_lo/hi` (3) |
| `u_vec_add` (`0xD400`, incl. `u_cap`) | `303` | `106` | `227` | `0` | `2` | — | `res_even/odd` + `LM_HEAD` argmax join |
| **Total (`top_tang20k_smol`)** | **`14,507`** | **`2,364`** | **`10,717`** | **`23`** | **`42`** | **`32 M9 + 14 M18 + 3 M36` (`21.0`)** | **0 forbidden DSPs** |

### 6.3 GW2A-18C Die-Band Floorplan (`rtl/smol/tang_primer_20k_smol.cst`)
- Physical macro rows: BSRAM rows at `R10`, `R28`, `R46`; DSP rows at `R19` (`12` macros) and `R37` (`12` macros).
- DSP row balance (preventing cross-die 18-row vertical DSP splits):
  - **Row `R19` (`11/12` DSP macros):** `u_lin0` (`8` macros, `R[13:31]`) + `u_mul_service` (`3` macros, `R[18:36]`).
  - **Row `R37` (`10/12` DSP macros):** `u_lin1` (`8` macros, `R[31:52]`) + `u_attn` (`2` macros, `R[26:52]`).
- Additional region constraints: `u_ddr_bridge` (`R[1:22]`), `u_embed` (`R[8:26]`), `u_fork_res` (`R[10:26]`).

---

## 7. Live Silicon Telemetry, Scaling & Power Measurements

### 7.1 Context-Length Scaling & Effective DDR3 Bandwidth (Live Silicon)
| Milestone (`clk_x1`) | `pos=0` Prefill (`skip_lm=1`) | `pos=0` Decode (`skip_lm=0`) | `pos=39` Decode | `pos=78` Decode | 40-Tok Golden Prefill | 39-Tok Golden Decode | Peak Sustained DDR3 BW |
| :--- | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| Phase-0 (`63.000 MHz`) | `14,297,620` (`4.41`) | `16,515,654` (`3.81`) | `18,237,245` (`3.45`) | `19,958,693` (`3.16`) | `4.14 tok/s` (`9.66 s`) | `3.30 tok/s` (`303.5 ms`) | `433 MB/s` (`LM_HEAD`) |
| Dual-Bank (`63.000 MHz`) | `12,371,056` (`5.09`) | `14,513,585` (`4.34`) | `16,234,765` (`3.88`) | `17,950,743` (`3.51`) | `4.74 tok/s` (`8.43 s`) | `3.68 tok/s` (`271.7 ms`) | `449 MB/s` (`LM_HEAD`) |
| All-4 2:1 (`69.750 MHz`) | `10,100,764` (`6.91`) | `12,237,568` (`5.70`) | `13,959,936` (`5.00`) | `15,679,136` (`4.45`) | `6.33 tok/s` (`6.32 s`) | `4.70 tok/s` (`212.8 ms`) | `407 MB/s` (full tok) |
| Milestone 1 (`69.750 MHz`) | `8,248,523` (`8.46`) | `9,924,829` (`7.03`) | `11,296,617` (`6.17`) | `12,341,735` (`5.65`) | `7.76 tok/s` (`5.15 s`) | `5.89 tok/s` (`169.9 ms`) | `503 MB/s` (full tok) |
| Milestone 2–4 (`77.625 MHz`) | `6,628,006` (`11.71`) | `7,920,255` (`9.80`) | `9,278,115` (`8.37`) | `10,308,981` (`7.53`) | `10.56 tok/s` (`3.79 s`) | `7.90 tok/s` (`126.5 ms`) | `680 MB/s` (`0.55 b/cyc`) |
| **Milestone 6 (`84.375 MHz`)** | **`6,196,660` (`13.62`)** | **`~7.40M` (`~11.4`)** | **`8,193,990` (`10.30`)** | **`8,679,755` (`9.72`)** | **`12.70 tok/s` (`3.15 s`)** | **`9.97 tok/s` (`100.3 ms`)** | **`~770 MB/s` (`0.57+ b/cyc`)** |
| **Milestone 7 Phase 1 (`75.938 MHz`, 2-Board `DDR3MI`)** | `7,616,400` (`9.97`) | `~9.10M` (`~8.3`) | `9,401,246` (`8.08`) | `9,888,760` (`7.68`) | `9.42 tok/s` (`4.25 s`) | `7.86 tok/s` (`127.3 ms`) | Dual DDR3 (`32` cluster MAC/cyc) |
| **Milestone 7 Phase 3 (`81.000 MHz`, 2-Board `QuickDDR3`)** | **`4,191,145` (`19.33`)** | — | **`5,251,037` (`15.43`)** | **`5,533,025` (`14.64`)** | **`18.36 tok/s` (`2.18 s`)** | **`15.00 tok/s` (`66.7 ms`)** | **`1,090 MB/s` combined (`0.429`/`0.392` b/cyc)** |

*Note on `O(pos)` Attention Scaling:*
- Phase-0 (`pos=0 → 78`): `+44,200` cyc/position (`2.25M → 5.70M` cyc).
- Milestone 2 (`pos=39 → 78`, `V`-skip): `+26,432` cyc/position (`9.28M → 10.31M` cyc).
- Milestone 6 (`pos=39 → 78`, 2-wide K-dot + overlapped `S_K_SC_MUL` + 1-cyc `S_EXP` + 4-cyc `S_V_SKIP`): **`+12,455` cyc/position** (`8,193,990 → 8,679,755` cyc — **`3.55×` lower `O(pos)` slope** than Phase-0!).

### 7.2 Live Silicon Multi-Tenant & `B=2` Results (Milestone 5 `e92f730`, `77.625 MHz`)
- **Single-Tenant `B=2` Causal Prefill (`--golden --b2`, `2/2` consecutive):** `40/40` bit-exact, `8.43 tok/s` (`4.75 s` hw vs `7.96 tok/s` `B=1` = `+6.0%`; `9.32 tok/s` at `pos=0`, `16.66M` cyc/pair).
- **2-Tenant Concurrent Decode (`--multi-tenant`, `PID 1` Bank 0 `||` `PID 2` Bank 1):**
  - Tenant 0 (`PID 1`): `40/40` bit-exact golden FPGA response.
  - Tenant 1 (`PID 2`, concurrent isolated prompt *"Explain gravity in two short sentences."*): coherent independent output, zero KV bleed.
  - Throughput: `8.45 tok/s` aggregate prefill (`77` tokens in `9.11 s` hw), `6.07 tok/s` aggregate decode (`78` tokens = `39` pairs in `12.85 s` hw, `164.8 ms/tok` amortized vs `5.73 tok/s` `B=1` = `+6.0%`).

### 7.3 Power Measurements (Distinguishing Measured Wall Power vs. EDA Core Estimate)
- **Measured Whole-Board USB Power (inline USB-C wattmeter at Phase-0/Dual-Bank `63 MHz`, covering `GW2A-18C` + `128 MB DDR3` + `BL702/FT2232H` + bucks + LEDs):** **`1.2–1.3 W`** (`1.3 W` idle, `1.2–1.3 W` peak continuous inference across 82 tokens).
- **Gowin EDA Post-PnR FPGA-Only Power (`project.power.html`):** `687.0 mW` (`63 MHz`) → `747.8 mW` (`69.75 MHz`) → `830.9–849.5 mW` (`77.625 MHz`) → **`903.78 mW`** (`84.375 MHz`, `782.45 mW` dynamic, `121.34 mW` quiescent, `53.94 °C` Tj).
- *(Physical inline USB-C wattmeter measurement at `84.375 MHz` M6 not yet repeated since power meter was detached; quote `903.78 mW` strictly as Gowin EDA FPGA-only power and `1.2–1.3 W` strictly as `63 MHz` measured whole-board power.)*

---

## 8. Negative Results, Hardware Boundaries & Ablation Studies

### 8.1 `GW2A-18C` Place-and-Route (`DesRoute`) Empirical Boundaries
1. **Unoptimized `16+16` MACs (`Phase 1a`, Dec 5):** `5/5` consecutive Gowin PnR runs failed `DesRoute` (`17,360–18,183` Logic, `44/46` BSRAM, `95–97%` CLS). Resolved in **Milestone 2** by: (a) `0`-DSP `pe_smol_embed` (`-2` DSPs, `-85` LUTs, `-95` async-reset loads), (b) `-227` async-reset loads in `pe_smol_rmsnorm`, (c) static `cur_wbeat` (`-128` LUT3s/PE), (d) zero-FF ping-pong dual-bank FIFO, and (e) explicit GW2A-18C DSP-row floorplanning (`R19` vs `R37`).
2. **`B=2` + `16+16` MACs vs. `16+4` 4:1 Split (Milestone 5):** `B=2` state + `16+16` exceeded `GW2A-18C` routing capacity; dropping `u_lin1` to `4` MACs (`16+4 = 20` MACs, zero-adder power-of-2 row splits `448+128` / `2560+512`) closed `0.000 TNS` @ `77.626 MHz` (`17/24` DSP, `42/46` BSRAM, `94.2%` MAC load balance).
3. **Frequency Ceiling (`87.750 MHz` vs `84.375 MHz`, Milestone 6):** `4/4` builds targeting `87.750 MHz` (`351 MHz` DDR3) stalled or failed `DesRoute` at `95%` CLS; **`84.375 MHz`** (`337.5 MHz` DDR3) closed cleanly with **`0.000 TNS`** (`84.520 MHz` actual Fmax) in `2m 14s`.
4. **DSP Macro Split Failure (Milestone 6):** Growing `u_attn` from `1 → 2` DSP macros (`4×MULT18X18`) without a row constraint caused `DesRoute failed` when `R19` had only `1/12` free DSP slots (splitting `u_attn` across 18 rows); pinning `u_attn` to `R[26:52]` (row `R37`, `4` free slots) restored clean `1m 13s` routing and `0.000 TNS`.

### 8.2 Offline Quantization & LM-Head Pre-Filter Ablations (`smollm2/eval_optimizations.py`)
| Study | Method | Extra Storage | Metric / Top-1 Exactness (40 Golden States) | Verdict |
| :--- | :--- | ---: | :--- | :--- |
| **Codebook (951,552 `hf_model` G32 blocks)** | Current `NF4_LUT7` (4b) | `0 B` | Avg SQNR **`21.00 dB`** | Deployed (bit-exact baseline) |
| **Codebook** | Distribution-fitted `LUT4` (4b) | `0 B` | Avg SQNR **`21.21 dB`** (`+0.21 dB` all 10 matrices) | `0`-cost drop-in upgrade (needs weight re-export) |
| **Codebook** | Distribution-fitted `LUT3` (3b) | `-25%` | Avg SQNR **`14.55 dB`** (`-6.45 dB` vs 4b) | Rejected (PTQ 3-bit requires QAT) |
| **LM-Head Pre-Filter (49,152 vocab)** | `1-bit sign` coarse pass | `+3.54 MiB` | `40/40` @ `Top-1024` (worst rank `532`, `73.9%` LM bytes saved); `39/40` @ `Top-512`; `35/40` @ `Top-64` | Viable only at `Top-1024` (+3.54 MiB) |
| **LM-Head Pre-Filter** | `Sub-dim 288` (first half dims) | `0 B` | `40/40` @ `Top-1024` (worst rank `576`, `47.9%` LM bytes/MACs saved); `39/40` @ `Top-512` | Best zero-storage pre-filter if approximate/two-pass desired |
| **LM-Head Pre-Filter** | `2-bit G32` coarse pass | `+7.08 MiB` | `38/40` @ `Top-256` (worst rank `915`, `52.5%` saved) | Strictly dominated by `1-bit sign` |
| **LM-Head Pre-Filter** | `Sub-dim 144` / `TopVar` | `0 B` | `39/40` @ `Top-2048`; `TopVar` degraded rank | Rejected |
| **LM-Head Low-Rank** | SVD rank `64–192` on `WTE` | `+2–6 MiB` | Worst rank **`> 11,000`** (isotropic tied embeddings) | Rejected (conclusive negative result) |

### 8.3 Micro-GPT Autonomous Weight-Streaming & DAG Prefetch Ablation (`WEIGHT-STREAMING.md`)
- Constrained `54 MB/s` memory bus (`iverilog`): intra-PE rolling prefetch + cross-stage DAG prefetch reduced non-QKV memory stalls by **`-99.6%`** (`705,600 → 2,772` cycles), recovering **`95.5%`** of static on-chip throughput (`424` vs `444 tok/s`) with **`0` speculative capability leaks** under cross-process attacks.

### 8.4 Silicon Bring-Up & Synthesis Anomalies Resolved
- **BL702 USB-FS 64-Byte Cyclic Packet Rotation:** Tang Primer 20K's onboard BL702 debugger (`12 Mbps` USB-FS, `maxpkt=64`) intermittently rotated 64-byte packets by 2 bytes, invisible to commutative 8-bit XOR (`XOR(rotate(X, 2)) == XOR(X)`). Replaced XOR with primitive **GF(2⁸) LFSR-8 (`poly 0x11D`, period 255)** in hardware (`top_tang20k_smol.v`, `pe_smol_sd_io.v`) and host (`tang_smol_chat.py`, `make_sd_image.py`), catching `100%` of rotations.
- **Gowin `MULTADDALU18X18` Inference:** Adding 2-wide K-dot in `pe_smol_attn_gqa.v` initially inferred `2` forbidden `MULTADDALU18X18` macros; inserting `(* syn_keep = 1 *)` on `l0_lo_k/l1_lo_k/l0_hi_k/l1_hi_k` forced fabric partial-product merge (`0` forbidden DSPs).

---

## 9. Autonomous Self-Booting Storage Architecture (`PE_BOOT` + `PE_SD_IO`)

| Parameter | Milestone 4 (`31a46f4`, `77.625 MHz`) | Milestone 5 (`e92f730`, `77.625 MHz`) | Milestone 6 (`b71c4c6`, `84.375 MHz`) |
| :--- | ---: | ---: | ---: |
| Boot Mechanism | Autonomous `PE_BOOT (0xA000)` on `calib_done` | Autonomous dual-tenant `PE_BOOT` (`PID 1 + PID 2`) | Autonomous `PE_BOOT (0xA000)` on `calib_done` |
| SDHC SPI Clock (`clk_x1 / 4`) | `19.406 MHz` | `19.406 MHz` | `21.094 MHz` |
| Payload Loaded (`"FLSMOLN4"`) | `4,473,648` beats (`71.58 MB`) | `4,473,648` beats (`71.58 MB`) | `4,473,648` beats (`71.58 MB`) |
| Wall Boot Time / Throughput | `31.60 s` (`2.27 MB/s`) | `31.60 s` (`2.27 MB/s`) | **`29.07 s` (`2.46 MB/s`)** |
| Canonical 256b Boot Hops | `9` | `13` | `9` |
| Graph Descriptor Verified | `"FLUIDGR1"`, `graph_valid=1`, `n_edges=20` | `"FLUIDGR1"`, `graph_valid=1`, `n_edges=20` | `"FLUIDGR1"`, `graph_valid=1`, `n_edges=20` |
| Hardware Integrity Checksum | `lfsr8 = 0x92` (`SD_OK = 0x00`) | `lfsr8 = 0x92` (`SD_OK = 0x00`) | `lfsr8 = 0x92` (`SD_OK = 0x00`) |
| Extra BSRAMs (`PE_BOOT + PE_SD_IO`) | `0` | `0` | `0` |

---

## 9.5 Milestone 7: 2-Board Canonical 256-Bit FLUID Tensor-Parallel Cluster (`PE_LINK = 0xC200`)

### 9.5.1 Physical Cluster Topology & Autonomous Dual-Board Boot
- **Hardware Cluster:** Two identical Sipeed Tang Primer 20K boards (`GW2A-LV18PG256C8/I7`, 128 MB DDR3 each) running the **exact same single bitstream** (`rtl/tang20k_smol.fs`), connected point-to-point via 8 unshielded 20 cm DuPont jumper wires on `PMOD0` (`T6, T7, T8, T9, P6, R8, P8, P9`) plus 2 `GND` return wires (`3V3` pins unconnected).
- **Runtime Role Assignment (`UART 0x08`):** `tp_mode=0` (tri-state Hi-Z standalone/idle), `tp_mode=1` (Rank 0 Master: drives `pmod0[3:0]`, receives `pmod0[7:4]`), `tp_mode=2` (Rank 1 Worker: drives `pmod0[7:4]`, receives `pmod0[3:0]`). `PULL_MODE=DOWN` on toggle-strobe lines (`T6`, `P6`) prevents spurious edges during mode arming.
- **Autonomous Dual-MicroSD Boot:** Each board independently boots the exact same `FLUIDGR1` + `FLSMOLN4` image (`4,473,648` beats = `71.58 MB`) from its own MicroSD card via `PE_BOOT (0xA000)` → `PE_CAPMINT (0xB000)` → `PE_SD_IO (0xC100)` with independent 16-bit hardware capability nonces:
  - **Board A (Rank 0 Master):** `SD_OK`, `sdhc=1`, `graph_valid=1`, `n_edges=20`, `beats=4,473,648`, `time=32.30 s` (`2.22 MB/s` @ `18.984 MHz` SPI), `lfsr8=0x92`, `9` canonical boot hops.
  - **Board B (Rank 1 Worker):** `SD_OK`, `sdhc=1`, `graph_valid=1`, `n_edges=20`, `beats=4,473,648`, `time=32.49 s` (`2.20 MB/s` @ `18.984 MHz` SPI), `lfsr8=0x92`.
- **Host Transparency:** Host sends inference prompts exclusively to Board A (Master). Board A's `PE_LINK (0xC200)` forwards `MSG_INFER` (`tag=0xFF`) over `PMOD0` to wake Board B autonomously (Board B suppresses duplicate UART sink output and returns only its LM-head argmax winner `tag=0xFE`).

### 9.5.2 `PE_LINK (0xC200)` Inter-Board Protocol & Tensor-Parallel Partitioning
- **2-BSRAM Full-Duplex Bridge (`rtl/smol/pe_smol_link.v`):** `234` LUT / `21` ALU / `232` FF / `2` BSRAM (`1×512×36b` TX + `1×512×36b` RX = 256 frames each way) / `0` DSP. Universal 72-bit wire frame (`{tag[7:0], data[63:0]}` = `24 × 3-bit` dual-edge toggle-strobe symbols, zero wire bubbles).
- **Physical-Layer Signal-Integrity Characterization on 20 cm Unshielded DuPont Wires (`PMOD0`):**

| `DRIVE` | `TOG_PERIOD` / `HALF_TICK` | Symbol Period (`clk_x1`) | Receiver Filter | Live Silicon Outcome (Full 30-Layer SmolLM2-135M + Active DDR3) |
| :--- | :--- | ---: | :--- | :--- |
| `8 mA` | `8 / 3` | `103.1 ns` (`77.625 MHz`) | `2`-stage | Immediate token-0 hang (`Γ_S = -0.61` transmission-line ringing) |
| `4 mA` | `6 / 2` | `77.3 ns` (`77.625 MHz`) | `2`-stage | Ran `~84` tokens; `~2×10⁻⁶` BER caused rare logit LSB flips / hang |
| `4 mA` | `8 / 3` | `103.1 ns` (`77.625 MHz`) | `3`-sample (`rx_s3`) | Ran `~333K` worker hops; dropped 1 toggle edge under DDR3 switching noise |
| **`4 mA`** | **`12 / 5`** | **`158.0 ns` (`75.938 MHz`)** | **`3`-sample (`rx_s3`)** | **`0` bit errors across `387M+` wire bits (`5/5 × 40/40` golden + live prompt, `453` tokens!)** |

- **Exact 2-Board Tensor-Parallel Split (`TP_ONLY=1`, 1:1:1:1 symmetric `8+8` MACs/board = `32` cluster MAC/cyc):**
  - Replicated per board (`12.3%` of model weights): `WQ`, `WK`, `WV`, `RoPE`, `GQA_ATTN` (zero attention sync latency).
  - Sharded 50/50 across Board 0 & Board 1 (`87.7%` of model weights, `117.9M` weights → `58.95M`/board):
    - `WO` (`576` rows → `288`/board = `144`+`144`, `144` frames/layer exchanged over `PE_LINK` into `pe_smol_vec_add`).
    - `WGATE` & `WUP` (`1,536` rows → `768`/board, saving `2` BSRAMs in `pe_smol_swiglu` via `TP_ONLY=1`).
    - `SwiGLU` quantized activations (`24` groups/board = `96` xq + `12` sx = `108` frames/layer exchanged via `u_lin0` unified local+remote mirror `NO_LOCAL_QUANT=1` on `u_lin1`).
    - `WDOWN` (`576` rows → `288`/board = `144`+`144`, `144` frames/layer exchanged into `pe_smol_vec_add`).
    - `LM_HEAD` (`49,152` vocab → 4 symmetric `12,288`-row shards across `{B0.lin0, B0.lin1, B1.lin0, B1.lin1}`; Board 1 sends 1 winning `{logit, tok_id}` frame `tag=0xFE` to Board 0's `pe_smol_vec_add` 3-way tie-breaking argmax join).
  - Total inter-board traffic: `396` frames/layer × `30` layers + `2` control frames = `11,882` frames/token (`855,504` wire bits/token each direction; `2.37 MB/s` per direction / `4.74 MB/s` aggregate @ `TOG_PERIOD=12, 75.938 MHz`).

### 9.5.3 Milestone 7 Post-PnR Resources, Static Timing (`0.000 TNS`), Power & Live Silicon Results
- **Clocking & Timing (`project_tr_content.html`, `0.000 TNS` across all 6 clock domains):**
  - `clk`: `27.000 MHz` (`233.566 MHz` Fmax, `0.000 TNS` Setup & Hold).
  - `mem_clk` (`IDIV_SEL=3, FBDIV_SEL=44, ODIV_SEL=2`): `303.750 MHz` (`607.5 MT/s` DDR3, `2016.128 MHz` Fmax, `0.000 TNS` Setup & Hold).
  - `clk_x1`: **`75.938 MHz`** (`75.942 MHz` actual Fmax, `+0.001 ns` WNS Setup, **`0.000 TNS` Setup & Hold** across all 6 clocks).
- **Per-Board Silicon Utilization (`project.rpt.txt`, `project_syn_rsc.xml`):**
  - **Logic:** `17,132 / 20,736` (`83%`; `14,636` LUT + `2,358` ALU + `23` SSRAM) | **CLS:** `9,775 / 10,368` (`95%`)
  - **Registers:** `10,905 / 16,173` (`68%`, `0` latches)
  - **BSRAM:** `38 / 46` (`83%`: `30` SDPB + `6` SDPX9B + `2` pROM; `u_link` = `2` BSRAMs)
  - **DSP:** `17 / 24` (`71%`: `16×MULT9X9`, `14×MULT18X18`, `3×MULT36X36`; **`0` forbidden `ALU54D`/`MULTADDALU18X18`/`MULTALU36X18`**)
  - **EDA Power (`project.power.html`):** `774.742 mW` per board (`653.254 mW` dynamic, `121.489 mW` quiescent; `1.549 W` combined 2-board core).
- **Live 2-Board Silicon Verification (`smollm2/tang_smol_chat.py --tp-worker`):**
  - **Hardware Capability Red-Team (`--verify-caps`):** **`13/13` PASS** (forged caps, `cap_tag=0`, OOB bounds, cross-PID impersonation, blind nonce, mid-graph R|X KV write denial, and all 4 `PE_SD_IO` DMA blocks).
  - **Golden Bit-Exactness (`3/3` consecutive post-verify runs + `2/2` pre-reflash runs = `5/5`):** **`40/40` TOKENS 100% BIT-EXACT** vs. Python AWQ `NF4_LUT7_G32` reference (`pos=0` prefill `7,616,400` cyc = `9.97 tok/s`; 40-tok prefill **`9.42 tok/s`** in `4.25 s` hw; 39-tok decode **`7.86 tok/s`** = `127.3 ms/tok` in `4.96 s` hw; `~246,500` canonical 256-bit hops/token on Master).
  - **Live Second Prompt (`"Explain neural networks in one sentence."`):** **`9.45 tok/s`** prefill (`37` tok in `3.91 s` hw), **`8.03 tok/s`** decode (`21` tok in `2.61 s` hw, `124.5 ms/tok`), coherent exact `<|im_end|>` termination.
- **Honest Area & Throughput Scaling Analysis (`GW2A-18C` Boundary):**
  - Upgrading `u_lin0` from `8 → 16` MACs (`16+8 = 48` cluster MAC/cyc, `TP_BAL_21=1`, `40/46` BSRAM, `18/24` DSP) passed `tb_smol_2board.v` `100%` bit-exact (`VOCAB_SIZE=96`, including Board 1 `u_lin1` argmax win `tok=88`), but landed at `9,819/10,368` CLS (`95%`) and hit `DesRoute failed` on `GW2A-18C` (`~39` CLSs above the `~9,780` CLS routing ceiling with `PE_LINK` + `PE_BOOT` + `PE_SD_IO` + `DDR3MI`).
  - Consequently, the routable 2-board `GW2A-18C` cluster runs `8+8 = 16` MAC/cyc per board = **`32` MAC/cyc cluster total** (identical aggregate MAC count to single-board Milestone 6's `16+16 = 32` MAC/cyc @ `84.375 MHz`), yielding `7.86–8.03 tok/s` vs. `9.97 tok/s` single-board due to the `10%` lower clock (`75.938` vs `84.375 MHz`), `12.3%` replicated attention projections, and `~19 ms/tok` exposed `PMOD0` wire latency at `TOG_PERIOD=12`. On a slightly larger die (`>= 25K` LUTs, e.g., `GW5A-25`/`GW2A-55`), retaining `16+16` MACs/board (`64` cluster MAC/cyc) removes the area trade-off while reusing the exact same `PE_LINK (0xC200)` RTL and dual-SD boot architecture.

### 9.5.4 Open-Source `QuickDDR3` Integration & Full-FLUID-Fidelity 2-Board Baseline (Phase 2 — Dec 2026)
- **DDR3 Controller Replacement (`rtl/quickddr3/`, Apache-2.0, `nand2mario/quickddr3`):** Replaced Gowin's encrypted `DDR3MI` IP + `mem_pll` with the open-source `QuickDDR3` controller (`PHY_FAMILY="GW2A"`, `DEVICE="GW2A-18C"`, `FREQ_MODE=2` → `324.0 MHz` DDR3 CK / `81.0 MHz` `clk_x1`, `LOOKAHEAD=0`, `ASYNC_CLK=0`, `ADDR_MAP="RBC"`, `u_rpll` pinned to `PLL_L[0]`, `ddr_addr_13` tied LOW on `C8`). Eliminates `100%` of proprietary AES-128 encrypted IP from `project.vg`.
- **Full FLUID Architectural Fidelity Over `PE_LINK (0xC200)`:** Upgraded `PE_LINK` to carry full 256-bit canonical FLUID tokens (`0xFC..0xFF` 4×64-bit router-to-router tunnel) for `INFER`, `LM` winner, `TTYPE_ERROR`/abort, and generic remote-PE routing, enforcing `fluid_cap_check` on every PE and ingress path across both boards while keeping capability-bound header-compressed bulk streams (`0x00..0xFB`) for `WO`, `SwiGLU`, and `WDOWN`.
- **Direct Before vs. After — Encrypted Gowin `DDR3MI` (`23ea31d`) vs. Open-Source `QuickDDR3` (Live 2-Board Silicon):**

| Metric | Encrypted Gowin `DDR3MI` (`23ea31d`) | Open-Source `QuickDDR3` (Dec 2026) | Delta / Impact |
| :--- | ---: | ---: | :--- |
| **Cluster MACs / Cycle** | `8+8` × 2 = `32` (`16+8` hit `DesRoute failed`) | **`16+8` × 2 = `48` MACs** | **+50% MACs now fit & route on `GW2A-18C`** |
| **Fabric / DDR3 Clock** | `75.938 / 303.750 MHz` | **`81.000 / 324.000 MHz`** | `+6.7%` (exact `27` cyc/bit @ `3 Mbps` UART) |
| **Logic (LUT/ALU)** | `17,132 / 20,736` (`83%`) | **`16,037 / 20,736` (`78%`)** | **`-1,095` Logic** |
| **Registers (FF)** | `10,905 / 16,173` (`68%`) | **`8,219 / 16,173` (`51%`)** | **`-2,686` FFs freed** |
| **CLS** | `9,775–9,819 / 10,368` (`95%` cliff) | **`9,173 / 10,368` (`89%`)** | **`-602` CLSs freed** |
| **BSRAM** | `38–42 / 46` (`83–92%`) | **`34 / 46` (`74%` — `12` FREE)** | **`-4 to -8` BSRAMs freed (`0` in DDR3 core)** |
| **DSP (`0` forbidden)** | `17 / 24` | **`19.25 / 24`** (`27×9`, `13×18`, `3×36`) | `0` `ALU54D` / `MULTADDALU18X18` / `MULTALU36X18` |
| **STA Closure (`81.0 MHz`)** | `0.000 TNS` @ `75.94 MHz` | **`0.000 TNS` Setup & Hold (`81.104 MHz`, WNS `+0.016 ns`)** | Closed across all 8 clocks (`TOG_PERIOD=8` baseline; `TOG_PERIOD=12` diagnostic build had `-1.77 ns` on `u_link/rx_hd_st -> local_mem/DI`, to be closed in Phase 3) |
| **Live 2-Board `--verify-caps`** | Bypassed `PE_LINK` (non-unified) | **`13/13 PASS` live in 2-board TP** | Unified 2-board cap & synchronized `TTYPE_ERROR` abort domain |
| **Autonomous Dual-SD Boot** | `32.30 s / 32.49 s` (`lfsr8=0x92`) | **`30.28 s / 30.46 s` (`4,473,648` beats, `lfsr8=0x92`)** | Fixed `sd_ddr_loader.v` `S_WAIT_FE` timeout `14'h3FFF` (`6.5 ms`) → `18'h3FFFF` (`103.5 ms` > SD `T_NAC`) + `card_ready<=0` on error |
| **Golden Bit-Exactness** | `40/40` bit-exact | **`40/40` bit-exact ×2 consecutive runs** | `100%` LSB parity across `>3.2 GB` QuickDDR3 traffic + `938,836` `PMOD0` frames |
| **Prefill (40 tok, `PMOD0` `TOG=12`)** | `9.42 tok/s` (`4.25 s` hw) | **`10.22 tok/s` (`3.91 s` hw; `pos=0` `11.06 tok/s`)** | `+8.5%` |
| **Decode (39 tok, `PMOD0` `TOG=12`)** | `7.86 tok/s` (`127.3 ms/tok`) | **`8.21 tok/s` (`121.8 ms/tok`)** | `+4.5%` (not yet `>= 15.0 tok/s` M7 scaling bar) |
| **Live Bytes / Token (`pos=0` prefill)** | Not measured | **`32.73 MB/board` (`65.46 MB` total DDR3), `213.9 KB` link** | `2,045,614` DDR3 beats/board, `11,884` frames each way |
| **Live Bytes / Token (`pos=78` decode)** | Not measured | **`43.06 MB/board` (`86.12 MB` total DDR3), `213.9 KB` link** | `2,691,202` DDR3 beats/board (`0.263` b/cyc), `11,884` frames each way |

- **Silicon Findings & Honest Bottleneck Attribution (Why Speed Only Moved `+4.5%` So Far):**
  1. **DDR3 is NOT the current bottleneck (`0.263 beats/cycle` = `~27%` of QuickDDR3 bandwidth):** Switching from `DDR3MI` to `QuickDDR3` did not magically double `tok/s` while the pipeline remained stalled behind wire/attention/compute imbalances; its primary breakthrough is freeing **`2,686` FFs, `602` CLSs, and `12` BSRAMs**, breaking the `GW2A-18C` `DesRoute` cliff so Phase 3 optimizations actually fit.
  2. **`PMOD0` 3-bit link serialization (`~34 ms/tok` at `TOG_PERIOD=12`):** Measured directly on silicon: raising `TOG_PERIOD` from `8 → 12` added `+1,081,000` cycles (`+13.35 ms/tok`) at `pos=0` (`6.24M → 7.32M` cycles). At `DRIVE=4, TOG_PERIOD=8`, `19/20` `pos=0` runs matched `1,922,559` exactly and `1/20` had a single-bit flip (`1,922,650`, `~3×10⁻⁸` BER); restoring `DRIVE=8, TOG_PERIOD=12, HALF_TICK=5` yielded `0` errors across `40/40 × 2` consecutive golden runs.
  3. **6× redundant GQA KV-cache fetches (`+25.5 ms/tok` by `pos=78`):** Measured `+2,250` DDR3 beats/pos (`75` beats/layer/pos = `9 Q heads × (4 K + 4 V) + 3` scales) and `+35,000` cycles/pos (`+0.43 ms/pos`) because both boards compute all 9 Q heads and re-read each KV head `3×` from external DDR3 (`+5.6 MB/tok` extra KV reads at `pos=78`, plus `+8.8 MB/tok` duplicated `Q/K/V` weights = `86.12 MB/tok` vs `71.5 MB/tok` single-board).
  4. **8-MAC `WUP` imbalance (`~22 ms/tok`):** `u_lin1` (8-MAC) computes all `768` `WUP` rows at `4 cyc/beat` while `u_lin0` (16-MAC) finishes `WGATE` in half the time and idles (`~7.4 ms/tok` recoverable via `2:1` balanced `WGATE+WUP`).
  5. **Host UART `PE_SD_IO` error-flag bug fixed:** `top_tang20k_smol.v` previously overwrote `fab_out_is_err_r` on `!fab_out_valid` cycles; gating it on `if (fab_out_valid)` restored `13/13` live `--verify-caps`.
  6. **Phase 3 Scaling Plan (Enabled by QuickDDR3's `12` Free BSRAMs & `11%` Free CLS):** `PMOD0+PMOD1` widening (`7` data + `1` toggle + `CRC-5`, `~-24 ms/tok`), `2:1` head-split + `3×` GQA KV-tile-reuse Attention (`~-19 ms/tok` and `~-13 MB/tok` external DDR3), `2:1` balanced `WGATE+WUP` (`~-7.4 ms/tok`), and `QuickDDR3 LOOKAHEAD=1` (`~-4 to -5 ms/tok`) → projected **`~15.5–16.5 tok/s`** @ `81 MHz` (**`~18.5–20 tok/s`** @ `99 MHz` if timing closes), cleanly exceeding the `>= 150%` (`>= 15.0 tok/s`) Milestone 7 target.

### 9.5.5 Milestone 7 Phase 3: Full-FLUID `15.00 tok/s` 2-Board Scaling (`PMOD0+PMOD1` + `2:1` GQA/FFN + 2-Wide `V_MAC` + Double-Buffered DDR3 Prefetch — Dec 29, 2026)
- **Architectural Upgrades Executed (100% Full FLUID Fidelity, Zero Proprietary IP):**
  1. **7-Bit `PMOD0+PMOD1` `PE_LINK (0xC200)` + Hardware USB CRC-5 (`rtl/smol/pe_smol_link.v`):** `11` symbols × `7` data bits + `5`-bit USB CRC-5 (`DRIVE=8`, `HYSTERESIS=HIGH`, `rx_s2[7:1]` center-offset sampling `1` cycle after `rx_s3[0]` toggle edge). Asymmetric self-clocked timing at `81.0 MHz`: **Master (`tp_rank==0`)** `TOG_PERIOD=12 / HALF_TICK=5` (`148.1 ns/sym`, `132` cyc/frame); **Worker (`tp_rank==1`)** `TOG_PERIOD=8 / HALF_TICK=3` (`98.8 ns/sym`, `88` cyc/frame). Carries full 256-bit router-to-router FLUID tokens (`0xFC..0xFF`) for `INFER`, `LM` winner, `TTYPE_ERROR`/abort, and generic remote-PE routing, plus cap-bound bulk tensor streams (`0x00..0xFB`).
  2. **`2:1` Head-Split + `3×` GQA KV-Tile-Reuse + 2-Wide `V_MAC` (`rtl/smol/pe_smol_attn_gqa.v`):** Master computes `KV 0,1 / Q 0..5`; Worker computes `KV 2 / Q 6..8`, scoring all 3 GQA Q heads per single KV fetch (`-13.49 MB/tok` combined external DDR3 at `pos=78`). Reuses the existing second `34×8` DSP lane during `S_V_MAC` (**`0` extra DSPs**, **`0` forbidden DSPs**) via even/odd `vacc` banks (`+2` BSRAMs → `38/46`), halving `S_V_MAC` from `16 → 8` cycles/beat.
  3. **2:1 Balanced `WGATE + WUP` + Background Double-Buffered `85`-Beat (`5×17`) DDR3 Streaming Prefetch (`rtl/smol/pe_smol_linear.v`, `rtl/smol/ddr3_smol_bridge.v`):** Pre-requests next `85`-beat superblock chunk while `burst_rem < 64` (max buffered+inflight `148 < 161` bridge `cur_qdiff3` 3-bit occupancy guard, `b0_inflight`-guarded `b0_empty_r`, symmetric `b0_stall_r`, registered `b1_pref_ok_r`), lifting live sustained DDR3 utilization from `0.263 → 0.429 b/cyc` (`pos=78`) without requiring `LOOKAHEAD=1`.
- **Final Post-PnR Resources, Static Timing (`0.000 TNS`) & Power (`rtl/impl/pnr/project.rpt.txt`, `project.power.html`):**
  - **Clocking & Timing (`0.000 TNS` Setup & Hold across ALL 8 clock domains):** `clk = 27.000 MHz` (`157.722 MHz` Fmax), `clk_x4 / clk_x4_90 = 324.000 MHz`, `clk_x1 = 81.000 MHz` (**`81.912 MHz` actual Fmax**, **`+0.137 ns` WNS Setup**, `0` violated endpoints).
  - **Per-Board Silicon Utilization:** **Logic** `17,090 / 20,736` (`83%`: `14,122` LUT, `2,674` ALU, `49` SSRAM) | **Registers** `8,852 / 16,173` (`55%`, `0` latches) | **CLS** `9,496 / 10,368` (`92%`) | **BSRAM** `38 / 46` (`83%`: `34` SDPB, `2` SDPX9B, `2` pROM; `8` free) | **DSP** `20.25 / 24` (`85%`: `27×MULT9X9`, `15×MULT18X18`, `3×MULT36X36`; **`0` forbidden DSPs**).
  - **EDA Power (`project.power.html`):** **`738.793 mW`** per board (`617.170 mW` dynamic, `121.623 mW` quiescent, **`48.66 °C` Tj**; **`1.478 W`** combined 2-board core = **`10.15 tok/s/W` decode** / **`12.43 tok/s/W` prefill**).
- **RTL Simulation Suite (100% Bit-Exact):**
  - `tb_smol_boot.v`: **`7/7 PASS`** (`9` canonical 256b boot hops, `lfsr8=0x64`, all SD/cap fault tests).
  - `tb_smol_canonical.v`: **`ALL PASS`** (`pos=0` `295,844` cyc, `pos=1` + 30% DDR3 stalls `298,437` cyc, `UG290 viol=0`, security `S1..S11` ALL PASS).
  - `tb_smol_2board.v`: **`9/9 PASS`** (`pos=0` `150,535` cyc = **`1.93×` faster**, `pos=1` `158,017` cyc = **`1.85×` faster**, `0` diffs across all 576 elements on both boards, `B1-win`, `TEST 4..9` incl. live CRC-5 wire-flip fault injection).
- **Live 2-Board Silicon Verification (`smollm2/tang_smol_chat.py --clk-mhz 81.0 --verify-caps --golden`, 2 Consecutive Runs):**
  - **Live 2-Board Hardware Capability Red-Team (`--verify-caps`):** **`13/13 × 2` PASS** (zero desync, zero deadlock, `0` CRC-5 errors).
  - **Golden Bit-Exactness:** **`40/40 × 2` (`80/80`) TOKENS 100% LSB BIT-EXACT** vs Python AWQ `NF4_LUT7_G32` golden reference.
  - **Throughput:** **Prefill (`40` tok)** = **`18.36 tok/s`** (`2.18 s` hw, `2.19 s` wall; `pos=0` `4,190,855–4,191,435` cyc = `19.33 tok/s`, **`144.6%` of M6**); **Decode (`39` tok, `pos=40..78`)** = **`15.00 tok/s`** (`66.7 ms/tok`, `2.60 s` hw, `2.61–2.62 s` wall; `pos=78` Master `5,532,936–5,533,114` cyc / Worker `5,528,501–5,532,328` cyc, **`150.5%` of M6**).
  - **Byte-Movement Telemetry (`pos=78` Decode):**
    - **External DDR3:** **`72.63 MB/tok` combined** (`37.96 MB` Master = `2,372,242` beats @ `0.429 b/cyc` + `34.67 MB` Worker = `2,167,042` beats @ `0.392 b/cyc`; `pos=0` Master = `29.76 MB` = `1,860,034` beats @ `0.444 b/cyc`) — **`-13.49 MB/tok` (`-15.7%`) less external DRAM traffic** than Dec 28 (`86.12 MB/tok`).
    - **Inter-Board Ribbon Link (`PE_LINK 0xC200`):** **`235.8 KB/tok`** (`121.5 KB` TX `13,504` frames + `114.2 KB` RX `12,694` frames, **`0` CRC-5 errors** across both full runs).
    - **Canonical 256-Bit Hops (`pos=78`):** `231,460–231,482` (Master) + `214,145–214,154` (Worker) = **`~445,627` hops/tok**.

---

## 10. Honest Limitations & Threats to Validity

1. **Non-Cryptographic 16-Bit Capability Nonce:** Within the fixed 256-bit `token_defs.vh` wire layout, `instance_id` provides 16 bits of hardware LFSR entropy—sufficient to block blind forgery and cross-PID confusion, but susceptible to 65,535-attempt online brute force within the same hardware-pinned PID partition. Cryptographic unforgeability requires extending the token or ingress boundary with a 64–128-bit keyed MAC (e.g., SipHash/Ascon).
2. **Physical Ingress Channel Count on Single Board:** While Milestone 5 proves live hardware KV isolation between `PID 1` and `PID 2` via `PE_CAPMINT` (`PIN_BY_PID=1`) and `PE_BOOT` dual-tenant minting, the Tang Primer 20K exposes one physical USB-UART (command-muxed tenant slot on host port). True physically separated multi-tenant host ingress requires distinct MMIO/physical apertures (e.g., Tang 138K RISC-V MMU 4 KB apertures or multi-board `PE_LINK`).
3. **Regular Static Dataflow Workload:** Transformer inference is a static, regular DAG with a structured tagged layer loop; irregular pointer-chasing, dynamic recursion, and speculative branch-heavy general-purpose programs remain untested on this silicon PoC.
4. **20K-LUT Area Ceiling:** At `95–96%` CLS (`17,258–17,507` Logic), single-board `B=1` peak speed (`16+16` MACs @ `84.375 MHz`, M6) and `B=2` multi-tenant batching (`16+4` MACs @ `77.625 MHz`, M5) are maintained on separate branches because combining both simultaneously exceeds `GW2A-18C`'s routing capacity.
5. **Power Measurement Scope:** Inline USB-C whole-board power (`1.2–1.3 W`) was measured physically at `63.0 MHz`; higher-clock milestones (`69.75 / 77.625 / 84.375 MHz`) report Gowin EDA post-PnR FPGA-only estimates (`747.8 / 830.9–849.5 / 903.8 mW`).

---

## 11. Related Work Positioning Matrix (Factual)

| Research Area | Representative Systems | Key Architectural Contrast with FLUID-SmolLM2 PoC |
| :--- | :--- | :--- |
| **Tagged-Token Dataflow & Spatial Fabrics** | MIT TTDA (Arvind & Nikhil), Manchester Dataflow, WaveScalar, Cerebras WSE, Groq TSP, SambaNova RDU | Prior spatial fabrics target datacenter ASICs with static compiler schedules and omit inline per-token hardware capabilities; this work proves dynamic tagged-token dataflow + inline capabilities + autonomous storage boot on a $35 20K-LUT FPGA. |
| **Hardware Capability Systems** | CHERI (Woodruff et al.), ARM Morello, seL4 | CHERI protects von Neumann CPU memory accesses via fat pointers; FLUID carries capabilities inline inside *dataflow tokens* directly into autonomous compute, fork, and storage I/O PEs with zero CPU. |
| **FPGA / Edge LLM Accelerators** | FlightLLM (Zeng et al.), Fact, EdgeLLM | Conventional FPGA LLM accelerators use host/soft-CPU sequencers, AXI DMA, and shared activation scratchpads; here the LLM serves as a demanding stateful workload validating a CPU-free, scratchpad-free, capability-enforced dataflow substrate. |
| **Integer-Only Quantization** | I-BERT (Kim et al.), AWQ (Lin et al.), QLoRA/NF4 (Dettmers et al.) | Used strictly as a deterministic fixed-point arithmetic vehicle (`AWQ + NF4_LUT7_G32`) yielding `100%` LSB-exact parity across Python, RTL simulation, and live silicon. |
| **Architecture Conversion (Orthogonal)** | Network of Theseus (Subramaniam et al., `arXiv:2512.04198v2`) | Software-level progressive model conversion decoupling training architecture from deployment architecture (e.g., GPT-2 → RNN); orthogonal and complementary to FLUID (could convert attention layers to RNN/SSM modules to eliminate `O(pos)` KV attention on FLUID hardware). |

---

## 12. Verification & Reproducibility Ledger

### 12.1 Golden Reference Benchmark (`smollm2/tang_smol_chat.py --golden`)
- **Prompt (40 BPE tokens incl. chat template):** `"What is an FPGA in two short sentences?"`
- **`pos=0, tok=1` Deterministic Reference:** `next_tok = 79`, `logit = 1,922,559` (exact to LSB).
- **Exact 40-Token Generated Output (100% Bit-Exact vs. Python AWQ `NF4_LUT7_G32` Reference):**
  > `A Field- programmable gate array (FPGA) is a versatile semiconductor device used for processing complex logic gates and other logic circuits. It is commonly used in various applications, including network routing and network amplification`

### 12.2 Exact Reproduction Commands
1. **All 5 RTL Simulation Testbenches (`cd tang-llm/rtl`):**
   - `tb_smol_canonical.v` (Layer-0 `pos=0/1` 18/18 bit-exact, 30% DDR3 stalls `0` UG290 violations, `S1–S11` security/recovery; M5 adds `T4A/T4B/T4C`): `iverilog -g2012 -I../../fpga/rtl/fluid -Ismol -I. -o /tmp/tb_smol.vvp ../../fpga/rtl/fluid/pe_fork.v fluid_cap_check.v pe_capmint.v pe_fork_cap.v router_fluid_256.v smol/smol_shared_mul.v smol/smol_mul_service.v smol/smol_qdiv_service.v smol/ddr3_smol_bridge.v smol/pe_smol_embed.v smol/pe_smol_rmsnorm.v smol/pe_smol_linear.v smol/pe_smol_rope.v smol/pe_smol_attn_gqa.v smol/pe_smol_swiglu.v smol/pe_smol_vec_add.v smol/sd_ddr_loader.v smol/pe_smol_sd_io.v smol/pe_smol_boot.v smol/fluid_smol_fabric.v smol/tb_smol_canonical.v && vvp /tmp/tb_smol.vvp`
   - `tb_smol_boot.v` (7/7 on M4/M6/M7; 8/8 on M5): replace `smol/tb_smol_canonical.v` with `smol/tb_smol_boot.v`
   - `tb_smol_2board.v` (M7 2-board asynchronous-clock `PE_LINK` `pos=0/1` + 576-elem audit + Board 1 LM-head win): add `smol/pe_smol_link.v` and replace testbench with `smol/tb_smol_2board.v`
   - `tb_sd_loader.v` (5/5): `iverilog -g2012 -Ismol -I. -o /tmp/tb_sd.vvp smol/sd_ddr_loader.v smol/tb_sd_loader.v && vvp /tmp/tb_sd.vvp`
   - `tb_fluid_security.v` (12/12) & `tb_fluid_llm.v` (64/64 Micro-GPT): compile with `router_llm.v pe_embed.v pe_rmsnorm.v pe_matmul_int4.v pe_attn_kv.v pe_vec_add.v pe_lm_head.v fluid_llm_fabric.v`
2. **Gowin Synthesis, PnR, STA & Bitstream (`cd smollm2/scripts`):**
   - `gw_sh build_tang20k_smol.tcl`
3. **MicroSD Image Preparation (`FLUIDGR1` + `FLSMOLN4`):**
   - `python3 smollm2/make_sd_image.py --device /dev/sdX`
4. **Live Silicon Verification (after `openFPGALoader -b tangprimer20k rtl/tang20k_smol.fs` + ~30s autonomous `PE_BOOT`):**
   - `python3 smollm2/tang_smol_chat.py --port /dev/ttyUSB1 --sd-status`
   - `python3 smollm2/tang_smol_chat.py --port /dev/ttyUSB1 --golden` (run twice consecutively; on M5 also `--golden --b2` and `--multi-tenant`)
   - `python3 smollm2/tang_smol_chat.py --port /dev/ttyUSB1 --verify-caps`
   - **Milestone 7 Phase 3 (2-Board TP over `PMOD0+PMOD1`, `81.0 MHz` `QuickDDR3`):** `python3 smollm2/tang_smol_chat.py --port <MASTER_BY_PATH> --tp-worker <WORKER_BY_PATH> --clk-mhz 81.0 --sd-status --verify-caps --golden`
