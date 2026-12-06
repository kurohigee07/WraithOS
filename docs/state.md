# State

**Version:** 0.53.6 (tag `v0.53.6`)

## What works (verified)

### Wasm host capabilities (v0.53.6)
- `http::get` — HTTPS GET, `allowed_hosts` check, 16 MiB body cap
- `http::post` — HTTPS POST with `http-post` capability split from `http-get`,
  same `allowed_hosts` + body cap. Verified end-to-end on x86 QEMU:
  guest → host function → HTTPS POST to `httpbin.org` → 381-byte response.
- `tcp::connect/read/write/close` — raw socket, `allowed_ports` **and**
  `allowed_hosts` required (default-deny as of v0.53.6)
- `events::emit`, `log`
- CI green: fmt, clippy, tests, sample-plugin wasm, x86_64 musl, aarch64 musl.
- `evil.wasm` demo guest (`evil-plugin/` crate) exercises each capability
  with a target no manifest would grant; ships with `capabilities.json == []`
  (deny all). See `docs/plugins.md` → "Adversarial demo".

### x86_64 (BIOS, v0.53.1 + post-tag)
- Image builds, boots, dm-verity OK.
- Orchestrator starts cleanly (`/etc/wraith.default/orchestrator.toml` uses
  absolute paths: `/var/lib/orchestrator/orchestrator.db`, `/modules`,
  `/var/lib/orchestrator`). `127.0.0.1:9090` bind.
- Wizard flow end-to-end verified (step1/step2/finish → `/data` mounted,
  dropbear up, `wizard.complete` written).
- **Wizard updates `/etc/shadow`** via crypt(3) SHA-512 + bind-mount from
  `/data/etc/shadow`. Cold-reboot login with the wizard password succeeds.
  Backup at `/data/etc/shadow.bak`.
- `http::post` verified end-to-end via QEMU.
- In-place RAUC update: **PASS** (2026-12-02). `wraith-install-bundle` ->
  RAUC copy -> `[handlers] post-install` -> `wraith-verity-rehash`
  recompute tree + grub.cfg slot B rewrite -> poweroff -> slot B boot with
  new hash -> healthcheck `readyz 200` -> `rauc status mark-good` ->
  bootenv commit (`slot=B good=1 lkg=B ORDER=B A`). Hash A != B.
  See `docs/testing.md` E2E-3.

### ARM aarch64 (QEMU TCG, v0.53.1 + post-tag)
- Fresh boot: dm-verity chain OK, root squashfs mounted read-only.
- Wizard: complete via `/wizard/*`, LUKS format, `/data` bind-mounted,
  dropbear active, `/etc/shadow` updated (hash-level verified; cold-reboot
  login exercised implicitly via the RAUC cycle).
- In-place RAUC update: PASS. `wraith-install-bundle` -> RAUC copy ->
  `[handlers] post-install` -> `wraith-verity-rehash` recompute tree +
  grub.cfg slot B rewrite -> trial arm -> power cycle -> slot B boot with
  new hash -> healthcheck `readyz 200` -> `rauc status mark-good` -> commit
  -> second power cycle persists slot B.

## In progress / deferred

| Item | Target |
|------|--------|
| ARM cold-reboot login test (shadow persistence) | implicit via RAUC cycle, standalone test pending |
| H3 TPM final sign-off | next milestone |
| Bare metal boot / real HW validation | after hardware grant |
| Bit-identical reproducible builds | v0.54 (mtimes, mksquashfs thread scheduling) |
| ~~Repo defconfig `/path/to/` placeholder strategy~~ | resolved — both defconfigs use `$(BR2_EXTERNAL_WRAITHOS_PATH)` |
| Git history email purge | GitHub support ticket in flight |

## Critical invariants

- Orchestrator config paths must stay **absolute**; relative paths resolve
  against CWD (`/` for init-spawned processes) and hit the read-only squashfs.
- `/etc/shadow` is a bind mount from `/data/etc/shadow` after LUKS unlock.
  Writes must be **in-place** (not rename); rename swaps the inode and
  detaches the bind mount.
- `wraith-verity-rehash` runs before `wraith-bootenv trial`. Failed rehash
  -> no trial arm -> boot stays on old slot (safe).
- Rehash refuses to touch active slot (`/proc/cmdline slot=` check).
- All writes target the inactive slot. Power loss mid-write -> trial not
  armed -> boot old slot.
- RAUC commands require `--override-boot-slot=<A|B>` because dm-verity root
  is `/dev/dm-0`, not `/dev/vdaN`.
- Every subprocess invocation in the orchestrator is bounded
  (`tokio::time::timeout` or `kill_on_drop` + timeout); see v0.53.1 D1.

## Untested paths (verified gaps)

Every row below is cross-checked against source + tests at v0.53.6.
"Confirmed" means no test exists. "Partial" means some coverage exists
but a specific layer is not exercised.

| Path | Coverage | Target |
|------|----------|--------|
| Power loss mid-RAUC write (real cut, not graceful poweroff) | **None** — only graceful QEMU restart in E2E-2/E2E-3 | M3 (hardware) |
| Healthcheck fail path (`mark-bad` -> `demote` -> reboot A) | **None** — only success path exercised | M1 (test harness) |
| TPM device path (T1, T3, T5–T8) | H3 decision logic = 8 unit tests (mocked scripts); device path = zero E2E (swtpm broken QEMU 10.1/8.2) | M3 (hardware TPM) |
| `enable_build=true` module-build pipeline | Preflight `bwrap --version` probe exists; no end-to-end build | v0.55 |
| Multi-tenant full lifecycle (upload -> execute -> audit per tenant) | Middleware auth tested (M4 tests); per-tenant E2E absent | v0.55 |
| Concurrent module stress (N>2 parallel execute) | Semaphore code exists; no stress test | v0.55 |

## Design gaps (not bugs, documented)

- **DNS hijack in `tcp::connect`:** `check_tcp` matches the *hostname
  string*, then `TcpStream::connect` resolves DNS internally. A
  hijacked or poisoned DNS that resolves an allowlisted hostname to
  an internal IP is not caught. `http::get`/`http::post` share this
  via `reqwest` + rustls (hostname verification catches cert mismatch,
  not DNS pinning).
  Mitigation: M1 `cgroup_skb/egress` enforces at IP layer, closing
  this gap. Also relates to v0.53.6 `tcp-connect` default-deny: the
  allowlist is hostname-based, not IP-based.
- **IPv6 wildcard bypass:** `HostMatcher` is string-only. A wildcard
  `allowed_hosts=["*"]` matches any string, including IPv6 literals
  (`[::1]`, `[::ffff:127.0.0.1]`). Exact-match IPv6 works only if the
  caller passes the bracketed form. Not a parser bug — a policy gap
  when `*` is used.
- **`/data` unavailable -> wizard re-trigger:** if LUKS unlock fails
  after provisioning (TPM cleared, key lost), `S30data` falls back to
  tmpfs `/etc/wraith` and `/data` stays unmounted. `wizard.rs` checks
  `data_dir` (= `/var/lib/orchestrator`, tmpfs after fallback), sees
  no `wizard.complete`, and re-opens the wizard. This is by design
  (recovery path), but means the original admin password and any
  `/data` state are lost until the operator re-provisions.
