#!/bin/bash
set -e
TARGET_DIR="${TARGET_DIR:-${BASE_DIR}/target}"

echo "[post-build] Drop kernel modules (all builtin =y)"
rm -rf "${TARGET_DIR}/lib/modules"

echo "[post-build] Drop GRUB (kept in ESP partition)"
rm -rf "${TARGET_DIR}/lib/grub"
rm -rf "${TARGET_DIR}/usr/lib/grub"
rm -rf "${TARGET_DIR}/usr/share/grub"
rm -f  "${TARGET_DIR}/usr/bin/grub-"* 2>/dev/null || true
rm -f  "${TARGET_DIR}/usr/sbin/grub-"* 2>/dev/null || true
rm -f  "${TARGET_DIR}/sbin/grub-"* 2>/dev/null || true

echo "[post-build] Drop locale/docs (appliance: English + no docs)"
rm -rf "${TARGET_DIR}/usr/share/locale"
rm -rf "${TARGET_DIR}/usr/share/info"
rm -rf "${TARGET_DIR}/usr/share/man"
rm -rf "${TARGET_DIR}/usr/share/doc"

# GLib libs KEPT — RAUC needs libglib/libgio/libgobject/libgmodule at runtime.
# Removed in a previous revision on the assumption "config removed, files
# stayed"; that was wrong: BR2_PACKAGE_RAUC depends on libglib2.

echo "[post-build] Drop OpenSSL libs (orchestrator static musl + rustls-ring)"
# KEPT (cryptsetup needs libcrypto.so.3): rm -f  "${TARGET_DIR}/usr/lib/libcrypto"* 2>/dev/null || true
# KEPT: rm -f  "${TARGET_DIR}/usr/lib/libssl"*    2>/dev/null || true
# openssl CLI KEPT — useful for RAUC CA/cert inspection (~1MB)

echo "[post-build] Drop SQLite shared (bundled in orchestrator)"
rm -f  "${TARGET_DIR}/usr/lib/libsqlite3"* 2>/dev/null || true

echo "[post-build] Drop unused CLI tools"
rm -f  "${TARGET_DIR}/usr/bin/pcre2test"    2>/dev/null || true
rm -f  "${TARGET_DIR}/usr/bin/pcre2grep"    2>/dev/null || true
rm -f  "${TARGET_DIR}/usr/bin/sqlite3"      2>/dev/null || true
rm -f  "${TARGET_DIR}/usr/bin/gio"          2>/dev/null || true
rm -f  "${TARGET_DIR}/usr/bin/gdbus"        2>/dev/null || true
rm -f  "${TARGET_DIR}/usr/bin/gsettings"    2>/dev/null || true
rm -f  "${TARGET_DIR}/usr/bin/gresource"    2>/dev/null || true
rm -f  "${TARGET_DIR}/usr/bin/gapplication" 2>/dev/null || true

# ─── Root password hash override (production images) ────────────────
if [ -n "${WRAITH_ROOT_PASSWORD_HASH:-}" ]; then
    SHADOW_FILE="${TARGET_DIR}/etc/shadow"
    if [ ! -f "$SHADOW_FILE" ]; then
        echo "[post-build] ERROR: WRAITH_ROOT_PASSWORD_HASH set but $SHADOW_FILE missing" >&2
        exit 1
    fi
    case "$WRAITH_ROOT_PASSWORD_HASH" in
        \$*) : ;;
        *) echo "[post-build] ERROR: WRAITH_ROOT_PASSWORD_HASH must start with \$" >&2; exit 1 ;;
    esac
    awk -v h="$WRAITH_ROOT_PASSWORD_HASH" -F: 'BEGIN{OFS=":"} $1=="root"{$2=h} {print}' \
        "$SHADOW_FILE" > "${SHADOW_FILE}.tmp"
    mv "${SHADOW_FILE}.tmp" "$SHADOW_FILE"
    chmod 600 "$SHADOW_FILE"
    echo "[post-build] root hash overridden from WRAITH_ROOT_PASSWORD_HASH"
else
    echo "[post-build] WRAITH_ROOT_PASSWORD_HASH unset; using shipped default"
fi

echo "[post-build] Done"

# RAUC wrapper swap — /usr/bin/rauc becomes wrapper so PATH resolution
# works for non-login shells (dropbear doesn't source /etc/profile).
(cd "$TARGET_DIR" && \
    if [ -f usr/bin/rauc.real ] && [ ! -L usr/bin/rauc.real ]; then
        # Already swapped in a prior build; refresh wrapper only.
        cp usr/local/bin/rauc usr/bin/rauc
        chmod 755 usr/bin/rauc
        echo "  [post-build] RAUC wrapper refreshed (real: rauc.real)"
    elif [ -f usr/bin/rauc ] && [ -f usr/local/bin/rauc ]; then
        mv usr/bin/rauc usr/bin/rauc.real
        cp usr/local/bin/rauc usr/bin/rauc
        chmod 755 usr/bin/rauc
        echo "  [post-build] RAUC wrapper installed (real: rauc.real)"
    fi)
