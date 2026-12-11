# Security model and known limitations

> **Status: not independently audited.** No third-party security audit
> or penetration test has been performed on WraithOS. Every claim in
> this document reflects what the current code does under the
> maintainer's own testing (QEMU + automated tests; see
> [`testing.md`](testing.md) for the current verification matrix).
> Treat this as the maintainer's honest map of the code's
> capabilities and limitations, not as a third-party endorsement.
>
> **Found a vulnerability?** See [Vulnerability disclosure](#vulnerability-disclosure)
> at the end of this page.

> AI-assistance note: prose in this file was drafted with AI
> assistance from maintainer-provided claims and reviewed against
> the running system before commit. Design and threat-model
> decisions are the maintainer's. See [`AI-DISCLOSURE.md`](../AI-DISCLOSURE.md).

**Audience:** anyone considering a non-loopback bind, shared deployment, uploaded source, or customer-facing plugin service.

Wraith has useful defensive mechanisms, but the current implementation is best understood as a **single-operator runtime with namespace/resource tenancy**, not an independently audited hostile multi-tenant platform. This page describes what the code does and does not guarantee.

## Contents

1. [Trust boundaries](#trust-boundaries)
2. [Recommended local posture](#recommended-local-posture)
3. [Authentication is not tenant isolation](#authentication-is-not-tenant-isolation)
4. [Capabilities are authorization data](#capabilities-are-authorization-data)
5. [Execution resource limits](#execution-resource-limits)
6. [Signatures](#signatures)
7. [Source-build sandbox](#source-build-sandbox)
8. [Dashboard and wizard](#dashboard-and-wizard)
9. [Appliance credential and boot material](#appliance-credential-and-boot-material)
10. [WraithOS update and encryption caveats](#wraithos-update-and-encryption-caveats)
11. [Data handling and persistence](#data-handling-and-persistence)
12. [SSH authentication](#ssh-authentication)
13. [Threat model — physical access](#threat-model--physical-access)
14. [Boot chain integrity](#boot-chain-integrity)
15. [eBPF](#ebpf)
16. [Update verification and rollback](#update-verification-and-rollback)
17. [Deployment decision guide](#deployment-decision-guide)
18. [Priority hardening backlog](#priority-hardening-backlog)
19. [Default credentials](#default-credentials)
20. [Vulnerability disclosure](#vulnerability-disclosure)
21. [In-place update hook (v0.53.1)](#in-place-update-hook-v0531)

## Trust boundaries

| Boundary | Implemented control | What it does not establish |
|---|---|---|
| Guest → host | Component model, explicit WIT imports, capability checks, Store memory limit, epoch deadline | A secure boundary for every WASI/host resource or a total process RSS/CPU budget |
| Caller → API | Optional Bearer middleware, per-tenant token verification | Roles, tenant-wide isolation of admin endpoints, or safe tokenless tenants |
| Tenant → tenant | `(tenant,id)` registry keys, directories, optional resource caps | Separate process/kernel/filesystem/event/audit isolation |
| Source → compiler | Opt-in route, Bubblewrap namespaces, read-only toolchain, timeout, one-build semaphore | Audited arbitrary-source execution or complete archive/resource sandboxing |
| Artifact → runtime | Optional raw Ed25519 verification | Complete signature persistence across every ingestion path |
| OS update → boot | Read-only rootfs; ARM trial/commit/watchdog scripts | Verified boot, signed rootfs updates, or transactional power-loss safety |

## Recommended local posture

1. Keep `metrics_bind="127.0.0.1:9090"`.
2. Leave `enable_build=false` and `enable_build_network=false`.
3. Upload only components you built or trust.
4. Use explicit outbound host/port permissions; avoid `*` outside a demo.
5. Keep token plaintext, signing private keys, and appliance password material out of Git.
6. Use an OS service account and resource limits appropriate to the host.
7. Before remote access, place the service behind a correctly configured TLS proxy and firewall, and resolve the authorization limitations below.

Binding to `0.0.0.0` is not a secure “publish” switch. The same listener carries module administration, metrics, audit, debug state, WebSocket, and wizard routes.

## Authentication is not tenant isolation

With `require_auth=false`, a tenant without a token passes handler verification without credentials. This is intentional development behavior.

With `require_auth=true`:

1. Middleware checks the default tenant's token for every route except exact `/healthz` and `/readyz`.
2. A named-tenant handler checks that tenant's token again.
3. If the named tenant has no token, its handler allows the request after default-token middleware.
4. If it has a different token, the request cannot supply two different Bearer values in the current design.

Therefore the default token effectively grants access to tokenless named tenants and global operator endpoints. This may suit one administrator; it is not a customer-safe permission model.

Global `/audit/logs`, `/debug/state`, `/metrics`, UI fragments, wizard routes, and `/ws/events` are not tenant-filtered. The module list route is tenant-specific, but that alone does not create an information-security boundary.

**Operational implication:** do not give mutually untrusting customers access to the same instance under the assumption that tenant tokens isolate all data and resources.

## Capabilities are authorization data

The global `[[capabilities]]` list is a fallback. An uploader can provide `X-Module-Capabilities` to replace it, including broader permissions. The code does not intersect the requested set with a global maximum.

Anyone allowed to upload effectively participates in granting host permissions. Keep upload access operator-only until a separate policy-authorization layer exists.

An empty capability sidecar/manifest falls back to global permissions on reload. `[]` is not a durable deny-all by itself. One nuance since v0.53.6: a runtime `tcp-connect` capability with an empty `allowed_hosts` now rejects every connection, so inheriting a global capability with no explicit hosts is not the same as inheriting broad access. The general rule stands — a network-free guest plus controlled deployment is safer than relying on an empty manifest for isolation.

### HTTP-specific risks

The HTTP check is hostname-based. It does not restrict schemes to HTTPS, block private/link-local IP ranges, or pin DNS answers. The response body is capped at `MAX_HTTP_BODY_BYTES = 16 MiB` (see "Resource limits" below), but that bound applies only to `http::get` and `http::post` — other egress paths remain open and there is no egress policy. `http::get` and `http::post` are separate capabilities (`http-get` and `http-post`) so a guest that only needs to read cannot POST. Redirects are disabled, which removes one bypass class but not DNS rebinding or an allowlisted host that serves internal content.

Use network egress controls for SSRF defense. Treat `allowed_hosts=["*"]` as broad outbound GET authority.

### TCP-specific risks

`tcp-connect` takes both `allowed_ports` and `allowed_hosts` as of
v0.53.6. Hosts are **default-deny**: an empty `allowed_hosts` rejects
every connection even when the port matches, closing the previous gap
where a module with only ports set could reach arbitrary hosts
(`169.254.169.254` metadata, RFC1918 ranges, arbitrary external IPs).

What the check still does not cover:

- It is hostname-based, not IP-based. DNS rebinding to a disallowed
  IP behind an allowed name is not blocked.
- Raw TCP has no redirect layer, so redirect-based bypasses do not
  apply; but hostname-only checks inherit the usual DNS resolution
  caveats.
- Socket ownership uses module ID rather than tenant-qualified
  identity, and handles can outlive a Store unless closed.
- Same-ID modules across tenants are not strongly separated at this
  registry layer.

### Unused capability surfaces

`db-query` has a shared enum/checker but no WIT database import. `log` controls Rhai logging, not a guest logging import. Their presence in a manifest should not be mistaken for implemented guest functionality.

## Execution resource limits

Wasm execution is bounded by three independent mechanisms:

1. **Epoch deadline** (`EPOCH_DEADLINE_TICKS = 600` at 100 ms per
   tick = 60 s wall clock). Enforced by a background ticker that
   bumps the Wasmtime epoch; a guest that overruns traps cleanly.
2. **Fuel budget** (`MAX_FUEL_PER_EXECUTION = 100_000_000`
   instructions, `config.consume_fuel(true)`). Enforced per
   execution; a fresh `Store` is created for each `execute` call so
   the budget is not shared. Empirical consumption on
   `modules/default/*.wasm` (2026-11-14): `empty` ~1.2K,
   `adversarial` ~2.7K, `sample` ~20K, `json_heavy` ~34K,
   `cpu_heavy` ~1.59M. 100M is ~63x over the heaviest legit module
   and bounds worst-case CPU to a few hundred milliseconds. Fuel
   exhaustion surfaces as
   `guest exceeded fuel budget of N instructions`.
3. **Memory limit** (per-module `max_memory_mb`, capped at the
   global `wasm_memory_limit_mb`). `StoreLimitsBuilder` rejects
   allocation past the limit.

Rhai scripts (the other embedded runtime) are bounded by H2
(v0.53.x): every Engine — compile-time and per-dispatch — applies
`max_operations = 10M`, `max_string_size = 1 MiB`,
`max_array_size = 100k`, `max_map_size = 10k`, `max_expr_depth = 64`,
`max_function_expr_depth = 32`. A `while true {}` or `s += "x"`
loop now traps within ~500 ms instead of wedging the worker thread
indefinitely. All limits are configurable under `[script]` in
`orchestrator.toml`; the sandbox rationale and worst-case timings
live in "Rhai script sandbox (H2)" below.

The HTTP capability (`http::get`) caps the response body at
`MAX_HTTP_BODY_BYTES = 16 MiB`, enforced both on `Content-Length`
(fast path) and on the streaming read (`bytes_stream()` cumulative
total, decompressed). See `wasm/host_impls.rs` and
`CHANGELOG.md` for the M2 entry.


Implemented:

- Global semaphore: default 2 concurrent executions.
- Optional tenant/module concurrency semaphores.
- Optional tenant/module token buckets.
- Default 256 MiB Wasm linear-memory ceiling per Store.
- Approximate 60-second epoch deadline.
- Default 256 global TCP handles.
- Fixed 60-second HTTP timeout and 30-second outbound HTTP timeout.

Not equivalent to a complete container sandbox:

- Linear-memory limits do not bound all host/JIT/DB/network allocations.
- Epoch time is not per-module CPU accounting and cannot be configured per manifest in this checkout.
- TCP read/connect behavior lacks a dedicated configurable operation timeout.
- Rhai scripts are operation/memory/depth-bounded (H2, v0.53.x); see "Rhai script sandbox (H2)" above.
- Shared process failure can affect all tenants; release builds use `panic="abort"`.
- SQLite/event/dashboard work shares the same service resources.

Use host-level cgroups/systemd limits and load tests for deployment capacity. Do not infer safe tenant density from an empty-guest microbenchmark.

## Signatures

Two different signing systems exist:

1. **Wasm module signatures:** raw Ed25519, 64-byte signature, 32-byte hex public key.
2. **Release signatures:** GPG signature over SHA256SUMS and detached tarball signatures.

They are not interchangeable.

When `trusted_signer_keys` is nonempty, disk loading requires a valid `.wasm.sig`; raw upload requires `X-Module-Signature`. However:

- Raw upload does not write the supplied signature to a sibling file.
- Source build does not enforce the signature header or produce a signature sibling.
- Delete does not reliably remove signature/capability siblings.
- Trusted-key hex is decoded during verification, not prevalidated as a complete startup policy. An invalid hex entry returns an error and stops that verification attempt; wrong-length or invalid key bytes are skipped with warnings.

A module accepted over HTTP may therefore disappear after restart when signature enforcement is active. Prefer an offline build/sign/deploy workflow that atomically stages the component and raw signature, then verifies startup loading. Do not claim end-to-end signed ingestion until these paths are fixed and tested.

The repository contains a release **public** key. It does not establish that every binary in the tree was signed by that key. Verify the actual release manifest and out-of-band fingerprint.

## Source-build sandbox

The current code is substantially more defensive than the old TODO description: builds are disabled by default and Cargo runs through Bubblewrap when enabled. System/toolchain paths are read-only; home/tmp are tmpfs; namespaces are unshared; network is off unless explicitly enabled; one global build slot is allowed.

Remaining concerns include:

- Tar extraction occurs outside the Bubblewrap Cargo invocation and
  relies on the external tar implementation's path/link behavior.
  Confirmed by the 2026-11-14 audit: `extract_tar` calls
  `Command::new("tar")` before any bwrap invocation, with no
  entry filtering (no rejection of `..`, absolute paths, or
  symlink entries). On WraithOS the target `tar` is BusyBox
  (`/bin/tar -> busybox`), which is not guaranteed to sanitize
  `..` in the same way GNU tar does. Exposure was gated by
  `enable_build = false` (build API only mounted when explicitly
  enabled) and by `require_auth` (off by default). **Fixed in
  commit `6801d49`:** the external tar invocation was replaced
  with the `tar` crate. Every entry is filtered before any
  filesystem write: `..` components, absolute paths, and Windows
  prefixes are rejected, and only regular files and directories
  are extracted (symlinks, hardlinks, device nodes, fifos are
  rejected). Three tests cover the accept path, the
  parent-traversal path, and the symlink path. The build API is
  still off by default; the filter narrows the blast radius if an
  operator enables it.
- Archive expansion and compiler memory/CPU/disk consumption need stronger explicit budgets.
- Network-enabled builds can execute build scripts/proc macros with outbound access.
- A read-only offline cache must be prepared correctly; dependency resolution is not magically available offline.
- The 60-second HTTP timeout differs from the 300-second compiler timeout.
- Build artifact signing/capability persistence is incomplete.

Keep this route restricted to trusted operators. “Sandboxed” does not mean “safe to accept arbitrary public source without further review.”

## Dashboard and wizard

The dashboard serves HTMX locally and escapes server-generated HTML table fields. However, its WebSocket message handler inserts event kind/source/payload into `innerHTML` without equivalent escaping. Event payloads can originate from permitted plugins. Treat the dashboard as an operator surface and do not assume all event content is safe HTML.

The UI hard-codes `ws://` and does not attach Bearer tokens to fetch/HTMX requests. HTTPS and authenticated deployments require UI changes or a carefully designed proxy session-auth layer. There is no built-in CSRF token/CORS hardening profile; browser exposure deserves a separate review.

The wizard applies the admin password to OS login (`/etc/shadow` via the S30data bind mount) and persists an Argon2 hash, hostname, and network TOML under `/data`. What the wizard still does **not** apply automatically: orchestrator Bearer-token rotation, network activation from the wizard-written TOML (S41network picks up the interface but does not read `network.toml`), and an automatic reboot (`reboot_required:true` is returned, the operator runs the reboot). The HTML does not expose the optional encryption-password field even though the backend accepts it — callers must use the JSON API directly. Completing the web form secures console login; it does not rotate runtime API tokens.

## Appliance credential and boot material

Both `deploy/wraithos/{aarch64,x86_64}/rootfs_overlay/etc/shadow` ship a baked SHA512-crypt hash of the documented default root password (`wraithos-admin-change-me`; see `README.md`). The hash is intentional: it is the only way to log in over serial console on a fresh image, and the wizard force-changes the password on first boot. These files are not tracked secrets and are not removed or rotated — changing the default would lock out first-boot serial access. See "Default credentials" below for the full model.

The ARM shell profile disables history/core dumps and fixes PATH, but these are usability/hardening settings, not a substitute for authenticated console access. `root` is the configured shell account. Read-only rootfs does not mean verified boot or encrypted persistent data.

## WraithOS update and encryption caveats

- Both arches use RAUC A/B trial boot since v0.48.0 (`system.conf` in
  each rootfs declares `bootloader=grub`, `grubenv=/boot/grub/grubenv`,
  and both slots via `[slot.rootfs.0/1]`). The pre-v0.48
  `boot_b`-marker mechanism on x86 is gone; failed-boot counter and
  rollback now come from the GRUB trial counter plus the healthcheck
  described in "Update verification and rollback".
- **In-place update guard (v0.53.1, commit `9e11fc9`).** The v0.53.0
  dm-verity root hash + salt are baked into `grub.cfg` at image build
  time. Neither `wraith-update` (dd path) nor `rauc install` rewrites
  that block, so any in-place update to a v0.53.0+ image would
  produce a rootfs that mismatches the baked hash and panics at boot.
  `wraith-update` and `wraith-install-bundle` now refuse on a
  dm-verity boot (`grep dm-mod.create= /proc/cmdline`) and print a
  clear message to flash a full image over USB. The dm-verity
  recompute hook (`wraith-verity-rehash` + `post-install` handler) is
  shipped in v0.53.1 and re-enables the RAUC in-place path; the guard
  is the fallback for operators who have not updated their
  `wraith-install-bundle` yet.
- Updater writes only the inactive SquashFS slot; it does not replace
  the ESP's kernels (`Image-a`/`Image-b` on aarch64, `bzImage` on
  x86_64). Kernel updates require a separate coordinated procedure.
- GRUB environment rewriting is atomic-rename (v0.53.1, commit
  `674b848`): the tmp file lives on the same filesystem as `grubenv`
  (`/boot/grub/.grubenv.tmp`) and the final step is `mv`, so a power
  loss mid-write leaves either the old env or the new env, never a
  partial block. Prior releases used `cat > grubenv`
  (truncate-then-write) which was not power-loss safe.
- Watchdog health proof is stronger than "process exists", but its
  logic and grace behavior need hardware/failure-injection
  validation (planned for v0.54).
- LUKS setup targets hard-coded `/dev/vda4` and formats it. A wrong
  device/layout or populated partition can cause irreversible data
  loss.

See [WraithOS](wraithos.md) for exact architecture differences and recovery procedures.

## Data handling and persistence

SQLite stores execution status/errors, not a designed durable queue of guest payloads. Error strings can still contain sensitive guest/host details. Restrict audit/debug/log access and define retention; the application does not automatically prune audit rows.

The event bus is global, in-memory, and lossy. WebSocket clients see events across tenants. Do not publish secrets in event payloads on a shared instance.

Individual disk writes use fsync/rename, but module + sidecars + registry are not one transaction. Backups use SQLite `.backup` when the sqlite3 CLI is installed; the fallback file copy is explicitly not transactionally consistent.

## SSH authentication

Dropbear runs on port 22 inside the guest. It is a backup entry point
behind the serial console, not the primary interface.

- **Password auth (default).** Enabled until the wizard receives a
  public key. Same credential as the serial console. Suitable for
  development and for recovery when the operator has not yet enrolled
  a key.
- **Pubkey-only auth.** When the wizard step 1 `ssh_pubkey` field is
  non-empty, `finish_handler` writes `/etc/wraith/authorized_keys`
  (persisted on the LUKS volume) and a marker file
  `/etc/wraith/ssh-pubkey-only`. On the next boot `S50dropbear`
  stages the key into `/root/.ssh/authorized_keys` (tmpfs) and
  starts dropbear with `-s`, disabling password auth for SSH.
- **Serial console password never changes.** The Linux root password
  in `/etc/shadow` is independent of dropbear. A lost SSH key can be
  recovered by logging in on the serial tty and clearing
  `/etc/wraith/ssh-pubkey-only` (or by re-running the wizard from a
  fresh image). There is no SSH-only lockout.
- **Pre-wizard gate (v0.51+).** `S50dropbear` refuses to start
  until `/var/lib/orchestrator/wizard.complete` exists. This closes
  the pre-wizard window during which the documented default root
  password was reachable on port 22 before the operator had
  provisioned anything. The gate is lifted by `finish_handler`
  (wizard.rs) restarting `S50dropbear` at the end of the same
  wizard run; no reboot required. Serial console remains
  password-authenticated with the same default throughout - it is
  the primary provisioning interface and the documented recovery
  path. Pre-v0.51 images do not have this gate; see CHANGELOG
  v0.51.0 for the rationale and the attack window.

Known gaps:

- Host keys are ephemeral. Every reboot produces a new SSH host key;
  clients will see a `known_hosts` mismatch. This is a deliberate
  trade-off — `/data` is LUKS-encrypted and `/etc` is a read-only
  squashfs, so there is nowhere persistent to store the host key
  that survives a factory reset without adding a second secret.
- SSH bind address is `0.0.0.0:22`. There is no built-in firewall
  rule restricting SSH to a management network; the operator is
  expected to configure `iptables` or the upstream hypervisor.

## Threat model — physical access

Through v0.52.x, the LUKS keyfile for `/data` lived at
`/boot/luks.key` on the unencrypted ESP so the device could
auto-unlock on boot. v0.53.x (H3) auto-finalizes the plaintext
keyfile after the TPM seal is verified live, so on TPM-equipped
devices `/boot/luks.key` is removed and the sealed blob is the only
path. On devices without a TPM — or where the TPM seal failed and
boot falls back to plaintext — the keyfile remains on the ESP and an
attacker with physical access to the disk can extract it and decrypt
`/data` offline. This is a real limitation, not a theoretical one.

### TPM 2.0 sealing (shipped in v0.49.0)

The wizard seals `/boot/luks.key` to a TPM 2.0 device under a PCR
policy (`sha256:0,1,2,3,4,5,6,7`) whenever one is present. The sealed
blob is written to `/boot/luks.sealed.{pub,priv}` next to (not
replacing) the plaintext keyfile. On every boot `/etc/init.d/S30data`
attempts TPM unseal first; only if it fails does it fall back to the
plaintext keyfile.

PCR selection by architecture:

- **ARM aarch64.** PCR 0-7 (edk2 firmware code/config, GRUB EFI
  binary, grub.cfg, Secure Boot state). Verified stable across cold
  boots on QEMU `QEMU_EFI.fd`. Protects against disk theft to a
  different TPM and against tampering with the GRUB binary/config.
  Does **not** cover U-Boot FIT measured boot (no U-Boot on this
  image); tracked as v0.50 roadmap.
- **x86_64.** Same PCR set; verified stable on BIOS GRUB with
  SeaBIOS 1.16.3 and `-cpu max`.

Kernel support: `CONFIG_TCG_TPM=y` + `CONFIG_TCG_TIS=y` builtin on
both arches (ARM additionally `CONFIG_TCG_TIS_SPI=y`). The kernel
resource manager `/dev/tpmrm0` is the TCTI endpoint
(`device:/dev/tpmrm0`); `tpm2-abrmd` is not shipped.

**Keyfile finalize policy (v0.49 → v0.53.x).** v0.49 shipped
"sealed + plaintext coexist": the plaintext `/boot/luks.key` was
never auto-removed, and an operator had to run
`wraith-tpm-finalize` manually. H3 (v0.53.x) closes the plaintext
window: the wizard now finalizes automatically when (a) the TPM
seal succeeded and (b) S30data restart unlocked `/data` from the
TPM blob. `wraith-tpm-finalize` re-unseals before removing the
plaintext, so any transient TPM failure leaves the plaintext in
place and boot falls back normally — no new brick path. Manual
`wraith-tpm-finalize` remains idempotent and is still the recovery
tool for TPM-absent deployments. See "LUKS keyfile auto-finalize
(H3)" below.

**Recovery procedures.** See `docs/wraithos.md` → "TPM 2.0 sealing"
for the operator-facing runbook (how to re-seal after a PCR change,
how to recover when the TPM has been cleared externally, how to
revert to plaintext-only mode). The kernel/initramfs update procedure
requires `wraith-tpm-prepare-update` **before** `rauc install` while
plaintext has been finalized away.

Mitigations still planned for v0.5x:
- **Network-bound disk encryption.** Clevis/Tang with a Tang server
  on a trusted network, optionally bound to a second factor. Requires
  a Tang endpoint and a recovery keyfile printed at setup time. This
  is the recommended path when the device is reachable over a
  management network.
- **Recovery key.** Regardless of sealing method, print a recovery
  keyfile once at wizard completion for offline backup. Current
  release has no recovery path beyond `POST /wizard/reset-luks`
  (which destroys the volume).

## Boot chain integrity

Boot-chain verification is **partial**. What is verified depends on
the architecture and the boot path:

- **UEFI Secure Boot (x86_64, v0.50.0).** Shipped. See "UEFI Secure
  Boot" below for what firmware verifies and what the chain still
  does not cover.
- **BIOS-only paths (x86_64 v0.51+) and aarch64.** Boot chain is not
  verified cryptographically. GRUB, the kernel, and the initramfs
  are unsigned from firmware's point of view. An attacker with
  physical access can substitute any of them and firmware will load
  it. On devices that still fall back to a plaintext LUKS keyfile
  (see "Threat model — physical access" above) this invalidates the
  LUKS protection: a modified initramfs can log the keyfile at boot.
  On devices with runtime dm-verity active, tampering with the
  rootfs slot is detected at boot; tampering with the kernel or
  GRUB on the ESP is not.
- **No ARM Verified Boot.** The aarch64 image uses the same unsigned
  GRUB + kernel chain. There is no U-Boot FIT signing.
- **dm-verity, two layers as of v0.53.0.**
  - **Transport** integrity: the `format=verity` RAUC bundle
    verifies the rootfs squashfs against a signed root hash during
    `rauc install` (bundle → slot).
  - **Runtime** integrity: the rootfs slot is mounted through a
    kernel `dm-verity` table (`dm-mod.create=` on the cmdline). The
    Merkle tree is baked into the same slot at build time and the
    root hash + salt live in `grub.cfg` on the ESP. A modified
    rootfs block triggers `panic_on_corruption`. On BIOS-only
    images the trust anchor for that hash is trusted-by-origin,
    not firmware-verified; on x86_64 UEFI Secure Boot the chain
    above makes the hash firmware-verified.

Mitigations still planned for v0.5x:

- Per-device Secure Boot keys (PK, KEK, db). v0.50.0 shipped a
  single custom PK; v0.54 targets per-device enrollment at first
  deployment. Requires build-time key management and either a cloud
  KMS or a hardware token for the private keys.
- ARM Verified Boot with U-Boot FIT signing. Requires replacing the
  current EFI-GRUB path on aarch64 with a U-Boot verified-boot
  chain.
- IMA appraisal for runtime file integrity inside the rootfs. Not
  shipped; deferred from v0.50.

### UEFI Secure Boot (shipped in v0.50.0, x86_64 only)

**What is verified at boot:**

1. **Firmware verifies GRUB EFI binary.** The board is provisioned with
   device-specific Secure Boot keys (PK, KEK, db) generated by
   `deploy/wraithos/uefi/gen-sb-keys.sh`. Microsoft's default keys are
   explicitly excluded (`--no-microsoft`). `grubx64.efi` is signed with
   the db key at build time (`sbsign`) and verified by OVMF at
   `LoadImage`.
2. **Firmware verifies the Linux kernel.** GRUB passes the signed
   `bzImage` to the firmware `LoadImage` protocol via the EFI stub
   loader. OVMF verifies the kernel PE signature against db before
   handover.
3. **Kernel confirms Secure Boot state** (`dmesg | grep -i "Secure
   boot enabled"`); `/proc/cmdline` retains the build-time `rootwait`
   argument.

**GRUB patch context.** Upstream GRUB 2.12 refuses to load kernel
modules when Secure Boot is active unless Microsoft's shim
(`shim_lock` protocol) is present, even for the kernel itself, which
this image does not ship (Microsoft signing process is weeks-long and
per-release). Two small local source patches bypass the shim-lock
requirement and use the EFI stub loader directly:

- `grub-core/loader/efi/linux.c`: `if (grub_is_shim_lock_enabled())`
  forced to `if (0)` so GRUB does not fall back to the legacy loader.
- `grub-core/kern/efi/sb.c`: `shim_lock_verifier_write` returns
  `GRUB_ERR_NONE` when the shim protocol is absent, so `grub_file_open`
  does not reject the (already firmware-verified) kernel.

Both patches live in `deploy/wraithos/grub-patches/` and are applied
at GRUB build time. They do not weaken the firmware's verification of
`grubx64.efi` or of `bzImage`; they only remove the shim requirement
so the EFI stub loader can run.

**What is NOT verified at boot (honest gaps):**

- **Rootfs tamper is now detected at boot (v0.53, x86_64 + aarch64).**
  `/dev/vda2` and `/dev/vda3` are mounted through a dm-verity mapping
  whose Merkle hash tree is stored inline in the same partition. Any
  modified block halts the boot with a kernel panic; `panic=5` in the
  cmdline reboots after 5 seconds. Trust anchor for the hash tree is
  `grub.cfg` on the ESP: on the v0.50 Secure Boot image that chain is
  firmware-verified; on v0.51+ BIOS-only images it is
  trusted-by-origin, so an attacker who can write the ESP can also
  write the hash. The BIOS-only ESP gap is tracked as v0.53.1 (signed
  cmdline / signed GRUB config).
- **IMA appraisal.** Not enabled. File-level integrity inside the
  rootfs is not verified at runtime. Deferred to v0.54.
- **Hardware validation.** All testing is QEMU OVMF + KVM (and QEMU
  TCG for aarch64). Physical board firmware quirks (variable store
  size, TPM interaction, measured-boot events) are not exercised.
  Status: "QEMU-verified; hardware validation pending v0.54" — this
  is the largest credibility gap on the project and is budgeted in
  the NLnet application.

**v0.50.0 test matrix (QEMU OVMF, KVM):**

| Test  | Scenario                                        | Result |
|-------|-------------------------------------------------|--------|
| T-SB0 | BIOS path, unsigned image                       | boots, healthz OK, no SB |
| T-SB1 | SB on, custom PK, signed image                  | boots to login, `Secure boot enabled` |
| T-SB2 | SB off, unsigned image                          | boots |
| T-SB3 | stock OVMF (MS PK), SB on, signed image         | firmware refuses (`Access Denied`) |
| T-SB4a| custom PK, tampered unsigned GRUB               | firmware refuses (`Access Denied`) |
| T-SB4b| custom PK, signed GRUB                          | boots to GRUB |

**Build-time key requirement.** `WRAITH_SB_KEYS` must point at a key
directory generated by `gen-sb-keys.sh`. Without it, `post-image.sh`
builds the legacy BIOS-only image and prints a loud warning. Production
releases must set the variable. The key directory is never committed.
Keys are device-specific: losing the db private key prevents future
signed updates; leaking it lets an attacker sign images that pass
Secure Boot.

**Deferred to v0.54:** physical hardware validation, IMA appraisal
policy, per-device Secure Boot keys (v0.50.0 shipped a single custom
PK; per-device enrollment targets v0.54), Secure Boot on aarch64
(requires ARM SBBR / U-Boot FIT measured boot which the current
EFI-GRUB aarch64 image does not provide).

### Build-process post-mortem (v0.50.0 Secure Boot key loss)

v0.50.0 shipped correctly signed images. The signing key material
that produced them was lost in a build-process incident after the
image was built. This section documents what happened, why the
release remains valid despite it, and what changed as a result.

**Timeline.**

1. `deploy/wraithos/uefi/gen-sb-keys.sh` was executed with its
   default output directory. At the time the default was
   `/tmp/sb-keys`.
2. The script contained an inverted safety check: it printed a
   warning when the output path was persistent (`$HOME/sb-keys`)
   and silently accepted the volatile path (`/tmp/sb-keys`). The
   intended behaviour was the opposite. The bug meant the operator
   was not alerted that the keys were about to be written to a
   directory that `/tmp` cleanup on most hosts (including the
   build VPS) removes.
3. The image was built and signed. `sbverify --cert db.crt`
   returned `Signature verification OK` for both `bzImage` and
   `grubx64.efi` in the resulting ESP. PE signatures are
   self-contained; they do not depend on the private key remaining
   available after signing.
4. `/tmp` was wiped (either by a reboot or by cleanup). `db.key`,
   `PK.key`, and `KEK.key` were lost. `db.crt` (public) survived
   inside the signed PE binaries as the embedded signer
   certificate.

**What remains valid.**

- The v0.50.0 image boots under Secure Boot when the target
  firmware has `db.crt` enrolled. This was verified with QEMU
  OVMF and custom PK/KEK/db provisioned for the release (see the
  test matrix above).
- `db.crt`, `bz.pkcs7`, `grub.pkcs7`, `bz.chain.pem`,
  `grub.chain.pem`, and `SHA256SUMS` are published as release
  assets. Their SHA-256 fingerprint matches the certificate
  embedded in the image; independent verification with `sbverify`
  succeeds.
- Existing v0.50.0 devices continue to accept RAUC bundle updates
  from later releases. RAUC bundles only write to the rootfs
  slots (`/dev/vda2`, `/dev/vda3`); they do not touch the ESP.
  The signed `grubx64.efi` and `bzImage` on the ESP remain valid
  under the enrolled `db.crt` indefinitely.

**What no longer works.**

- A new image signed under the v0.50.0 certificate cannot be
  produced. `db.key` is gone.
- A v0.51+ image signed with a *different* key cannot boot on a
  v0.50.0-provisioned device without re-enrolling the new
  certificate. Migration steps are in `docs/wraithos.md` ->
  "Certificate migration v0.50.0 -> v0.52+".

**Why this is not a compromise.**

A lost private key means the key cannot be used by anyone. A
leaked private key means an attacker can produce a signed image
that would pass firmware verification. The two cases have
opposite security consequences:

- Lost: the set of signed images is frozen. No new image can be
  produced that trusts against the enrolled `db.crt`. No attacker
  capability is added.
- Leaked: the trust anchor is defeated. An attacker can sign a
  modified `grubx64.efi` that loads an attacker kernel, and the
  target firmware will accept it. Remediation requires revoking
  the old certificate via `dbx` (destructive, bricks existing
  devices) or re-enrolling new keys on every device.

Because v0.50.0 is a *lost key* case, no revocation action is
required. The enrolled `db.crt` continues to verify only the
specific PE signatures that were produced before the loss.

**Fix (commit `ee2e007`).**

`gen-sb-keys.sh` now:

- Defaults its output to `$HOME/sb-keys`, not `/tmp/sb-keys`.
- Refuses to write under `/tmp/` or `/var/tmp/` unless the caller
  passes `--force-dev` as the first argument. The refusal is a
  hard `exit 1`, not a warning.
- Prints a five-second pre-write pause with a checklist on
  persistent paths: "encrypted USB x 2", "password-manager
  entry", "copy to offline cloud storage", "rotation policy
  documented". The operator can Ctrl-C before any key is
  generated.
- Prints the SHA-256 fingerprint of each generated certificate
  on completion so the operator can record it alongside the
  password-manager entry.

The fix landed on `main` after the v0.50.0 tag. The tag itself is
not modified. v0.51.0 images are unsigned (BIOS-only) by design:
the operator decision was to not attempt signing with unrecoverable
keys and to defer per-device keys to v0.52+.


### Build-process post-mortem (v0.51 Secure Boot key loss)

A second SB key incident happened during the v0.51 build cycle,
shortly after the v0.50 post-mortem above was written. Same class of
mistake, different iteration of it.

**Timeline.**

1. The v0.51 cycle generated fresh SB keys (`gen-sb-keys.sh` after
   the `ee2e007` fix, so they were written to `$HOME/sb-keys`, not
   `/tmp`).
2. The keys were archived to `master-keys-20261114-034706.tar.gz.enc`
   on the build VPS with a fresh 32-character password from
   ​1Password.
3. The archive was uploaded to `BUILD_REMOTE`.
4. **The 1Password entry was rotated** between encryption (03:47
   UTC) and any decryption attempt. The current password for that
   entry does not decrypt the archive (272 cipher/KDF/digest
   combinations tested; roundtrip test with the current password
   succeeds, so the password itself is valid — it is simply not the
   password that was used to encrypt).
5. No plaintext copy of the SB v0.51 keys survived on the VPS
   (`/tmp` staging was cleaned during the same session).

**Impact: zero for deployed devices.**

- **No SB-enabled v0.51 image was ever published.** v0.51 was
  tagged, a draft release was prepared, then superseded by v0.52
  before either was published. The v0.52 image is BIOS-only (see
  "v0.52 images are BIOS-only" in the v0.52 release notes) — the
  ESP contains no `EFI/` directory, no signed `grubx64.efi`, no
  signed `bzImage`.
- **No user enrolled a v0.51 certificate.** The v0.50.0 release is
  the only SB-enabled artifact ever published, and its `db.crt`
  is unchanged and still available (both as a v0.50 release asset
  and in the `sb-recovered-v0.50.0/` bundle inside
  `master-keys-v2-*.tar.gz.enc`).
- **RAUC CA production keys are intact.** `master-keys-v2-*.tar.gz.enc`
  (uploaded 2026-11-14 14:46 UTC with a new password, verified by
  roundtrip and by a subsequent `make-bundle.sh` sign) contains
  `rauc-ca-prod/{ca.key, ca.cert.pem, dev.key, dev.cert.pem}`. RAUC
  bundle signing for x86_64 and aarch64 continues to work
  indefinitely, verified by `make-bundle.sh x86 recovery-check`
  succeeding after the recovery.
- **v0.53+ SB will use per-device keys** per
  `docs/wraithos.md` → "Building a UEFI Secure Boot x86_64 image",
  the same protocol as v0.50. Every v0.53+ deployment will generate
  its own PK/KEK/db; there is no shared fleet SB key to lose.

**What changed as a result.**

- `.gitignore` now has global `*.bak`, `*.orig`, `*.pre-*` patterns
  (previously only `orchestrator.toml.bak` and `Cargo.lock.bak`
  were listed individually). Cheap hygiene, reduces the chance of
  editing debris showing up as untracked files.
- **Archive-and-verify-before-rotate** discipline is documented in
  `docs/wraithos.md` → "Building a UEFI Secure Boot x86_64 image",
  step 1 (key generation): after creating a master-keys archive,
  decrypt it once with the password before rotating the 1Password
  entry. Not a code change; a process change.
- **Redundant key backups.** `master-keys-v2` (RAUC CA + SB v0.50
  recovered cert) is stored alongside two independent encrypted
  archives (`rauc-ca-*.tar.gz.gpg`, `ssh-keys-*.tar.gz.enc`),
  each with a distinct 1Password entry. Losing any single archive
  no longer compromises the recovery path.

**Root cause, stated plainly.** The v0.50 incident was a bug in
`gen-sb-keys.sh` (inverted warning logic wrote keys to `/tmp`). The
v0.51 incident was a workflow mistake (password rotation after
archive creation, before decryption verification). Both were caught
by the same audit-response process that produced the fixes in this
release. Neither shipped to users. The fixes are preventive — the
first is code, the second is documented process — and neither
requires a v0.53 compatibility break.

## eBPF

The kernel is compiled with eBPF support — `CONFIG_BPF=y`,
`CONFIG_BPF_SYSCALL=y`, `CONFIG_BPF_JIT_ALWAYS_ON=y`,
`CONFIG_CGROUP_BPF=y`, `CONFIG_NET_CLS_BPF=y`,
`CONFIG_NET_ACT_BPF=y`, `CONFIG_BPF_EVENTS=y` — but the shipped
userland does not load any eBPF programs. There is no XDP program,
no tc classifier, no cgroup-bpf hook, and no bpftrace script in the
WraithOS tree.

Practical impact today: eBPF is attack surface with no security
payoff. `CONFIG_BPF_UNPRIV_DEFAULT_OFF=y` keeps unprivileged BPF
loading disabled (`kernel.unprivileged_bpf_disabled=1` is the
default), so only root can attach programs. Readers who see the
kernel config should read it as "available for future use", not as
"used for enforcement".

## Update verification and rollback

RAUC installs to the inactive slot and marks it active. Health
gating **is shipped** in v0.53.1 (commits `dd36417` and `674b848`):

- `wraith-install-bundle` writes `/data/orchestrator/rauc.pending` on
  successful `rauc install`.
- On the next boot, `S99wraith-init` spawns
  `wraith-rauc-healthcheck` (only when `rauc.pending` exists).
- The healthcheck polls `http://127.0.0.1:9090/readyz` (not
  `/healthz` — the readiness probe also checks SQLite and the Wasm
  pool) for up to 60 s in 30 attempts of 2 s each, with `wget -T 5`
  so a stalled socket cannot overrun the budget.
- On `readyz` 200: `rauc status mark-good` + `wraith-bootenv commit`,
  marker removed.
- On timeout: `rauc status mark-bad` + `wraith-bootenv demote`, then
  `reboot` so the next trial falls through to the previous slot.
- A singleton `mkdir` lock under `/run/wraith/healthcheck.lock`
  prevents a second healthcheck instance from spawning if
  `S99wraith-init` is re-run by the watchdog mid-trial. Two
  concurrent instances racing `rauc status mark-*` would corrupt
  slot state.
- Output and rc of `rauc status` / `wraith-bootenv` are captured
  separately (not piped through `while read`) so a failing command
  is logged as `WARN` with its rc rather than silently swallowed.

The `softdog` via `wraith-watchdog` (`soft_margin=15`) remains a
last-resort reboot if the orchestrator hangs. It does not
distinguish "hung" from "not yet started", so it is a coarse
signal and cannot replace health-based mark-good.

## Deployment decision guide

| Use case | Current recommendation |
|---|---|
| Personal localhost runtime | Reasonable starting point with trusted modules and conservative capabilities |
| One operator serving their own integrations | Possible after auth, proxy, backup, resource-limit, and restore validation |
| Trusted teammates uploading prebuilt modules | Restrict administration; document signature/build gaps and audit access |
| Public arbitrary source compilation | Do not expose without additional sandbox/queue/resource/security work |
| Mutually untrusting paying tenants | Require stronger authz, tenant-scoped observability/events/sockets, and process/instance isolation first |
| Security-critical appliance fleet | Add signed/verified updates, credential provisioning, device identity, and failure-injection testing first |

## Priority hardening backlog

This is a documentation-derived recommendation, not a claim that these changes were implemented:

1. Define operator/admin versus tenant roles and tenant-filter every sensitive surface.
2. Make global capability policy an upper bound; persist explicit deny semantics.
3. Scope socket ownership and event/audit visibility by tenant and execution.
4. Persist and verify signatures consistently across upload/build/restart/delete.
5. Add archive validation, compiler resource budgets, and a durable build job model.
6. Outbound response limits: `http::get` and `http::post` are both capped at 16 MiB. `tcp::connect` remains unbounded by design (raw socket, no protocol knowledge). Egress controls and shutdown drain tests are still open. Rhai limits are done as of H2.
7. Audit default credentials end-to-end: `deploy/wraithos/*/rootfs_overlay/etc/shadow` files are intentional (baked default root password, wizard force-changes on first boot), not tracked secrets. Confirm every shipped image has the wizard gate and that no image ships without `wizard.complete` absent.
8. Validate ARM boot/update/encryption through power-loss and failed-boot drills; sign update artifacts.


## Default credentials

WraithOS ships with a documented root password for serial console
login: `wraithos-admin-change-me`. It is set as a SHA512-crypt hash in
each board overlay's `etc/shadow` (x86 at
`deploy/wraithos/x86_64/rootfs_overlay/etc/shadow`, ARM at
`deploy/wraithos/aarch64/rootfs_overlay/etc/shadow`). Busybox `login`
verifies it against the hash at each console login.

Why a documented default instead of per-device random generation:

- The rootfs is a read-only squashfs. S30data bind-mounts
  `/data/etc/shadow` over `/etc/shadow` after LUKS unlock, so `passwd`
  and the wizard write through the bind mount to the ext4 partition.
  The bind mount target is the individual file, not the whole `/etc`
  directory; in-place writes (not rename) are required because rename
  swaps the inode and detaches the bind from the new file. The
  wizard does this automatically as of v0.53.1; `passwd` at the
  console also works.
- The console is physically isolated: `getty` binds only to the
  serial port (`ttyS0` on x86, `ttyAMA0` on ARM). The
  network-facing login (dropbear, port 22) is gated to post-wizard
  as of v0.51: `S50dropbear` refuses to start until
  `/var/lib/orchestrator/wizard.complete` exists. Pre-v0.51 images
  did not have this gate; the exposure is closed. See "SSH
  authentication" above.
- Every commercial appliance OS ships a documented default
  (OpenWrt `root`/no password by default, Ubiquiti `ubnt`/`ubnt`,
  pfSense `admin`/`pfsense`). Operators are expected to change it
  before deployment.

### First-boot checklist

Before exposing a WraithOS device to any network:

1. Boot once with serial console access. Log in as `root` with
   `wraithos-admin-change-me` to confirm the image works.
2. Edit `deploy/wraithos/{x86_64,aarch64}/rootfs_overlay/etc/shadow`
   in your checkout, replacing the root hash with your own. Generate
   a hash with:

       openssl passwd -6 '<your-password>'

   Busybox `login` accepts SHA512-crypt (`$6$...`), SHA256-crypt
   (`$5$...`), MD5-crypt (`$1$...`), and DES crypt. SHA512 is
   recommended.
3. Rebuild the image (`bash deploy/wraithos/...` pipeline) or patch
   the rootfs squashfs directly.
4. After boot, verify only the serial console is exposed. Keep
   `/healthz` and `/readyz` behind whatever network policy you
   apply — they are public by default but bind to
   `127.0.0.1:9090` unless you changed `metrics_bind`.
5. Set `trusted_signer_keys` and `require_auth` in
   `/etc/wraith/orchestrator.toml` (see the tenant and signing
   sections above) before accepting external traffic.

### What is NOT defended by default

- The console is password-protected (`wraithos-admin-change-me`) but
  the string is public. Physical access without a changed password
  gives root.
- The orchestrator HTTP API is unauthenticated by default
  (`require_auth = false`, `trusted_signer_keys = []`). Any network
  reachable to `metrics_bind` can POST modules and execute them.
- The signed-module enforcement is off by default
  (`trusted_signer_keys = []`). Enabling it requires signing every
  module in `modules/{tenant}/` (matching `.wasm.sig` siblings), or
  the loader skips them on startup.

Operators who need a stronger default should fork the board overlay
and set their own root hash before building; the image build is
reproducible from `deploy/wraithos/`.

### Rhai script sandbox (H2, v0.53.x)

Operator Rhai scripts previously ran on a bare `Engine::new()`: a
`while true {}` typo wedged the worker thread, `s += "x"` could exhaust
host memory. Every Engine (compile-time and per-dispatch) now applies:

| Limit | Default | Worst-case cost |
|---|---|---|
| `max_operations` | 10,000,000 | ~500 ms typical, <=2 s worst on x86_64 native; ~3-4x on Cortex-A72 emu |
| `max_string_size` | 1,048,576 (1 MiB) | 1 MiB heap before trap |
| `max_array_size` | 100,000 | ~1.6 MiB worst |
| `max_map_size` | 10,000 | ~1 MiB worst |
| `max_expr_depth` | 64 | prevents worker-stack blowout |
| `max_function_expr_depth` | 32 | ditto |

Defaults configurable under `[script]` in `orchestrator.toml`. Setting
a field to `0` disables that limit (not recommended for production).

This is separate from Wasm fuel (H1): Rhai scripts run on the host
orchestrator, Wasm modules run inside Wasmtime.

### LUKS keyfile auto-finalize (H3, v0.53.x)

The wizard seals `/boot/luks.key` to the TPM but, until this change,
left the plaintext keyfile on the FAT32 ESP. `wraith-tpm-finalize`
was the only way to remove it, and only the operator could invoke it.
The plaintext keyfile fully bypasses the TPM: anyone who can read
`/boot` can `cryptsetup luksOpen` without touching the TPM, so
operator discipline was the only control on the "plaintext window"
between wizard completion and manual finalize.

`finish_handler` now finalizes automatically, gated on two runtime
preconditions:

1. `tpm_seal_best_effort()` returned `Sealed` (sealed blob written).
2. `/etc/init.d/S30data restart` succeeded (the TPM unlock path was
   exercised end-to-end during wizard).

`wraith-tpm-finalize` re-unseals the blob before removing
`/boot/luks.key`; if unseal fails (PCR mismatch, TPM transient) it
refuses to remove the plaintext. Combined with the two preconditions,
this means the plaintext keyfile is only deleted after the TPM path
has been verified live — no new brick path is introduced. Manual
`wraith-tpm-finalize` remains idempotent and is still the recovery
tool for deployments where the TPM was absent at wizard time.

## Vulnerability disclosure

WraithOS is a single-maintainer project. This section describes how to
report a security issue and what to expect.

### How to report

Preferred channel: **email `jace@synclab.biz.id`** with `[WraithOS
security]` in the subject line.

Alternative: open a **GitHub Security Advisory** at
`https://github.com/kurohigee07/WraithOS/security/advisories/new`.
Advisories are enabled on the repository during public launch; until
then, email is the only reliable channel.

**Do not open a public GitHub issue** for a vulnerability, and **do not**
include working exploit code in an issue.

### What to include

- Affected version (tag, e.g. `v0.53.1-update-hook`) and architecture
  (x86_64 or aarch64)
- Component (orchestrator binary, RAUC path, TPM/LUKS flow, WebSocket,
  HTTP API, boot chain, etc.)
- Reproduction steps or a description of the attack
- Impact you believe it has (confidentiality / integrity / availability
  / privilege boundary crossed)
- Your PGP public key, if you want encrypted replies. The maintainer
  does not currently publish a project PGP key, but will reply encrypted
  to your key if you provide one.

### What to expect

- Acknowledgment within **7 calendar days** (best effort — single
  maintainer, no paid on-call)
- A preliminary assessment within **21 calendar days**
- Fix timeline depends on severity and complexity. Critical issues that
  require a release typically ship as a `v0.<minor>.<patch>-hotfix` tag
  within 30 days.
- If the issue is not reproducible or falls outside the scope below,
  the maintainer will say so and explain why.

### Scope

**In scope:**

- The Rust orchestrator (`orchestrator/` crate) and the WebAssembly host
  bridge
- The wizard flow (`/wizard/*` endpoints)
- RAUC update path, dm-verity integration, TPM 2.0 sealing, LUKS keyfile
  handling
- Secure Boot chain and GRUB configuration in the image
- Initial boot scripts (`deploy/wraithos/*/rootfs_overlay/etc/init.d/`)
- Any path by which an unauthenticated network caller can break a
  documented security invariant

**Out of scope:**

- Third-party Cargo dependencies — report those upstream; the
  maintainer will coordinate if a WraithOS version is affected
- Vulnerabilities that require the attacker to already have root on the
  running appliance
- The default root password (`wraithos-admin-change-me`) — documented,
  intentional, and force-changed by the wizard on first boot (see
  "Default credentials" above)
- Physical-access attacks that require desoldering or firmware
  replacement, unless they bypass a documented control
- Files under `docs/evidence/` (build logs, benchmark fixtures)

### Safe harbor

If you make a good-faith effort to avoid privacy violations, service
disruption, and data destruction, and you report the issue through the
channels above, the maintainer will:

- Not pursue legal action against you for the report
- Acknowledge your report in release notes (unless you ask to stay
  anonymous)
- Coordinate disclosure timing with you — default 90 days from
  acknowledgment, or sooner if a fix ships and users are exposed

This is not a formal bug bounty program. The maintainer cannot offer
monetary rewards.

## In-place update hook (v0.53.1)

### Design

`/usr/lib/rauc/post-install` (RAUC global post-install handler, RAUC 1.11
does not support per-slot handlers) calls `wraith-verity-rehash <dev> <slot>`:

1. Read `bytes_used` at offset 40 (u64 LE). Pad up to 4096
   (superblock value is not block-aligned; post-image.sh uses `stat -c%s`).
2. `dd` squashfs region to temp file. `veritysetup format --salt=random`
   against temp. Parse `Root hash` + `Salt`.
3. `veritysetup verify <sq> <tree> <root_hash>`. If mismatch: abort,
   do not write.
4. `dd` tree back to slot at block `DB` (`seek=DB`). fsync.
5. `awk` rewrite grub.cfg menuentry `--id <slot>`. Only the target slot's
   `dm-mod.create=` fields change (`DL`, `DB`, `HS`, `ROOT_HASH`, `SALT`).
6. Atomic `mv` over `/boot/grub/grub.cfg`.

`wraith-update` (raw squashfs path) calls rehash directly before trial
arm. `wraith-install-bundle` relies on the RAUC handler.

### Safety invariants

- Refuse if slot being rehashed == active slot (`/proc/cmdline`).
- Refuse to write if `veritysetup verify` fails.
- Rehash runs before `wraith-bootenv trial` in `wraith-update`. If
  rehash fails -> trial not armed -> next boot stays on old slot.
- Writes target non-active slot only. Power loss mid-write -> trial not
  armed -> old slot boots.

### Known limitations

- RAUC `post-install` is global, not per-slot. Handler derives target
  from `/proc/cmdline` (other-of-active).
- `--override-boot-slot=<A|B>` required on all RAUC commands because the
  dm-verity root `/dev/dm-0` isn't matched to `/dev/vdaN`.
- No rollback of verity tree if power loss occurs between tree write
  and grub.cfg rewrite. Window is <1s in practice; slot would panic on
  verity mismatch and rollback via trial/healthcheck.
