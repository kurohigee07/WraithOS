# AI usage disclosure

## Existing codebase (through v0.53.6)

Developed with AI assistance as a coding tool:

- Patch and code drafting against maintainer-written specifications
  (boot chain, RAUC flow, dm-verity formula, capability model).
- Debugging (error triage, hypothesis generation, shell command
  construction).
- Documentation drafting from maintainer-provided outlines and claims.
- English phrasing for non-native English writing.

Maintainer responsibilities:

- All architecture, threat model, and security rationale.
- All commits verified against a running QEMU ARM/x86 system before
  merge (boot, wizard, RAUC install cycle, dm-verity check).
- Design decisions on capability split (`http-get` vs `http-post`,
  `tcp-connect` default-deny), boot contract (`wraith-bootenv` atomic
  write), and update hook (`wraith-verity-rehash`) are maintainer-made.

## Milestone work (NLnet OIS grant, M1–M3)

For the milestone work (M1–M3), the code will be **authored directly by the maintainer**. AI will be strictly restricted to a **read-only reviewer** role, in compliance with the NLnet GenAI Policy 2.0.

The workflow per module:

1. **Reference.** The maintainer studies official upstream documentation (e.g., the `aya-rs` Book for eBPF, OVMF README for Secure Boot) and open-source examples. AI is not used to generate or summarize these references — the maintainer reads the source directly.
2. **Implementation.** The maintainer writes the code, adapting standard patterns from the official docs into the WraithOS codebase.
3. **Review.** The maintainer submits the written code to AI for a read-only review — checking for logic errors, memory safety, or edge cases. The AI does not produce replacement code; it points out issues, and the maintainer fixes them.
4. **Verification.** The maintainer tests the module end-to-end. Code that cannot be defended or verified is not committed.

AI is **not** used to author new code, architecture, threat model, or security rationale for the milestone deliverables.

This is a deliberate change from how the existing codebase (through v0.53.6) was developed, where AI was used as a code drafting tool. For M1–M3, that drafting role is removed.

## Policy reference

External contribution policy is in `CONTRIBUTING.md`. This file is
reviewed with each release. Aligned with the NLnet GenAI Policy 2.0.
