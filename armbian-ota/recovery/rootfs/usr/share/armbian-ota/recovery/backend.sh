#!/bin/bash
#
# Recovery OTA userspace backend (v0.8 plain: trusted package + independent
# Rescue + last-good backup). Sourced by the armbian-ota CLI and by the
# health-check service; functions only, nothing executes at source time.
#
# Transaction layout on userdata (recovery-ota-backup-rollback-design.md
# section 4):
#   /media/root-rw/ota-recovery/
#     state/ota-state.env      authoritative transaction state
#     staging/                 in-flight extraction (never referenced)
#     payloads/<PAYLOAD_ID>/   candidate payload + last-good backup

RECOVERY_OVERLAY_BACKING_DIR="/media/root-rw"
RECOVERY_TRANSACTION_DIR="${RECOVERY_OVERLAY_BACKING_DIR}/ota-recovery"
OTA_PAYLOADS_DIR="${RECOVERY_TRANSACTION_DIR}/payloads"
OTA_STAGING_DIR="${RECOVERY_TRANSACTION_DIR}/staging"
OTA_WORK_DIR="${RECOVERY_TRANSACTION_DIR}/ota_work"   # legacy, kept for cleanup
OTA_STATE_DIR="${RECOVERY_TRANSACTION_DIR}/state"
OTA_STATE_FILE="${OTA_STATE_DIR}/ota-state.env"

# zstd settings for the on-device lazy backup creation (section 15.3): level 3
# keeps the CPU pass under the eMMC I/O floor, no --long (decompressor window
# cost outweighs the ratio for a once-per-device archive).
OTA_BACKUP_ZSTD_LEVEL="${OTA_BACKUP_ZSTD_LEVEL:--3}"
# OTA_SPACE_MARGIN_MB lives in common.sh (shared with the A/B space gate).
OTA_BACKUP_BOOT_EXCLUDES="recovery lost+found"

. /usr/share/armbian-ota/fwenv.sh
. /usr/share/armbian-ota/payload-id.sh

recovery_require_tools() {
    ota_require_runtime tar sha256sum mount umount mountpoint sed grep awk \
        find stat df zstd fw_setenv fw_printenv findmnt blockdev
}

recovery_require_transaction_store() {
    mountpoint -q "${RECOVERY_OVERLAY_BACKING_DIR}" ||
        error_exit "Recovery overlayroot backing store is unavailable: ${RECOVERY_OVERLAY_BACKING_DIR}"
}

# ===== system identity =====
# ota_image_release_field / ota_root_mount_source live in common.sh.

# ===== payload identity: sourced from /usr/share/armbian-ota/payload-id.sh =====
# ota_write_payload_env (payload-id.sh) is the single writer for staged
# packages (defensive regen) and backup payloads.

# ===== cheap pre-checks (15.2 step 1) ========================================

recovery_check_package_metadata() {
    local package_path="$1" force="$2"
    local payload_id

    payload_id="$(package_env_get_value "PAYLOAD_ID" || true)"
    [ -n "${payload_id}" ] ||
        error_exit "OTA package carries no PAYLOAD_ID (built by a pre-v0.8 toolchain); refused"

    # BOARD/RELEASE matching moved to the shared ota_check_board_release gate
    # (invoked from the CLI check_ota_pkg pre-flight) so both modes enforce the
    # identical contract; this backend keeps only the recovery-specific
    # identity checks below.

    local installed_id
    installed_id="$(state_get INSTALLED_ID)"
    if [ -z "${force}" ] && [ -n "${installed_id}" ] && [ "${payload_id}" = "${installed_id}" ]; then
        error_exit "Payload ${payload_id} is already installed (INSTALLED_ID); use --force to reinstall the same version"
    fi

    OTA_CLI_PAYLOAD_ID="${payload_id}"
}

# KIND=full dual-payload assertion moved to the shared ota_assert_dual_payload
# (common.sh) so both modes enforce it; see the comments there for the
# payload-shape matrix (boot.tar.<fmt> vs boot.itb, plaintext vs .enc).

recovery_check_space() {
    local package_path="$1" want_backup="$2"
    local backup_est=0

    # Only a missing/invalid backup gets rebuilt; a valid one already sits in avail.
    if [ "${want_backup}" = "yes" ] && recovery_backup_needed; then
        local lower_used boot_used raw_dev part_sz
        lower_used="$(du -sb /media/root-ro 2>/dev/null | awk '{print $1}')"
        raw_dev="$(recovery_raw_boot_dev || true)"
        if [ -n "${raw_dev}" ] && part_sz="$(blockdev --getsize64 "${raw_dev}" 2>/dev/null)" && [ -n "${part_sz}" ]; then
            # raw-FIT layout: the backup captures the whole raw boot partition
            boot_used="${part_sz}"
        else
            boot_used="$(du -sb /boot 2>/dev/null | awk '{print $1}')"
        fi
        backup_est=$(( ${lower_used:-0} + ${boot_used:-0} ))
    fi

    ota_check_staging_free_space "${RECOVERY_OVERLAY_BACKING_DIR}" "${package_path}" "${backup_est}"
}

# Capacity gate targets: the rootfs partition this system runs from is the one
# the initramfs will reflash (ota_root_mount_source resolves the LUKS mapper on
# encrypted builds -- its size IS the usable ext4 capacity, so no header
# allowance is needed). Boot target is the raw FIT partition on raw-boot
# layouts, else the /boot partition mount.
recovery_check_capacity() {
    local root_dev boot_dev

    root_dev="$(ota_root_mount_source)"
    [ -b "${root_dev}" ] || {
        log_warn "Capacity gate: rootfs source ${root_dev:-<empty>} is not a block device; skipping"
        return 0
    }
    if ! boot_dev="$(recovery_raw_boot_dev 2>/dev/null)"; then
        boot_dev="$(findmnt -n -o SOURCE /boot 2>/dev/null || true)"
    fi
    ota_check_payload_capacity "${root_dev}" "${boot_dev:-}" 0 0
}

# ===== staging (15.2 steps 2 and 4) ==========================================

# Sweep payload directories that are neither the incoming candidate nor the
# current backup: an abandoned candidate (start re-entry) or a pre-rename
# orphan is GB-scale dead weight.
recovery_sweep_orphan_payloads() {
    local keep_ids="$1"
    local dir base

    [ -d "${OTA_PAYLOADS_DIR}" ] || return 0
    for dir in "${OTA_PAYLOADS_DIR}"/*; do
        [ -d "${dir}" ] || continue
        base="$(basename "${dir}")"
        case " ${keep_ids} " in
            *" ${base} "*) continue ;;
        esac
        log_info "Removing orphan payload directory: ${dir}"
        rm -rf "${dir}"
    done
    # legacy layout from pre-v0.8 runtime
    [ -d "${OTA_WORK_DIR}" ] && rm -rf "${OTA_WORK_DIR}"
    return 0
}

# Atomic payload publish: one id owns one directory under OTA_PAYLOADS_DIR.
# The rename is the commit point, bracketed by syncs.
recovery_publish_payload() {
    local src_dir="$1" payload_id="$2"

    sync
    mkdir -p "${OTA_PAYLOADS_DIR}"
    rm -rf "${OTA_PAYLOADS_DIR:?}/${payload_id}"
    mv "${src_dir}" "${OTA_PAYLOADS_DIR}/${payload_id}" || return 1
    sync
}

recovery_stage_payload() {
    local package_path="$1"
    local payload_id="${OTA_CLI_PAYLOAD_ID}"
    local incoming="${OTA_STAGING_DIR}/${payload_id}.incoming"

    mkdir -p "${OTA_STAGING_DIR}"
    rm -rf "${incoming}"
    # New campaign: drop a previous campaign's persisted pre-OTA env (the
    # retry path never passes through here, so its copy survives the cut).
    rm -f "${OTA_STAGING_DIR}/armbianEnv.pre-ota"

    log_info "Staging payload ${payload_id} (extract + full sha256 verification)"
    ota_stage_and_verify "${package_path}" "${incoming}"

    # payload.env: identity card of the staged directory (section 4). The
    # build stamps it; regenerate defensively if absent.
    if [ ! -f "${incoming}/payload.env" ]; then
        ota_write_payload_env "${incoming}" "${payload_id}" \
            "${OTA_PAYLOAD_ROOTFS_TAR##*.}" \
            "$(package_env_get_value "BOARD" || true)" \
            "$(package_env_get_value "RELEASE" || true)" \
            "$(package_env_get_value "KERNEL" || true)" \
            "$(package_env_get_value "VERSION" || true)"
    fi

    recovery_publish_payload "${incoming}" "${payload_id}" ||
        error_exit "Failed to move staged payload into place"
    log_info "Payload ${payload_id} staged at ${OTA_PAYLOADS_DIR}/${payload_id}"
}

# ===== lazy backup creation (15.2 step 3, 15.3) ==============================

# Fail-closed raw-FIT boot partition: no disk anchor, no device -- clones
# duplicate PARTLABEL=boot and an unscoped match reads the WRONG disk's FIT.
recovery_raw_boot_dev() {
    local disk

    disk="$(fw_env_boot_disk "$(ota_root_mount_source)" 2>/dev/null || true)"
    [ -n "${disk}" ] || return 1
    ota_raw_boot_part "${disk}"
}

recovery_backup_valid_structurally() {
    local dir="$1"

    [ -d "${dir}" ] || return 1
    [ -f "${dir}/payload.env" ] || return 1
    [ -f "${dir}/rootfs.tar.zst" ] || return 1
    # raw-FIT backups carry the signed FIT at the top level instead of a
    # boot.tar (the restore path is BOOT_ITB/write_raw_boot_itb)
    [ -f "${dir}/boot.itb" ] && return 0
    [ -f "${dir}/boot.tar.zst" ] || return 1
    return 0
}

recovery_backup_needed() {
    local backup_id
    backup_id="$(state_get BACKUP_ID)"
    [ -z "${backup_id}" ] && return 0
    recovery_backup_valid_structurally "${OTA_PAYLOADS_DIR}/${backup_id}" && return 1
    return 0
}

# Create the last-good backup payload from the RUNNING system: lower rootfs
# partition content + boot partition content (recovery/ excluded). The upper
# layer survives OTA untouched, so lower+boot reproduces the full pre-OTA
# system on restore (section 15.1).
recovery_create_backup() {
    local lower_mnt="/media/root-ro"
    local boot_mnt="/boot"
    local work="${OTA_STAGING_DIR}/backup.$$"
    local lower_dev board release kernel version root_tar boot_tree payload_id
    local raw_boot_dev boot_part_bytes

    recovery_require_transaction_store
    [ -d "${lower_mnt}" ] || error_exit "Backup source ${lower_mnt} missing (overlayroot lower not mounted)"

    # Nested failure exit (dynamic scope over the locals above), same
    # pattern as target.sh's _ab_target_fail.
    _backup_fail() {
        rm -rf "${work}"
        error_exit "$1"
    }

    lower_dev="$(ota_root_mount_source)"
    board="$(ota_image_release_field BOARD)"
    release="$(ota_image_release_field RELEASE)"
    kernel="$(uname -r)"
    version="$(ota_image_release_field VERSION)"

    log_info "Creating last-good backup from running system (lower=${lower_dev}, ~minutes)"
    mkdir -p "${work}"
    local excludes=""
    local ex
    for ex in ${OTA_BACKUP_BOOT_EXCLUDES}; do
        excludes="${excludes} -name ${ex} -o"
    done
    excludes="${excludes% -o}"

    # 1) rootfs.tar.zst from the quiesced read-only lower layer
    log_info "Packing lower rootfs -> rootfs.tar.zst (zstd ${OTA_BACKUP_ZSTD_LEVEL})"
    # pipefail: zstd exits 0 on a truncated stdin, so a failed tar would
    # otherwise publish a partial archive as the last-good restore point.
    (
        set -o pipefail
        tar --numeric-owner --xattrs --acls -C "${lower_mnt}" -cf - . |
            zstd -q ${OTA_BACKUP_ZSTD_LEVEL} -T0 -o "${work}/rootfs.tar.zst"
    ) || _backup_fail "Backup: failed to pack lower rootfs"
    (cd "${work}" && sha256sum rootfs.tar.zst > rootfs.sha256)

    # 2) boot staging -- two flavors by layout (section 15.1):
    #    raw-FIT (secure boot): the signed FIT read from the raw boot
    #      partition at its exact FDT-header size lands at the payload
    #      directory TOP LEVEL -- a restore campaign resolves BOOT_ITB from
    #      there and only that path rewrites the raw partition. No boot.tar
    #      is produced: it would hold a second copy of the signed FIT (the
    #      tree hash needs one entry, satisfied by a hardlink) and zstd
    #      cannot compress a signed blob anyway.
    #    ext4: everything on the boot partition except recovery/ and
    #      lost+found/ packs into boot.tar.zst (the upper layer survives
    #      OTA, so lower+boot reproduces the full pre-OTA system on restore)
    boot_tree="${work}/boot-tree"
    mkdir -p "${boot_tree}"
    raw_boot_dev="$(recovery_raw_boot_dev || true)"
    if [ -n "${raw_boot_dev}" ]; then
        # Whole-partition capture: external-data FITs carry their blobs past
        # the FDT totalsize, so a header-sized read stages a truncated FIT.
        [ "$(dd if="${raw_boot_dev}" bs=4 count=1 status=none |
                od -An -tx1 | tr -d ' \n')" = "d00dfeed" ] ||
            _backup_fail "Backup: no FIT header on raw boot partition ${raw_boot_dev}"
        boot_part_bytes="$(blockdev --getsize64 "${raw_boot_dev}" 2>/dev/null)" ||
            _backup_fail "Backup: cannot size raw boot partition ${raw_boot_dev}"
        [ "${boot_part_bytes}" -gt 0 ] ||
            _backup_fail "Backup: zero-sized raw boot partition ${raw_boot_dev}"
        log_info "Capturing raw boot partition (${boot_part_bytes} bytes) from ${raw_boot_dev} -> boot.itb"
        dd if="${raw_boot_dev}" of="${work}/boot.itb" bs=4M iflag=fullblock status=none ||
            _backup_fail "Backup: failed to read raw boot partition ${raw_boot_dev}"
        [ "$(wc -c < "${work}/boot.itb")" -eq "${boot_part_bytes}" ] ||
            _backup_fail "Backup: boot.itb short read on ${raw_boot_dev}"
        # Read-back: boot.sha256 is self-consistent, so without this a
        # corrupted dd read would publish a "verified" bad backup.
        ota_fit_readback_verify "${raw_boot_dev}" "${boot_part_bytes}" \
            "$(sha256sum "${work}/boot.itb" | awk '{print $1}')" "${OTA_STAGING_DIR}" ||
            _backup_fail "Backup: FIT readback does not match ${raw_boot_dev}"
        ln "${work}/boot.itb" "${boot_tree}/boot.itb" ||
            _backup_fail "Backup: failed to link boot.itb into the identity tree"
    else
        mountpoint -q "${boot_mnt}" || error_exit "Backup source ${boot_mnt} is not a mounted boot partition"
        # pipefail: cp -a succeeds on whatever files it received, so a failed
        # find would otherwise stage a partial boot tree unnoticed.
        (
            set -o pipefail
            (cd "${boot_mnt}" && find . -mindepth 1 -maxdepth 1 \( ${excludes} \) -prune -o -print0) |
                (cd "${boot_mnt}" && xargs -0 -r cp -a --target-directory="${boot_tree}")
        ) || _backup_fail "Backup: failed to stage boot tree"
        [ -f "${boot_tree}/Image" ] ||
            _backup_fail "Backup: boot staging tree missing Image"
    fi

    # 3) identity, then the boot checksum target (tar on ext4 layouts, the
    #    FIT itself on raw-FIT ones -- ota_payload_verify_full just runs
    #    sha256sum -c boot.sha256, which covers whichever file this names)
    payload_id="$(ota_compute_payload_id "${work}/rootfs.tar.zst" "${boot_tree}")" ||
        _backup_fail "Backup: payload identity computation failed"
    if [ -n "${raw_boot_dev}" ]; then
        (cd "${work}" && sha256sum boot.itb > boot.sha256)
    else
        printf '%s\n' "${payload_id}" > "${boot_tree}/payload-id"
        # pipefail: same truncated-stream concern as the rootfs pack above.
        (
            set -o pipefail
            tar --numeric-owner -C "${boot_tree}" -cf - . |
                zstd -q ${OTA_BACKUP_ZSTD_LEVEL} -T0 -o "${work}/boot.tar.zst"
        ) || _backup_fail "Backup: failed to pack boot tree"
        (cd "${work}" && sha256sum boot.tar.zst > boot.sha256)
    fi
    # boot-tree was only the identity/tar source; publish the sealed copy alone
    rm -rf "${boot_tree}" 2>/dev/null ||
        log_warn "Backup: could not remove boot staging tree (dead weight only)"

    # 4) metadata
    ota_write_payload_env "${work}" "${payload_id}" "zst" \
        "${board}" "${release}" "${kernel}" "${version}"
    {
        echo "# last-good backup of the running system"
        echo "CREATED=$(date -Iseconds)"
        echo "SOURCE_LOWER=${lower_dev}"
    } > "${work}/version.txt"

    # 5) atomic publish + record
    recovery_publish_payload "${work}" "${payload_id}" ||
        _backup_fail "Backup: failed to publish payload directory"
    state_set "BACKUP_ID" "${payload_id}" ||
        error_exit "Backup: failed to persist BACKUP_ID"
    log_info "Last-good backup created: ${payload_id}"
}

# ===== env arm (15.2 step 5) ==================================================

recovery_arm_env() {
    local lower_dev disk

    lower_dev="$(ota_root_mount_source)"
    disk="$(fw_env_ensure_config "${lower_dev}")" ||
        error_exit "Cannot resolve boot disk for fw_env (anchor=${lower_dev:-none})"

    # Encrypted systems root the fs rescue branch on the mapper (no
    # LABEL=armbi_root exists on a LUKS container)
    ota_system_encrypted && OTA_RESCUE_ROOT_DEFAULT="/dev/mapper/armbian-root"

    # A bad-CRC blob must not take the two-key arming write: fw_setenv then
    # starts from an EMPTY env and ships a valid-CRC blob without bootcmd or
    # the boot scripts (the exact write pattern fwenv.sh forbids) -- the
    # post-apply reboot would route non-transactionally and the campaign
    # could be rolled back after a successful apply. Rebuild the full
    # routing set instead.
    if fw_env_crc_bad; then
        log_warn "U-Boot env CRC bad at arm time; rebuilding full routing set before arming"
        fw_env_write_routing_set "1" "recovery" ||
            error_exit "Failed to rebuild routing env (bad CRC); transaction NOT started"
    elif ! fw_env_routing_set_ok; then
        # CRC-valid but drifted: rewrite, never arm an unknown bootcmd.
        log_warn "U-Boot env routing set drifts from expected layout; rewriting before arming"
        fw_env_write_routing_set "1" "recovery" ||
            error_exit "Failed to rewrite drifted routing env; transaction NOT started"
    else
        fw_env_set_multi "ota_in_progress=1" "ota_boot_next=recovery" ||
            error_exit "Failed to arm U-Boot env (ota_in_progress=1, ota_boot_next=recovery); transaction NOT started"
    fi
    log_info "U-Boot env armed on ${disk}: ota_in_progress=1, ota_boot_next=recovery"
}

# ===== start ==================================================================

recovery_start_ota() {
    local package_path="$1"
    local force="${2:-}"
    local no_backup="${3:-}"

    [ -n "${package_path}" ] || error_exit "Usage: armbian-ota start [--force] [--no-backup] <ota-package>"
    [ -f "${package_path}" ] || error_exit "OTA package not found: ${package_path}"
    recovery_require_tools
    recovery_require_transaction_store
    assert_package_mode_matches "${package_path}" "recovery"
    # Only commit sweeps staging; a start killed mid-backup leaves GBs that skew the space gate.
    rm -rf "${OTA_STAGING_DIR}"/backup.* 2>/dev/null || true

    # 1) cheapest checks first; dual-payload assertion on the extracted dir.
    recovery_check_package_metadata "${package_path}" "${force}"
    local want_backup="yes"
    [ -n "${no_backup}" ] && want_backup="no"
    recovery_check_space "${package_path}" "${want_backup}"
    recovery_check_capacity

    # 2) full verification into staging (fail-fast, zero side effects)
    recovery_stage_payload "${package_path}"

    # 3) lazy backup (once per device lifetime)
    if [ "${want_backup}" = "yes" ] && recovery_backup_needed; then
        recovery_create_backup
    elif [ "${want_backup}" = "yes" ]; then
        log_info "Existing backup payload verified structurally: $(state_get BACKUP_ID)"
    fi

    # orphan sweep keeps userdata bounded to candidate + backup
    recovery_sweep_orphan_payloads "${OTA_CLI_PAYLOAD_ID} $(state_get BACKUP_ID)"

    # 4) begin campaign (abandons any unfinished transaction by definition)
    state_begin_campaign "${OTA_CLI_PAYLOAD_ID}"
    log_info "Campaign prepared: candidate=${OTA_CLI_PAYLOAD_ID} backup=$(state_get BACKUP_ID)"

    # 5) arm env LAST
    recovery_arm_env

    log_info "Recovery OTA armed. Reboot to apply in Rescue."
    log_info "After reboot the transaction auto-commits; power loss is safe at any point."
}

# ===== terminal commit (health pass or mark-success) ==========================

# ota_payload_verify_full lives in posix.sh (shared with the initramfs
# exhaustion decision point).

# Roll the backup pointer to the freshly confirmed payload (15.5): verify the
# complete candidate first, then state, delete the old directory second. A
# healthy boot does not prove that the on-disk restore payload stayed intact.
recovery_roll_backup() {
    local candidate_id="$1"
    local old_backup new_dir old_dir

    old_backup="$(state_get BACKUP_ID)"
    [ "${old_backup}" = "${candidate_id}" ] && return 0   # restore campaign: no-op

    new_dir="${OTA_PAYLOADS_DIR}/${candidate_id}"
    [ -d "${new_dir}" ] || {
        log_error "Confirmed payload ${candidate_id} is not staged; keeping backup ${old_backup:-none}"
        return 1
    }
    ota_payload_verify_full "${new_dir}" || {
        log_error "Confirmed payload ${candidate_id} failed full verification; keeping backup ${old_backup:-none}"
        return 1
    }

    state_set "BACKUP_ID" "${candidate_id}" || return 1
    if [ -n "${old_backup}" ] && [ "${old_backup}" != "${candidate_id}" ]; then
        old_dir="${OTA_PAYLOADS_DIR}/${old_backup}"
        [ -d "${old_dir}" ] && rm -rf "${old_dir}"
    fi
    sync
    log_info "Backup rolled to ${candidate_id} (previous: ${old_backup:-none})"
    return 0
}

# Shared terminal commit: health confirmation passed (auto or mark-success).
recovery_commit_success() {
    local candidate_id restore_mode

    recovery_require_transaction_store

    candidate_id="$(state_get CANDIDATE_ID)"
    restore_mode="$(state_get RESTORE_MODE)"
    [ -n "${candidate_id}" ] || error_exit "No CANDIDATE_ID in state; nothing to confirm"

    state_mark_success "${candidate_id}" ||
        error_exit "Failed to persist successful OTA state for ${candidate_id}"
    recovery_roll_backup "${candidate_id}" ||
        error_exit "Failed to promote verified last-good payload ${candidate_id}; OTA remains pending for retry"

    local lower_dev
    lower_dev="$(ota_root_mount_source)"
    fw_env_ensure_config "${lower_dev}" >/dev/null ||
        error_exit "Cannot resolve boot disk for fw_env; env NOT cleared"
    fw_env_set "ota_in_progress" "0" ||
        error_exit "Failed to clear ota_in_progress; next boot routes to Rescue (harmless, will self-reconcile)"
    # Same one-shot flip as the rescue path: leave ota_boot_next clean.
    fw_env_set "ota_boot_next" "normal" ||
        log_warn "Failed to reset ota_boot_next; inert while ota_in_progress=0"

    rm -rf "${OTA_STAGING_DIR}"/* 2>/dev/null || true
    log_info "OTA transaction committed: INSTALLED_ID=${candidate_id} RESTORE_MODE=${restore_mode}"
}

recovery_mark_success() {
    local in_progress status

    init_logging
    acquire_lock || error_exit "Cannot acquire OTA lock"
    recovery_require_transaction_store

    in_progress="$(fw_env_get ota_in_progress)"
    status="$(state_get STATUS)"
    if [ "${in_progress}" != "1" ] || [ "${status}" != "applied" ]; then
        error_exit "mark-success requires an active applied transaction (env ota_in_progress=${in_progress:-unset}, STATUS=${status:-none})"
    fi

    recovery_commit_success
    log_info "OTA marked successful by operator $(logname 2>/dev/null || echo unknown) at $(date -Iseconds)"
}

recovery_rollback() {
    error_exit "Rollback is not a user command in recovery mode; recovery happens automatically when retries are exhausted (v0.8 design section 15.4)"
}

# CLI dispatch target (armbian-ota reconcile): recovery mode reconciles
# on every boot inside armbian-ota-health-recovery; nothing to trigger.
recovery_reconcile() {
    log_info "Recovery mode reconciles on every boot (armbian-ota-health-recovery); nothing to do"
}

# ===== status ==================================================================

recovery_status() {
    local status installed backup candidate restore retry touched err

    state_init
    status="$(state_get STATUS)"
    installed="$(state_get INSTALLED_ID)"
    backup="$(state_get BACKUP_ID)"
    candidate="$(state_get CANDIDATE_ID)"
    restore="$(state_get RESTORE_MODE)"
    retry="$(state_get RETRY_COUNT)"
    touched="$(state_get ROOTFS_TOUCHED)"
    err="$(state_get ERROR_MSG)"

    echo "=== Armbian OTA Status (Recovery) ==="
    echo "Mode: recovery (backend v0.8)"
    echo "Status: ${status}"
    echo "Installed payload: ${installed:-none}"
    echo "Last-good backup: ${backup:-none}"
    if [ "${status}" = "success" ] && [ "${restore}" = "1" ] && [ -n "${backup}" ]; then
        echo "Restored: yes (system rolled back to backup ${backup})"
    fi
    if [ -n "${candidate}" ] && [ "${status}" != "success" ]; then
        echo "Candidate: ${candidate} (restore_mode=${restore}, retry=${retry}, rootfs_touched=${touched})"
    fi
    [ -n "${err}" ] && echo "Last error: ${err}"
    echo "Prepared at: $(state_get START_TIME)"
    echo ""
    echo "U-Boot env:"
    if fw_env_ensure_config "$(ota_root_mount_source)" >/dev/null 2>&1; then
        echo "  ota_in_progress=$(fw_env_get ota_in_progress || echo unset)"
        echo "  ota_boot_next=$(fw_env_get ota_boot_next || echo unset)"
    else
        echo "  unavailable (boot disk not resolvable)"
    fi
    echo ""
    echo "Payload store: ${OTA_PAYLOADS_DIR}"
    local dir
    for dir in "${OTA_PAYLOADS_DIR}"/*; do
        [ -d "${dir}" ] || continue
        local id size
        id="$(basename "${dir}")"
        size="$(du -sh "${dir}" 2>/dev/null | awk '{print $1}')"
        local role="candidate"
        [ "${id}" = "${backup}" ] && role="last-good backup"
        [ "${id}" = "${installed}" ] && role="installed"
        echo "  ${id} (${size}, ${role})"
    done
}
