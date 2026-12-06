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

AI will be used as a code drafting tool, not as an author. Workflow:

1. **Specification.** Maintainer writes the spec for each module:
   inputs, outputs, invariants, failure modes, what it must not do.
2. **Draft.** AI drafts the implementation against that spec.
3. **Review.** Maintainer reads every line, asks "why this pattern,
   not X", and modifies where the draft diverges from the spec.
4. **Reference.** Maintainer writes a personal reference for each
   module — what it does, why each non-obvious decision was made,
   what breaks if each parameter changes. This reference is what the
   maintainer uses to answer reviewer questions.
5. **Verification.** Module is tested end-to-end before commit. Code
   the maintainer cannot defend is not committed.

AI is **not** used to author:
- Architecture decisions.
- Threat model and security rationale.
- Milestone scope or budget.

AI is used as a reviewer of the maintainer's own code (points out
issues; maintainer fixes).

## Progressive reduction

The maintainer's goal across the 9-month grant is to reduce AI
reliance as domain familiarity grows. By the end of M3, the
maintainer expects to be writing the majority of new code directly,
with AI limited to review and unfamiliar-API scaffolding.

## Policy reference

External contribution policy is in `CONTRIBUTING.md`. This file is
reviewed with each release. Aligned with the NLnet GenAI Policy 2.0.
