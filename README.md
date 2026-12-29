# Auxiliary Arithmetic Unit (AAU) - BPC-NDI

![Status](https://img.shields.io/badge/Status-In%20Progress-orange)
[![AAU RTL Verification](https://github.com/daniil-yeriemieiev/AAU/actions/workflows/verify.yml/badge.svg)](https://github.com/daniil-yeriemieiev/AAU/actions/workflows/verify.yml)
![FPGA](https://img.shields.io/badge/FPGA-Xilinx%20Artix--7-blue)
![Language](https://img.shields.io/badge/Language-VHDL-green)

## Description
This repository contains the semester project for the **BPC-NDI** course at Brno University of Technology (BUT). The project implements an **Auxiliary Arithmetic Unit (AAU)** on a Xilinx Artix-7 FPGA. The AAU acts as an extension unit for a simple microcontroller (MCU), performing basic arithmetic operations (addition and multiplication). Communication between the MCU (Master) and AAU (Slave) is handled via a Serial Peripheral Interface (SPI).

## Team Members
| Name | Responsibility |
| :--- | :--- |
| [**Riabchuk Rostyslav**](https://github.com/Aztecus77) | [SPI interface](./src/spi_if.vhd), Documentation,  Design Review, Verification & Testing, Synthesis & Implementation Analysis |
| [**Daniil Yeriemieiev**](https://github.com/daniil-yeriemieiev) | [Packet Control](./src/pkt_ctrl.vhd), [Arith Unit](./src/arith_unit.vhd), [Top Design](./src/aau.vhd), [Verification Environment](./tests/tb_aau.vhd) |

## Base Functions
*   **SPI Slave Communication**: Receives data and commands via SPI (MOSI) and transmits results back (MISO). Compatible with 10 kHz, 100 kHz, and 1 MHz clock frequencies.
*   **Packet Protocol**: Transactions are processed in packets (2 frames/numbers per packet). Results are sent in the subsequent packet.
*   **Fixed-Point Arithmetic**: Performs addition and multiplication using 16-bit signed numbers (8-bit integer, 8-bit fractional).
*   **Rounding & Saturation**: Implements "floor" rounding for operations and hard saturation (to `0x7FFF` or `0x8000`) in case of overflow.
*   **Error Handling**: Detects and ignores incomplete SPI frames. Implements a 1ms timeout for packet resets.

## Verification Matrix

**Legend:**
- **R**: Review of Design
- **S**: Simulation on RTL level
- **A**: Analysis
- **REQ_AAU_G**: General requirements
- **REQ_AAU_F**: Functional requirements
- **REQ_AAU_I**: Interface requirements
- **CP**: Coverpoint (verification test case)

| Completed | REQ ID | Name | Description | R | S | A | Requirement Verification | Notes/Comments |
| :---: | :--- | :--- | :--- | :---: | :---: | :---: | :--- | :--- |
| ✅ | **REQ_AAU_G_001** | Target technology | The Auxiliary Arithmetic Unit shall be designed for FPGA Xilinx Artix-7. | X | | | | |
| ✅ | **REQ_AAU_G_002** | Synchronous design | Design shall be fully synchronous, only one clock in the whole design is allowed. | X | | | In all processes within the execution units ([`spi_if`](./src/spi_if.vhd), [`pkt_ctrl`](./src/pkt_ctrl.vhd), [`arith_unit`](./src/arith_unit.vhd)), the sequential logic is strictly enclosed within `if rising_edge(clk) then` blocks. | Only statement `if rising_edge(clk) then` is allowed. |
| ✅ | **REQ_AAU_G_003** | Output signals | All output signals shall be glitch-free. | X | (X) | | In the [`spi_if`](./src/spi_if.vhd) module, data is shifted out to the `MISO` port directly from a D-flip-flop (`tx_shift` register) without traversing any combinational logic. | `MISO` must be driven directly by a register. |
| ✅ | **REQ_AAU_G_004** | Input signals | All input signals are asynchronous in nature and proper synchronization technique shall be implemented to ensure no metastability issues can appear. | X | (X) | | Two-stage synchronizers with the `ASYNC_REG` attribute are implemented for `SCLK`, `CS_b`, `MOSI` and `rst`. | Post-synthesis and post-implementation CDC analysis identified four CDC-3 synchronizer paths with no reported CDC warnings or critical violations. |
| ✅ | **REQ_AAU_G_005** | FSM Safe Implementation | All FSMs should be protected against environmental effects such as SEE to ensure no FSM can stuck in non-operational state. | X | (X) | | The `fsm_safe_state = "reset_state"` attribute provides Hamming-2 state encoding and recovery to `WAIT_FR1`. | Confirmed by synthesis and post-synthesis single-bit fault injection (EXT_15). |
| 🔳 | **REQ_AAU_G_006** | Documentation | As a minimum, following points shall be documented: Development flow, Description of design, Verification plan, Verification description, Verification report, Implementation report. | X | | | | |
| ✅ | **REQ_AAU_F_010** | Auxiliary Arithmetic Unit | The Arithmetic Unit shall perform two operations with signed numbers, addition and multiplication. | X | | | All mathematical signals inside [`arith_unit`](./src/arith_unit.vhd) utilize the standard VHDL `signed` type. | Standard (important: signed numbers). |
| ✅ | **REQ_AAU_F_011** | Format of numbers | The AAU shall perform operations in fixed-point arithmetic with 16 bit numbers, where whole part is 8 bits and fractional part is 8 bits. | | X | | [`CP_AAU_F_011`](#cp_aau_f_011) | Implicit in `signed(15 downto 0)`. Align bits properly after multiplication. |
| ✅ | **REQ_AAU_F_012** | Number rounding | Where rounding of results of arithmetic operations is necessary, floor method shall be used. | | X | | [`CP_AAU_F_012`](#cp_aau_f_012) | Floor rounding in 2's complement is simply truncating (dropping) the extra LSBs. |
| ✅ | **REQ_AAU_F_013** | Overflow of arithmetic operations | When result of arithmetic operation overflows, the result shall be saturated to maximum positive or negative value (0x7FFF, 0x8000). | | X | | [`CP_AAU_F_013`](#cp_aau_f_013) | Range: `[-128.0; 127.996]`. Saturated to `0x8000` or `0x7FFF`. |
| ✅ | **REQ_AAU_I_020** | SPI clock frequency | The AAU interface shall be compatible with SPI clock (SCLK) 10 kHz, 100 kHz and 1 MHz. | | X | | [`CP_AAU_I_020`](#cp_aau_i_020) | |
| ✅ | **REQ_AAU_I_021** | Bit ordering | In data transfer, LSb shall be sent first. | | X | | [`CP_AAU_I_021`](#cp_aau_i_021) | LSb first: shift incoming `MOSI` bit into MSb and shift the register right. |
| ✅ | **REQ_AAU_I_022** | Incomplete frame | Frame with wrong number of bits shall be ignored. | | X | | [`CP_AAU_I_022`](#cp_aau_i_022) | Only the corrupted frame is ignored; packets are assembled strictly from valid frames. |
| ✅ | **REQ_AAU_I_023** | Link reset | When reception of the second frame of a packet is not started in 1ms after the first frame was received, such packet shall be considered invalid. | | X | | [`CP_AAU_I_023`](#cp_aau_i_023) | Requires a timer. Max counter value depends on the system `clk` frequency, plus a `100 us` tolerance margin. |
| ✅ | **REQ_AAU_I_024** | Packet format | Arithmetic results shall be sent out to master in the following order: 1. Sum 2. Product | | X | | [`CP_AAU_I_024`](#cp_aau_i_024) | |

### Test Examples (Coverpoints)

#### **CP_AAU_F_011**:
  The Q8.8 format is achieved by multiplying a real number by $256 = 2^8$ (equivalent to an 8-bit left shift). Thus, sending the following inputs:

  * `MOSI_frame1` = 384 ($1.5 \times 256$)
  * `MOSI_frame2` = 576 ($2.25 \times 256$)

  The expected outputs are:

  * **Addition result:**
    * `MISO_sum` = 960 ($3.75 \times 256$)

  * **Multiplication result:**
    Multiplying two Q8.8 numbers yields an internal Q16.16 format, which must be shifted right by 8 bits to return to Q8.8.
    * $384 \times 576 = 221184$
    * $221184 / 256 = 864$
    * `MISO_product` = 864 ($3.375 \times 256$)

  *Quantization Error Note:* Choosing a number that does not yield an integer when multiplied by 256 (e.g., $2.2 \times 256 = 563.2$) results in quantization error. The testbench uses a `round` function to map it to the nearest integer before sending it to the FPGA:

  * `MOSI_frame1` = 563 ($\approx 563.2 = 2.2 \times 256$)
  * `MOSI_frame2` = 1178 ($\approx 1177.6 = 4.6 \times 256$)
  * `MISO_sum` = 1741 ($\approx 1740.8 = 6.8 \times 256$) -- $1741 / 256 = 6.800781$

#### **CP_AAU_F_012**:
  Using the quantized values from the `CP_AAU_F_011` example, we evaluate the rounding behavior of the internal hardware during multiplication:

  * `MOSI_frame1` = 563
  * `MOSI_frame2` = 1178
  * The raw 32-bit internal product is $563 \times 1178 = 663214$.
  * The exact division for shifting is $663214 / 256 = 2590.679688$.
  * The expected output is `MISO_product` = 2590.

  The fact that the output is exactly 2590 (and not mathematically rounded up to 2591) proves that the hardware implements the **floor** rounding method by truncating the lower 8 bits.

#### **CP_AAU_F_013**:
  **Positive Overflow:**

  * `MOSI_frame1` = 25600 ($100.0 \times 256$)
  * `MOSI_frame2` = 12800 ($50.0 \times 256$)
  * `MISO_sum` = 38400 ($150.0 \times 256$) $\Rightarrow$ Exceeds positive limit, saturates to `0x7FFF`.
  * `MISO_product` = $327680000 / 256 = 1280000$ ($5000.0 \times 256$) $\Rightarrow$ Exceeds positive limit, saturates to `0x7FFF`.

  *Fractional Limit Test:* The maximum representable value in Q8.8 is $+127.99609375$ (which is $(2^{15} - 1) / 256$). Adding just one minimum step ($0.0039$) causes an overflow:

  * `MOSI_frame1` = 32512 ($127.0 \times 256$)
  * `MOSI_frame2` = 256 ($1.0 \times 256$)
  * `MISO_sum` = 32768 ($128.0 \times 256$) $\Rightarrow$ Saturates to `0x7FFF` (32767).

  **Negative Overflow:**
  The minimum representable value in Q8.8 is $-128.0$ (`0x8000`).

  * `MOSI_frame1` = -25600 ($-100.0 \times 256$)
  * `MOSI_frame2` = -12800 ($-50.0 \times 256$)
  * `MISO_sum` = -38400 ($-150.0 \times 256$) $\Rightarrow$ Exceeds negative limit, saturates to `0x8000`.

#### **CP_AAU_I_020**:
  Verified within a single testbench file. A timing variable/signal (e.g., `SCLK_per`) is manipulated directly in the VHDL test stimulus process. The test suite is executed sequentially with `SCLK_per` set to `100 us` (10 kHz), `10 us` (100 kHz), and `1 us` (1 MHz). The module must successfully receive packets and output correct calculations under all three frequency conditions.

#### **CP_AAU_I_021**:
  Verified automatically across all tests. For instance, sending data with LSb first:

  * `MOSI_frame1` = 384
  * `MOSI_frame2` = 576

  Should yield:

  * `MISO_sum` = `0b0000_0011_1100_0000` = 960
  * `MISO_product` = `0b0000_0011_0110_0000` = 864

  If the output value were sent MSb first instead, we would obtain:

  * `MISO_sum` = `0b0000_0011_1100_0000` = 960 (Match, due to binary symmetry)
  * `MISO_product` = `0b0000_0110_1100_0000` = 1728 (Error)

  *False-positive prevention:* Testing exclusively with symmetric binary patterns (e.g., `0` and `-1`) can mask bit-ordering errors.

  * `MOSI_frame1` = `0b0000_0000_0000_0000` = 0
  * `MOSI_frame2` = `0b1111_1111_1111_1111` = -1

  The output would correctly be `-1` and `0` regardless of whether the shift register processes MSb or LSb first. Non-symmetric inputs (like 384 and 576) are strictly required to validate this requirement.

#### **CP_AAU_I_022**:
  Verified by sending frames with an incorrect number of bits (e.g., terminating `CS_b` prematurely after 15 bits, or sending a 17-bit frame).
  Only the corrupted frame itself is ignored—**not** the entire packet. A valid packet is assembled strictly from valid 16-bit frames. Conceptually, if 1 valid frame is sent, followed by 100 invalid frames, and then a 101st valid frame (within the link timeout), the resulting packet consists of the 1st and 101st frames.

  *Scenario:*
  1. Send a valid first frame `MOSI_frame1` (e.g., `384`).
  2. Send one or more invalid frames (short or long, with different values). The `spi_if` detects the bit-count error (`fr_err`), and `pkt_ctrl` ignores these frames while keeping `MOSI_frame1` stored and continuing to wait for the second valid frame.
  3. Send a valid second frame `MOSI_frame2` (e.g., `576`).
  4. In the subsequent packet, verify that `MISO` outputs the sum and product calculated strictly from `384` and `576`, proving the invalid frames were discarded without dropping the valid packet data.
  5. *(Edge case)*: Sending only invalid frames after reset (or after a completed packet) leaves the internal registers unchanged (zeros after reset, or the previous valid results).

#### **CP_AAU_I_023**:
  Verified by manipulating the delay between the first and second frames. Because real-world physical implementations can have slight timing inaccuracies (e.g., clock drift and synchronization latency), a `100 us` tolerance margin is added to the `1 ms` timeout threshold (`1.1 ms`).

  1. Delay = `500 us`: Packet is processed, new output generated.
  2. Delay = `999 us`: Packet is processed, new output generated.
  3. Delay = `1 ms`: Packet is processed, new output generated (within the allowed tolerance).
  4. Delay = `1.1 ms` (`1 ms` + `100 us` tolerance margin): The timeout expires. The FSM resets and invalidates the packet. Internal registers remain unchanged, and the previous calculations are preserved.

  Extended delays (`2 ms`, `3 ms`) can also be tested to ensure the timeout counter modulates/resets correctly.

#### **CP_AAU_I_024**:
  Verified automatically across all tests. The first 16 bits shifted out (`MISO_frame1`) must inherently contain the addition result, and the second 16 bits (`MISO_frame2`) must contain the multiplication result.

## Verification Strategy & Testbench Architecture

To achieve thorough functional and robustness coverage beyond minimal requirement checks, verification is built around a **self-checking VHDL testbench** paired with a **Python orchestration layer** for multi-seed regression runs and CI integration.

### Key Components
* **Configurable SPI Master BFM:** An extended `send_frame` procedure supporting dynamic `SCLK` periods, variable bit counts (`0`–`64` bits), custom `CS_b` setup/hold times, asymmetric `SCLK` duty cycles, and configurable bit ordering (`LSb`/`MSb` first).
* **Golden Reference Model & Scoreboard:** A behavioral Q8.8 model running inside the testbench alongside the DUT. It tracks the expected packet state (`WAIT_FR1`/`WAIT_FR2`), mirrors timeout and frame-error rules, computes exact signed addition and multiplication with `floor` rounding and saturation, and compares every `MISO` transaction automatically.
* **Functional Coverage Counters:** Built-in coverage bins count hits across all `CP_AAU_*` coverpoints, overflow polarities, `floor` truncation cases, clock speeds, frame lengths, and timeout boundaries, printing a coverage summary at the end of each run.
* **Passive Output Monitor:** A background process continuously inspects `MISO` after reset to detect any `'U'`/`'X'` propagation or unexpected transitions outside the system clock edge (`REQ_AAU_G_003`).

### Three-Phase Execution Flow
1. **Phase 1 — Directed Tests:** Deterministic test cases mapping 1-to-1 to every `CP_AAU_*` requirement in the Verification Matrix.
2. **Phase 2 — Corner-Case Matrix:** Exhaustive Cartesian product ($8 \times 8 = 64$ pairs) of critical signed boundary values: `{-32768, -32767, -256, -1, 0, 1, 256, 32767}`.
3. **Phase 3 — Constrained-Random Fuzzing:** Pseudo-random stimulus generation using `IEEE.math_real.uniform` seeded via testbench generics (`G_SEED1`, `G_SEED2`). Randomly varies operand values (weighted toward boundary zones), `SCLK` frequencies (`1 MHz` / `100 kHz` / `10 kHz`), inter-frame gaps (including the `1.0–1.1 ms` boundary), malformed frames, and periodic resets.

---

## Extended Verification Tests (Beyond Requirements Matrix)

In addition to the mandatory requirements, the following stress, timing, robustness, and architectural tests are planned and documented under `EXT_*` identifiers:

| Test ID | Category | Method | Description & Verification Goal |
| :--- | :--- | :---: | :--- |
| **EXT_01** | Timer Tolerance Sweep | S | Sweeps inter-frame delay around the `1.1 ms` threshold (`990 us`, `1000 us`, `1099.9 us`, `1100 us ± 5·clk`, `1101 us`, `2 ms`, `3 ms`) to verify exact timeout cutoff and synchronizer latency margin. |
| **EXT_02** | Timer Behavior on Invalid Frames | S | Tests two cases: (1) corrupted 1st frame followed by `500 us` delay does not start the timer; (2) valid 1st frame $\rightarrow$ `700 us` $\rightarrow$ corrupted 2nd frame $\rightarrow$ `700 us` $\rightarrow$ valid 2nd frame (total `1.4 ms`), verifying documented timer reset behavior on `fr_error`. |
| **EXT_03** | Min Inter-Packet Gap | S | Verifies inter-packet gaps from 50 ns to 500 ns. An additional characterization sweep from 50 ns down to 10 ns identifies pipeline latency limitations. RTL testing showed correct operation at 40 ns and 50 ns, while gaps of 30 ns and below could result in stale addition data. These boundary observations are logged separately as LIMIT_HIT. |
| **EXT_04** | SPI Timing Parameters | S | Verifies minimum `CS_b` setup/hold margins, asymmetric `SCLK` duty cycles (`20/80` and `80/20`), and non-integer-multiple `SCLK` periods (`997 ns`, `1003 ns`) to sweep all phase alignments against the `10 ns` system clock. |
| **EXT_05** | Dynamic `SCLK` Switching | S | Changes `SCLK` frequency mid-packet (e.g., Frame 1 at `10 kHz`, Frame 2 at `1 MHz` and vice versa) to verify frequency independence between frames. |
| **EXT_06** | Multi-Slave Bus Immunity | S | Drives continuous `SCLK` and `MOSI` traffic while `CS_b = '1'` (both in `WAIT_FR1` and `WAIT_FR2`) to ensure AAU ignores transactions addressed to other SPI slaves. |
| **EXT_07** | Reset Synchronization & Mid-Frame Reset | S | Asserts `rst` mid-frame (e.g., at bit 7) and releases it while `CS_b` is still `'0'` (verifying `frame_active` ignores the remainder); asserts `rst` in `WAIT_FR2`; sweeps asynchronous `rst` deassertion across `1–9 ns` offsets relative to `clk`. |
| **EXT_08** | Cold-Start & Minimum Reset Pulse | S | Verifies clean `0x0000` output on the first valid or invalid packet after reset (no `'U'`/`'X'`) and tests minimum-width (`1–2 clk`) reset pulses. |
| **EXT_09** | Negative `floor` Near Zero | S | Computes `-1 * 1` (`-0.0039 * 0.0039`): internal result `-1 / 256 = -0.00390625` must round down to `-1` (`0xFFFF`), not `0`, proving true `floor` rounding rather than truncation toward zero. |
| **EXT_10** | Two's Complement `-128.0` Traps | S | Verifies edge cases of `0x8000`: `0x8000 * 0x8000` $\rightarrow$ `0x7FFF`, `0x8000 * 0xFF00` (`-128 * -1`) $\rightarrow$ `0x7FFF`, `0x8000 * 0x0100` (`-128 * +1`) $\rightarrow$ `0x8000`, and `0x8000 * 0x0101` (`-128.5`) $\rightarrow$ `0x8000` (exact negative multiplication overflow boundary). |
| **EXT_11** | Algebraic Invariants | S | Verifies commutativity (`(A, B)` vs `(B, A)`), additive/multiplicative identities (`+0`, `*0`, `*1.0`), and opposite-sign boundary addition (`0x7FFF + 0x8000 = 0xFFFF`) without false overflow. |
| **EXT_12** | Bit Counter Saturation | S | Sends frames of length `0`, `1`, `15`, `17`, `32`, and `64` bits to verify `bit_counter` saturates at `G_BITS + 1` without wrapping back to `16`. |
| **EXT_13** | Back-to-Back Pipeline Stress | S | Streams 60 consecutive valid packets at 1 MHz SCLK with 100 ns inter-frame and inter-packet gaps to verify pipeline operation and detect stale-data leakage. |
| **EXT_14** | MISO Glitch & Unknown-State Monitor | S | Checks for invalid logic states, glitches and asynchronous MISO transitions during RTL simulation. For netlist functional simulations, exact clock-edge checking is disabled via `G_CHECK_SYNC_MISO=false` to account for primitive propagation delays. Logic-state and short-pulse checks remain active. |
| **EXT_15** | FSM SEE Recovery (`REQ_AAU_G_005`) | R / S (Post-Synth) | Confirms Hamming-2 encoding using `fsm_safe_state = "reset_state"`. The [Tcl test](./scripts/vivado_see_test.tcl) injects a single-bit fault into RX_FR1 (011), producing an illegal state (001), and automatically verifies recovery to WAIT_FR1 (000). Successfully validated in Vivado 2025.2. |
| **EXT_16** | Synchronizer Reliability Analysis (Artix-7) | A | Evaluates two-stage synchronizers using `ASYNC_REG`, CDC analysis, physical placement and inter-stage timing analysis after Place & Route. Vivado 2025.2 does not support `report_synchronizer_mtbf` for 7 Series devices. A numerical MTBF value has not been established. |

---

## Logging, Anti-Snowball Mechanism & Regression Execution

### Dual-File Logging (`std.textio`)
* **`sim_errors.log`:** Records every mismatch with full reproduction context (simulation time, phase, `pkt_id`, active `(seed1, seed2)`, `SCLK` period, frame bit counts, inter-frame gap, `MOSI` inputs, expected vs. actual `MISO` outputs), followed by the final functional coverage summary and overall `PASS`/`FAIL` status.
* **`sim_trace.csv`** *(optional, enabled via `G_LOG_ALL`)*: Full transaction trace for post-simulation analysis and coverage plotting in Python.

### Non-Blocking Execution & Anti-Snowball Recovery
Because SPI responses lag by one packet, a single state desynchronization between the DUT and the Golden Model could cause all subsequent random packets to fail in a cascade ("error snowball"). To prevent false cascades while keeping long runs unattended:
1. **Continue on Error:** Mismatches log detailed diagnostics and increment `total_errors` and `consec_errors` instead of aborting the simulation. Any passing packet resets `consec_errors := 0`.
2. **Automatic Resynchronization:** If `consec_errors >= 3`, the testbench logs a `[RESYNC]` event, asserts a clean synchronous reset to both the DUT and the Golden Model, clears `consec_errors`, and resumes testing with fresh stimuli.
3. **Periodic Planned Resets:** Every `N` random packets (e.g., `200`), the testbench injects a scheduled reset (including mid-transaction resets) to verify recovery while still allowing long uninterrupted sequences to catch slow state drift.
4. **Hard Error Cap:** If `total_errors` reaches a safety ceiling (e.g., `1000`), the run terminates gracefully to avoid flooding disk space during unattended overnight runs.

### Local Soak Testing & CI Automation
* **Local Multi-Core Soak Runner (Python + GHDL/XSim):** Launches parallel GHDL simulation workers across CPU cores with unique `(G_SEED1, G_SEED2)` pairs for a configurable wall-clock duration (e.g., overnight), aggregating all logs and errors into a single report.
* **GitHub Actions CI (`.github/workflows/verify.yml`):**
  * *Push / PR Gate:* Compiles RTL in GHDL and runs Directed + Corner-Case + `1,000` Random packets; uploads `sim_errors.log` as an artifact and fails the check if `total_errors > 0`.
  * *Scheduled / Manual Extended Run:* Supports `workflow_dispatch` / nightly cron jobs with configurable packet count and seeds for extended stress testing.

---
## Vivado Verification Workflow

### Project Setup

- Vivado version: 2025.2
- Target device: xc7a100tcsg324-1 (Artix-7)
- System clock: 100 MHz
- Design top: `aau`
- Simulation top: `tb_aau`

1. Create an RTL project in Vivado.
2. Add all VHDL design files from `src/`.
3. Add `tests/tb_aau.vhd` as a simulation source.
4. Add `constraints/aau_timing.xdc` as a constraint file.

### Synthesis and Implementation

1. Run Synthesis.
2. Open Synthesized Design and generate CDC reports.
3. Verify Hamming-2 FSM encoding in the synthesis log.
4. Run Implementation (Place & Route).
5. Generate timing, utilization, routing and CDC reports.

Bitstream generation and physical FPGA programming
are outside the scope of this verification.

### Netlist Functional Simulation

1. Set the testbench generic `G_CHECK_SYNC_MISO=false`.
2. Run Post-Synthesis Functional Simulation.
3. Run Post-Implementation Functional Simulation.
4. Save `sim_errors.log` separately after each run.

The exact clock-edge monitor is disabled for netlist
simulations to account for primitive propagation delays.
It remains enabled for RTL verification.

### SEE Fault Injection (EXT_15)

Launch Post-Synthesis Functional Simulation and execute
`scripts/vivado_see_test.tcl` using the Tcl Console.

The script automatically checks single-bit fault
injection and FSM recovery to WAIT_FR1.

---
## Verification Results & Known Limitations

### Functional Verification Results

| Verification method | Result |
| :--- | :--- |
| Overnight RTL regression | 597/597 successful runs |
| Total regression MISO checks | 24,119,702 |
| Regression errors | 0 |
| Post-Synthesis Functional Simulation | 1,510 checks, 0 errors |
| Post-Implementation Functional Simulation | 1,510 checks, 0 errors |
| FSM SEE Fault Injection (EXT_15) | PASS |
| CDC Analysis | 4 CDC-3 synchronizer paths |

### Post-Implementation Results

Target device: Xilinx Artix-7 xc7a100tcsg324-1.

| Parameter | Result |
| :--- | :--- |
| System clock | 100 MHz |
| LUTs | 111 |
| Flip-flops | 218 |
| DSP blocks | 1 |
| BRAM blocks | 0 |
| Worst Negative Slack (WNS) | +5.896 ns |
| Total Negative Slack (TNS) | 0 ns |
| Worst Hold Slack (WHS) | +0.128 ns |
| Total Hold Slack (THS) | 0 ns |
| Fully routed nets | 300/300 |
| Routing errors | 0 |

All constrained internal timing paths meet the
100 MHz clock requirement.

### Known Limitations

- **Pipeline latency:** RTL characterization showed
  correct operation at inter-packet gaps of 40 ns
  and above within the tested range. Gaps of 30 ns
  and below may produce stale addition results.
  The characterization does not establish a guaranteed
  minimum gap under all operating conditions.

- **Synchronizer MTBF:** Numerical MTBF estimation
  remains unresolved due to the lack of support for
  `report_synchronizer_mtbf` on Artix-7.

- **External interface timing:** Static timing analysis
  covers internal timing paths. External MISO output
  timing has not been constrained against a specific
  SPI master.

- **SEE verification:** Fault injection demonstrates
  recovery from one tested single-bit FSM fault.

- **Hardware validation:** Physical FPGA programming
  and laboratory measurements were not performed.

---
## Schematic

![General Schematic](docs/images/top_design.png)
Top-level schematic of the complete board-level functionality. It shows the full system composition, the main interconnected blocks, and how the individual modules interact with each other and with the surrounding hardware on the FPGA platform.

![Working Schematic](docs/images/aau_design.png)
Detailed implementation-oriented block diagram used during the design process. It specifies the ports, signal names, and interconnections of the developed subsystem and represents the actual working view of the project as a black-box interface description, without exposing the internal functional details of the individual blocks.

## RTL Design
The design follows a top-down architecture, separated into three main functional blocks:

1.  **SPI IF ([`spi_if.vhd`](./src/spi_if.vhd))**: Handles the physical SPI layer. Contains edge detectors for `CS_b` and `SCLK`, and shift registers for serial-to-parallel (MOSI) and parallel-to-serial (MISO) data conversion.
2.  **Packet Controller ([`pkt_ctrl.vhd`](./src/pkt_ctrl.vhd))**: Manages the communication protocol layer. Utilizes a Finite State Machine (FSM) to route incoming frames, track packet completeness, and manage the 1ms timeout timer.
3.  **Arithmetic Unit ([`arith_unit.vhd`](./src/arith_unit.vhd))**: The core processing unit. Contains input registers to store frame data, combination logic for addition and multiplication (with floor rounding and saturation), and output registers for the results.

![RTL Design](docs/images/rtl_design.png)
