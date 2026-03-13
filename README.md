# Dual-Issue HammerBlade (CSE 549 / EE 545 Final Project)

![Dual-Issue Vanilla Core Architecture](Vanilla%20Core%20Large%20Dual%20Issue%20Arch.jpg)

Final project for **CSE 549 / EE 545: Parallel Computer Architecture**. We modified the HammerBlade vanilla core so it can issue one integer and one floating-point instruction in the same cycle, and ran benchmarks to see where it actually helps.

---

## What we did

The stock vanilla core is single-issue: one instruction per cycle. For FP-heavy code (e.g. vector add, Blackscholes) there’s often an integer instruction (address, loop counter, load) and an FP instruction (add, mul) that don’t depend on each other, so we wanted to run both in the same cycle without going full out-of-order.

We kept the core in-order and added **dual-issue**: when the front-end has two instructions that are one INT and one FP, and there are no hazards between them, we issue both. INT uses the existing ALU/LSU and integer register file; FP uses the FP register file and FPU. Because those resources are mostly separate, we usually don’t need extra ports—except for one case: **FLW** (FP load) writes the FP register file but uses the load/store unit. So we had to give the FP register file a **second write port** so that FLW and an FP op (e.g. FADD) can both write back in the same cycle. That’s the main RTL change in the core.

We also changed the **icache** so it can hand out two instructions at once when they form a valid INT+FP pair (same line, no branch, one INT and one FP). Hazard checks live at the issue boundary (`can_dual_issue`): we block pairing on WAW/RAW/WAR, structural hazards (e.g. IMUL sharing FPU), and control/complex instructions (branch, AMO, CSR, etc.). Stalls and forwarding were extended so both pipes get the right operands when we dual-issue.

On benchmarks: Vector_add and Blackscholes get a few percent speedup; integer-heavy or memory-bound ones (AES, Smithwaterman, Memcpy) are basically unchanged, which matches the idea that you only speed up the part that has INT+FP pairing.

---

## Repo contents

- **`icache.sv`** — Dual fetch: two instruction outputs and a valid signal for the second. Classifies instructions as INT vs FP (FLW counts as INT so it can pair with FADD etc.). Pairing only when both are in the same cache line, no branch, and one INT + one FP.
- **`vanilla_core.sv`** — Two decode paths, `id_r` (INT) and `fp_id_r` (FP), one `can_dual_issue` that gates hazards. Dual-write-port FP register file (Port A + Port B for FLW + FPU in same cycle). Forwarding and stall logic updated for both pipes. FP RF read uses registered addresses (same idea as the original `regfile_synth`) to avoid timing issues.
- **`Vanilla Core Large Dual Issue Arch.jpg`** — Block diagram of the dual-issue pipeline (fetch, decode, INT/FP register files, bypass, ALU/LSU/FPU, writeback).

Other modified files (e.g. vector_add `kernel.cpp` with 4× unroll and software pipelining) live in the course environment; this repo only contains the RTL and the diagram as required.

---

## High-level architecture

Rough flow:

1. **Fetch** — iCache can deliver two instructions when they form a valid INT+FP pair.
2. **Decode** — Two decoders; a swap signal sends the right instruction to the INT pipe and the FP pipe.
3. **Hazard check** — `can_dual_issue` is false if there’s any data/structural/control hazard between the pair.
4. **Execute** — INT pipe: ALU, LSU, IDIV; FP pipe: FPU (multiply/add/round), FDIV/FSQRT. Bypass muxes feed both pipes.
5. **Writeback** — INT results → integer RF; FP results (including FLW) → FP RF via Port A or Port B so FLW and FPU can write in the same cycle.

The diagram in `Vanilla Core Large Dual Issue Arch.jpg` shows this in more detail (iCache, pairing, INT/FP RFs, bypass, execution units, writeback).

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
