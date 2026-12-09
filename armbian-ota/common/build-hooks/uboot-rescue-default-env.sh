# Stage the rescue-default-env U-Boot patch (v0.8 design section 3.4) into
# the userpatches overlay. It rewrites CONFIG_BOOTCOMMAND, so it must not
# ship in the build repo's shared v5 series: builds without this extension
# would boot an OTA routing env that nothing on disk satisfies.

# Copy a U-Boot patch from patches/ into the userpatches overlay.
function ota_stage_uboot_patch() {
	local patch_name="$1"
	local extension_common_root patch_src
	local boot_patch_dir target_dir

	extension_common_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
	patch_src="${extension_common_root}/patches/${patch_name}"

	[[ -f "${patch_src}" ]] ||
		exit_with_error "seeed-ota" "U-Boot patch missing: ${patch_src}"

	# BOOTPATCHDIR is a space-separated list; the base family dir comes first.
	boot_patch_dir="${BOOTPATCHDIR%% *}"
	target_dir="${USERPATCHES_PATH}/u-boot/${boot_patch_dir}"

	mkdir -p "${target_dir}"
	cp -f "${patch_src}" "${target_dir}/${patch_name}"
	display_alert "seeed-ota" "staged ${patch_name} -> ${target_dir}" "info"
}

# v5 lineage: BRANCH=vendor-next implies u-boot-vendor-next.inc pinned
# rockchip-linux/u-boot @ v5; same gate as rk-uboot-postprocess.sh.
function rk_uboot_source_is_v5() {
	[[ "${BRANCH:-}" == "vendor-next" ]]
}

# The 800 prefix keeps this after seeed_vendor_next_uboot, which flips
# BOOTPATCHDIR to the v5 dir; a plain name would stage into the legacy dir.
# 801: v5 defconfigs already enable the redundant env.
function post_family_config__800_seeed_ota_stage_uboot_rescue_default_env() {
	if rk_uboot_source_is_v5; then
		ota_stage_uboot_patch "seeed-ota-rescue-default-env-v5.patch"
	else
		ota_stage_uboot_patch "seeed-ota-rescue-default-env.patch"
	fi
}

# v5: env/blk.c already implements the redundant protocol behind
# SYS_REDUNDAND_ENVIRONMENT; defconfig keys replace this patch.
function post_family_config__801_seeed_ota_stage_uboot_redundant_env() {
	rk_uboot_source_is_v5 && return 0
	ota_stage_uboot_patch "seeed-uboot-redundant-env.patch"
}
