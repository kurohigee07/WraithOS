<div align="center">

<img src=".github/wraithos-boot.png" alt="WraithOS boot banner" width="720">

**A Wasm appliance Linux. Single binary, dm-verity root integrity, encrypted data.**

<p>
  <code>Rust 1.85+</code> ·
  <code>Wasmtime 48</code> ·
  <code>WASI Preview 2</code> ·
  <code>AGPL-3.0-or-later</code>
</p>

<p>
  <a href="https://github.com/kurohigee07/WraithOS/releases/latest"><img alt="Latest release" src="https://img.shields.io/github/v/release/kurohigee07/WraithOS?label=release&style=flat-square&color=d7af5f"></a>
  <a href="https://github.com/kurohigee07/WraithOS/actions/workflows/rust.yml"><img alt="CI" src="https://img.shields.io/github/actions/workflow/status/kurohigee07/WraithOS/rust.yml?label=CI&style=flat-square"></a>
  <a href="LICENSE"><img alt="License" src="https://img.shields.io/badge/license-AGPL--3.0--or--later-d7af5f?style=flat-square"></a>
</p>

</div>

---

## What it is

A host binary that runs sandboxed WebAssembly plugins, packaged as a
Buildroot appliance image that boots in under 2 seconds. Two arches,
x86_64 (BIOS; Secure Boot optional at build time) and aarch64 (UEFI). A/B rootfs slots
via RAUC, encrypted `/data`, TPM-sealed keys, wizard-driven provisioning.

The runtime alone is a single ~26 MB static-musl binary. It runs the
same on a laptop and on the appliance.

## Why it's worth a look

- **The appliance is small.** 34 MB squashfs rootfs. 640 MB disk image
  includes two rootfs slots, a 256 MB LUKS partition, and the ESP. Most
  minimal Linux distros are 10× larger.
- **Boot chain is verified.** On x86 with Secure Boot enrolled, the
  firmware verifies GRUB, GRUB loads a signed kernel via the EFI stub,
  the kernel boots. Full chain, no Microsoft shim, two small local GRUB
  patches. Runtime rootfs integrity is covered by dm-verity (root hash
  in `grub.cfg` on the ESP, `dm-mod.create` cmdline); tamper of a
  rootfs block triggers `panic_on_corruption`. What is *not* covered —
  ESP tamper on BIOS-only images, `/data` integrity — is in
  [`docs/security.md`](docs/security.md).
- **TPM sealing is real.** The LUKS keyfile is sealed to PCRs 0-7 under
  a policy that includes the GRUB binary, `grub.cfg`, and Secure Boot
  state. Change any of those, the blob no longer unseals. The wizard
  auto-finalizes the plaintext keyfile when the TPM seal succeeded and
  `S30data` unlocked `/data` from the blob; manual `wraith-tpm-finalize`
  remains as the recovery path for TPM-absent deployments.
- **Runs the same code you test on your laptop.** `cargo run` in the
  repo gives you the same Axum + Wasmtime host that runs in the
  appliance, without Buildroot or QEMU.

## Quick start (local)

Run the host binary:

    git clone https://github.com/kurohigee07/WraithOS
    cd WraithOS
    cargo run --release -p orchestrator

Then in another shell:

    curl -s http://127.0.0.1:9090/healthz

    curl -X POST http://127.0.0.1:9090/modules \
         -H 'x-module-id: hello' \
         --data-binary @modules/default/sample.wasm

    curl -X POST http://127.0.0.1:9090/modules/hello/execute \
         -H 'content-type: application/json' \
         -d '{}'

Full API surface in [`docs/api.md`](docs/api.md). Guest contract, WIT
files, and capability model in [`docs/architecture.md`](docs/architecture.md).

## Build from source

Built with Buildroot 2024.02.9. External tree: `deploy/wraithos/`.

Prereqs: Buildroot 2024.02.9 source, host toolchain per Buildroot
manual (`debian:bookworm` works), ~20 GiB disk per arch.

Shortcut: `make build-x86` / `make build-arm` from the repo root (see
`Makefile`). It passes `BR2_EXTERNAL=` and handles `make -C buildroot`.

Manual path below. The defconfigs use `/path/to/wraithos-br2-ext/board/wraithos/`
(x86) / `/path/to/wraithos-aarch64-br2-ext/board/wraithos/` (aarch64)
as placeholders. Buildroot doesn't expand env vars in defconfigs, so
you apply the defconfig then `sed` the placeholder out of `.config`
before building.

    export WRAITH_REPO="$PWD"
    export BUILDROOT="/path/to/buildroot-2024.02.9"

**x86_64:**

    make -C "$BUILDROOT" O=out-x86 BR2_EXTERNAL="$WRAITH_REPO/deploy/wraithos" \
         wraithos_x86_64_defconfig
    sed -i -E "s|/path/to/wraithos-br2-ext/board/wraithos|$WRAITH_REPO/deploy/wraithos/x86_64|g" \
        "$BUILDROOT/out-x86/.config"
    make -C "$BUILDROOT" O=out-x86 -j"$(nproc)"
    # → $BUILDROOT/out-x86/images/wraithos.img

**aarch64:**

    make -C "$BUILDROOT" O=out-arm BR2_EXTERNAL="$WRAITH_REPO/deploy/wraithos" \
         wraithos_aarch64_defconfig
    sed -i -E "s|/path/to/wraithos-aarch64-br2-ext/board/wraithos|$WRAITH_REPO/deploy/wraithos/aarch64|g" \
        "$BUILDROOT/out-arm/.config"
    make -C "$BUILDROOT" O=out-arm -j"$(nproc)"
    # → $BUILDROOT/out-arm/images/wraithos-arm.img

Verify against the release SHA-256:

    sha256sum "$BUILDROOT/out-x86/images/wraithos.img"

Bit-identical reproducibility is not done yet (mtimes in squashfs,
`mksquashfs` thread scheduling). Tracked in [ROADMAP.md](ROADMAP.md)
under v0.54.

**Root password override** for production images:

    export WRAITH_ROOT_PASSWORD_HASH='$6$...'   # openssl passwd -6 -salt "$(openssl rand -base64 12)" 'pass'
    # then build as above; post-build.sh replaces root entry in /etc/shadow

Unset = default `wraithos-admin-change-me` ships with the login nag
at `/etc/profile.d/00-default-password-warning.sh`.

**The runtime wizard updates `/etc/shadow`.** At step1 the wizard
computes a crypt(3) SHA-512 hash of the admin password alongside the
Argon2 orchestrator hash, and at finish writes it into `/etc/shadow`.
`/etc/shadow` is a read-only squashfs file, so S30data bind-mounts
`/data/etc/shadow` (on LUKS ext4) over it after unlock; the wizard
write resolves through that mount. After the wizard the serial
console and SSH accept the password entered in the wizard, not the
build-time default. The pre-write value is backed up to
`/data/etc/shadow.bak`. See [wraithos.md](docs/wraithos.md) →
"Wizard boundaries".


## Quick start (appliance image)

The appliance is not a cloud image. It's a disk image that boots to a
wizard on serial console, then provisions itself from there.

    curl -LO https://github.com/kurohigee07/WraithOS/releases/download/v0.53.6/wraithos-x86_64-v0.53.6.img

    qemu-system-x86_64 -machine pc -cpu max -m 1024 -smp 2 \
    -drive file=wraithos-x86_64-v0.53.6.img,format=raw,if=virtio,cache=writethrough \
    -netdev user,id=net0,hostfwd=tcp::2222-:22 \
    -device virtio-net-pci,netdev=net0,romfile= \
    -serial mon:stdio -no-reboot

> **Note:** `-no-reboot` will terminate QEMU if the guest reboots (e.g., after wizard completion). Simply run the command again to boot the new slot. To exit QEMU manually, press `Ctrl+A` then `X`.

On serial console, log in as `root` with `wraithos-admin-change-me`
(documented, intentional, rotate it) and follow the wizard at
`http://127.0.0.1:9090/wizard`. The wizard formats `/dev/vda4` with
LUKS2, seals the keyfile to TPM if present, and gates dropbear until
it completes.

`-cpu max` is required for QEMU. With `-cpu qemu64` (the default), the
guest kernel panics on init because BusyBox uses SSE that qemu64
doesn't expose. This is a QEMU gotcha, not an image bug.

## Architecture

The boot chain is firmware → GRUB (A/B) → signed kernel via EFI stub →
read-only squashfs rootfs → `wraith-init` (Axum + Wasmtime + SQLite +
RAUC healthcheck). `/dev/vda4` is LUKS2 with a TPM-sealed keyfile.

Longer writeup, boot contract details, and A/B rollback semantics in
[`docs/wraithos.md`](docs/wraithos.md).

## What you get

| | |
|---|---|
| **Runtime** | Axum + Wasmtime 48, component model, async host functions, WASI Preview 2 |
| **Sandbox** | Per-module memory limits, per-execution fuel budget, capability-gated HTTP / TCP / DB / log / event |
| **Host** | x86_64 (BIOS; Secure Boot opt-in via `WRAITH_SB_KEYS`), aarch64 (UEFI) |
| **Storage** | A/B rootfs via RAUC (health-gated rollback), LUKS2 `/data`, TPM 2.0 seal (PCR 0-7) |
| **Boot** | GRUB, EFI stub, signed kernel on x86 with Secure Boot, no Microsoft shim required |
| **Update** | Signed RAUC bundles, dm-verity transport, trial boot + `/readyz` health gate |

Every one of those has a paper trail. Security model, threat surface,
and known gaps in [`docs/security.md`](docs/security.md). Benchmarks in
[`docs/benchmarks.md`](docs/benchmarks.md) with raw `hey` output in
[`docs/evidence/`](docs/evidence/).

## Status

This is a working engineering project, not a claim of audited
production security. Releases are tagged, changes are documented,
gaps are called out. Recent audit response (11/14 findings fixed, 3
skipped with explicit rationale) is documented in
[`CHANGELOG.md`](CHANGELOG.md) under v0.52.0.

Before deploying to real hardware: read
[`docs/security.md`](docs/security.md), change the default root
password at build time, and understand that the current image is
BIOS-only (v0.50 is the last SB-enabled image; v0.51+ ship BIOS-only
pending the v0.53 per-device SB key rollout).

## Documentation

- [`docs/quickstart.md`](docs/quickstart.md) — 5-minute local + appliance tour
- [`docs/architecture.md`](docs/architecture.md) — guest contract, capability model, WIT
- [`docs/api.md`](docs/api.md) — HTTP API reference
- [`docs/configuration.md`](docs/configuration.md) — `orchestrator.toml`
- [`docs/operations.md`](docs/operations.md) — deploy, update, troubleshoot
- [`docs/security.md`](docs/security.md) — threat model, TPM, Secure Boot, gaps
- [`docs/wraithos.md`](docs/wraithos.md) — appliance internals (boot, RAUC, wizard)
- [`docs/testing.md`](docs/testing.md) — CI, local tests, verification checklist
- [`docs/source-map.md`](docs/source-map.md) — file-by-file map of the repo

## License

Licensed under the GNU Affero General Public License v3.0 or later
(AGPL-3.0-or-later). See [`LICENSE`](LICENSE).

Third-party components retain their own licenses.
