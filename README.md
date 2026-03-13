# Dual-Issue HammerBlade (CSE 549 / EE 545 Final Project)

![Dual-Issue Vanilla Core Architecture](Vanilla%20Core%20Large%20Dual%20Issue%20Arch.jpg)

Final project for **CSE 549 / EE 545: Parallel Computer Architecture**.

This project extends the HammerBlade vanilla core from a **single-issue in-order processor** into a **conservative asymmetric dual-issue core** that can issue **one integer-side instruction and one floating-point-side instruction in the same cycle**, when correctness permits. The goal is to improve throughput on mixed INT/FP workloads while keeping the design in-order and avoiding the complexity of a full out-of-order superscalar processor.

---

## Project motivation

The stock HammerBlade vanilla core is single-issue, so even when the dynamic instruction stream contains independent integer and floating-point work, only one instruction can execute per cycle. In many workloads, especially kernels that mix loop/address generation with floating-point arithmetic, there is often an opportunity to overlap:

- integer-side work such as address generation, loop updates, and memory operations
- floating-point work such as `FADD`, `FMUL`, or other FP compute instructions

Instead of building a general-purpose 2-wide superscalar core, we implemented a **restricted INT+FP dual-issue design**. This choice preserves the simplicity of the original in-order pipeline while still exposing useful instruction-level parallelism on the right workload mix.

---

## Design overview

Our modified core remains **in-order**, but it widens the front end and issue boundary so that one INT-side instruction and one FP-side instruction may proceed together.

At a high level:

1. The **iCache / front end** can fetch two consecutive instructions.
2. A front-end classification step identifies whether they form a candidate **heterogeneous INT+FP pair**.
3. Two decoders operate in parallel.
4. A central hazard gate, `can_dual_issue`, decides whether the pair may safely issue together.
5. The INT-side instruction proceeds through the existing integer pipeline, while the FP-side instruction proceeds through the floating-point pipeline.
6. The FP register file is extended with **dual writeback support** so that an FP load and an FP compute result may complete in the same cycle.

This makes the machine an **asymmetric dual-issue in-order processor**, not a fully symmetric 2-wide superscalar design.

---

## Main RTL changes

### 1. Front-end dual fetch and pairing
We modified the instruction fetch path so the front end can observe two consecutive instructions and generate a candidate dual-issue opportunity. Pairing is only attempted when:

- both instructions are in the same cache line
- the pair is heterogeneous (`INT + FP`)
- neither instruction is a disallowed control/complex operation
- the front end is not blocked by miss or flush behavior

This keeps the fetch-stage logic simple and conservative.

### 2. Dual decode and instruction routing
The core now includes two decode paths so that the fetched pair can be decoded in parallel. A swap/routing decision sends:

- the integer-side instruction to the main pipeline register (`id_r`)
- the floating-point-side instruction to the FP-side pipeline register (`fp_id_r`)

This decouples fetch order from execution-pipe assignment while preserving in-order behavior.

### 3. Issue-boundary hazard checking
The signal `can_dual_issue` acts as the main correctness gate. If any unsafe condition is detected, the machine falls back to single issue. This includes checks for:

- register dependencies
- structural conflicts
- scoreboard conflicts
- unsupported cross-domain reads
- control/complex instructions such as branches, AMO, CSR, LR/SC, fence, and barrier-like behavior

This conservative policy simplifies correctness and verification.

### 4. FP register-file dual writeback
A key architectural change is the addition of a **second FP register-file write port**.

This is needed because `FLW` behaves like an integer-side memory instruction for issue purposes, but it still writes the FP register file. Without a second write path, an `FLW` result and an FP compute result would collide in writeback. The dual-write solution makes useful pairs such as `FLW + FADD` practical.

### 5. Stall and forwarding extensions
We extended stall and bypass logic so both issued instructions see correct operands and so stale FP-side state does not create false hazards. This was essential for correct pipeline behavior under dual issue, especially in the presence of long-latency or scoreboard-controlled FP operations.

---

## Key design choice: why treat `FLW` as INT?

A central design choice in this project is that `FLW` is intentionally treated as an **INT-side instruction** for issue classification.

Why?

- it uses the integer register file for address generation
- it goes through the load/store path
- pairing it with FP compute creates useful overlap in mixed kernels

This improves pairing opportunities, but it also creates writeback complexity because `FLW` writes to the FP register file. That trade-off directly motivated the second FP RF write port.

---

## Repo contents

- **`icache.sv`**  
  Front-end dual fetch support. Produces two instruction outputs and pairing-valid behavior for the second instruction. Includes instruction classification logic (INT vs FP), with `FLW` intentionally treated as INT for pairing purposes.

- **`vanilla_core.sv`**  
  Main dual-issue core modifications. Includes:
  - dual decode support
  - `id_r` / `fp_id_r` routing
  - `can_dual_issue` hazard gating
  - updated stall / forwarding logic
  - FP register-file dual writeback support
  - integration with the original INT and FP execution structures

- **`Vanilla Core Large Dual Issue Arch.jpg`**  
  High-level architecture diagram of the modified dual-issue datapath and control flow.

Other modified files used during evaluation (for example, software-side benchmark changes such as loop unrolling or software pipelining in `vector_add`) were developed in the course environment and are not duplicated in this repo.

---

## High-level pipeline flow

The modified pipeline behavior can be summarized as follows:

1. **IF stage**  
   The iCache fetches two consecutive instructions and determines whether the pair is a candidate for heterogeneous dual issue.

2. **ID stage**  
   Both instructions are decoded in parallel. One is routed to the INT-side path and the other to the FP-side path.

3. **Issue boundary**  
   `can_dual_issue` performs final validation. If a structural, dependency, or control hazard is detected, the machine reverts to single issue.

4. **EXE stage**  
   The INT-side instruction uses the existing ALU / LSU / IDIV path, while the FP-side instruction uses the floating-point execution path.

5. **WB stage**  
   Integer results return to the INT RF. FP results, including `FLW`, return to the FP RF using dual writeback support when needed.

---

## Hazard policy summary

Dual issue is blocked whenever the pair would violate correctness or exceed supported hardware behavior. Important cases include:

- INT or FP register RAW/WAW conflicts
- FP scoreboard conflicts
- structural hazards such as shared or incompatible units
- unsupported cross-domain register-read patterns
- branches and jumps
- complex instructions such as AMO, LR/SC, CSR, fence, and barrier-related behavior

This is intentionally conservative: the design prefers falling back to single issue over taking an unsafe or difficult-to-verify pairing.

---

## Benchmark summary

We evaluated the modified core on a range of integer, floating-point, and mixed workloads.

### Representative results
- **Blackscholes**: +10.3%
- **Vector_add (warm cache)**: +4.25%
- **Barnes hut**: +3.0%
- **FFT 256 (warm cache)**: +2.25%
- **Jacobi (warm cache)**: +1.5%
- **AES / Smithwaterman / Memcpy**: ~0%

### Main takeaway
The design helps most when the workload contains a useful mix of:

- integer-side address / loop / load instructions
- floating-point arithmetic instructions
- enough independence to avoid issue-time hazards

In contrast, INT-dominated and strongly memory-bound programs show limited benefit, which is consistent with both the asymmetric nature of the design and Amdahl's law.

---

## Architectural insights

This project illustrates several important course-level ideas:

- **Asymmetric issue width matters**  
  A machine that can issue `1 INT + 1 FP` is fundamentally different from a symmetric 2-wide superscalar core.

- **Hardware width alone does not guarantee speedup**  
  If the instruction stream does not expose pairable work, dual issue provides little benefit.

- **Memory behavior remains a bottleneck**  
  Some cold-cache or memory-heavy configurations benefit much less than warm-cache runs.

- **Hardware-software co-design is important**  
  Software scheduling, loop unrolling, and instruction interleaving have a strong effect on how often the front end sees useful INT+FP pairs.

---

## Debugging lessons

A large part of the project was not just datapath extension, but control correctness.

Some of the key debugging themes included:

- avoiding false-positive stall conditions from stale FP-side state
- preventing deadlock-like behavior in special control cases
- excluding unsupported complex instructions from pairing
- cleaning up combinational control logic to avoid simulation pathologies

This reinforced an important lesson: adding dual issue to an in-order processor is as much a **control and hazard-management problem** as a datapath problem.

---

## Build and run

Assumes the course HammerBlade/replicant setup (e.g. on Kiska). From the appropriate machine directory:

```bash
make
# run hb_hammerbench as in the course; e.g. vector_add with warm-cache_yes / warm-cache_no
```

Cycle counts and comparison to single-issue are in the report we submitted; this repo is for the code and the figure.

---

## Course and project

**Course:** CSE 549 / EE 545 — Parallel Computer Architecture  
**Project:** Dual-issue in-order INT+FP for HammerBlade vanilla core (final project).
