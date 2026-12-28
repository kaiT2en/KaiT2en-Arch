readonly VERSION='0.0.4'

_has_fw_files() {
	local dir="$1"
	[[ -d "$dir" ]] && find "$dir" -maxdepth 1 \( -name '*.trx' -o -name '*.bin' \) 2>/dev/null | grep -q .
}

_find_fw_dir() {
	local cand
	for cand in \
		"${SCRIPT_DIR}/firmware" \
		"firmware" \
		"/boot/firmware" \
		"/boot/efi/firmware" \
		"/efi/firmware"; do
		if _has_fw_files "$cand"; then
			printf '%s\n' "$cand"
			return 0
		fi
	done
	printf '%s\n' "${SCRIPT_DIR}/firmware"
}

SOURCE_DIR="$(_find_fw_dir)"
readonly DEST_DIR="/lib/firmware/brcm"
DRY_RUN="${DRY_RUN:-false}"
_LINUX_TMP_MOUNT=""

_info() {
	echo "[*] $*"
}

_tip() {
	if [[ -t 1 ]]; then
		printf '\033[1;33m[*] %s\033[0m\n' "$*"
	else
		echo "[*] $*"
	fi
}

_success() {
	echo "[+] $*"
}

_warn() {
	echo "[!] $*" >&2
}

_error() {
	echo "[-] $*" >&2
	exit 1
}

POSITIONAL_ARGS=()

_usage() {
	cat <<EOF
Usage: ${0##*/} [options] [path_or_efi_dev]

Options:
  -n, --dry-run   Preview actions without copying files, mounting EFI, or reloading drivers
  -h, --help      Show this help message and exit
      --version   Show version and exit
EOF
}

_parse_args() {
	POSITIONAL_ARGS=()
	while (( $# > 0 )); do
		case "$1" in
			-h|--help)
				_usage
				exit 0
				;;
			--version)
				echo "$VERSION"
				exit 0
				;;
			-n|--dry-run)
				DRY_RUN=true
				shift
				;;
			--)
				shift
				POSITIONAL_ARGS+=("$@")
				break
				;;
			-*)
				_error "Unknown option: $1 (use --help for usage)"
				;;
			*)
				POSITIONAL_ARGS+=("$1")
				shift
				;;
		esac
	done
}

_confirm() {
	local prompt="$1"
	local default="${2:-N}"
	local ans
	if [[ "$default" == "Y" ]]; then
		read -r -p "${prompt} [Y/n] " ans
		[[ -z "$ans" || "$ans" == [yY] || "$ans" == [yY][eE][sS] ]]
	else
		read -r -p "${prompt} [y/N] " ans
		[[ "$ans" == [yY] || "$ans" == [yY][eE][sS] ]]
	fi
}

_pick_one() {
	local label="$1"
	shift
	local files=("$@")

	if (( ${#files[@]} == 0 )); then
		_error "No ${label} file found in ${SOURCE_DIR}."
	fi

	if (( ${#files[@]} > 1 )); then
		_warn "Found more than one ${label} file:"
		printf '  %s\n' "${files[@]}" >&2
		_error "Keep only the matching file in ${SOURCE_DIR} and run the script again."
	fi

	[[ -s "${files[0]}" ]] || _error "${label} file is empty: ${files[0]}"
	printf '%s\n' "${files[0]}"
}

_check_conflicting_pkg() {
	local pkgs=("apple-bcm-firmware" "apple-firmware" "t2-apple-firmware")
	local found_pkg="" remove_cmd=""

	for pkg in "${pkgs[@]}"; do
		if command -v pacman &>/dev/null && pacman -Q "$pkg" &>/dev/null; then
			found_pkg="$pkg"
			remove_cmd="sudo pacman -R ${pkg}"
			break
		elif command -v rpm &>/dev/null && rpm -q "$pkg" &>/dev/null; then
			found_pkg="$pkg"
			remove_cmd="sudo dnf remove ${pkg}"
			break
		fi
	done

	if [[ -n "$found_pkg" ]]; then
		_warn "Detected conflicting package '${found_pkg}' installed via your package manager."
		_error "Please remove it first before installing firmware manually: '${remove_cmd}'"
	fi
}

_plist_value() {
	diskutil info -plist "$1" |
		plutil -extract "$2" raw -o - - 2>/dev/null
}

_format_size() {
	local bytes="$1"
	[[ "$bytes" =~ ^[0-9]+$ ]] || return 1
	awk -v b="$bytes" 'BEGIN { if (b >= 1000000000) printf "%.1f GB\n", b/1000000000; else printf "%.1f MB\n", b/1000000 }'
}

_copy_file_contents() {
	local src="$1"
	local dst="$2"
	/bin/cat "$src" > "$dst"
	chmod 0644 "$dst"
}

EFI_KIND=""
EFI_DEV=""

_select_efi_candidate() {
	local kind="$1"
	shift
	local -a candidates=("$@")

	if (( ${#candidates[@]} == 1 )); then
		EFI_KIND="$kind"
		EFI_DEV="${candidates[0]}"
		return 0
	fi

	local i bytes size_label sel parent_disk media_name
	if [[ "$DRY_RUN" == true ]]; then
		_info "[dry-run] Multiple ${kind} EFI partitions found:"
	else
		echo "Multiple ${kind} EFI partitions found:"
	fi
	for i in "${!candidates[@]}"; do
		parent_disk="${candidates[i]%s[0-9]*}"
		media_name=$(_plist_value "/dev/${parent_disk}" MediaName || :)
		bytes=$(_plist_value "/dev/${candidates[i]}" Size || :)
		size_label=""
		if size_label=$(_format_size "$bytes"); then
			size_label=" (${size_label})"
		fi
		printf '  %d) /dev/%s%s%s\n' \
			"$(( i + 1 ))" \
			"${candidates[i]}" \
			"${media_name:+ — ${media_name}}" \
			"${size_label}"
	done

	if [[ "$DRY_RUN" == true ]]; then
		EFI_KIND="$kind"
		EFI_DEV="${candidates[0]}"
		return 0
	fi

	read -r -p "Selection [1]: " sel
	sel="${sel:-1}"
	if [[ ! "$sel" =~ ^[0-9]+$ ]] || (( sel < 1 || sel > ${#candidates[@]} )); then
		_error "Invalid selection: ${sel}"
	fi
	EFI_KIND="$kind"
	EFI_DEV="${candidates[$(( sel - 1 ))]}"
	echo ""
	return 0
}

_find_efi_dev() {
	EFI_KIND=""
	EFI_DEV=""
	local partition content fs_type
	local -a int_parts=() int_efi=()
	local -a ext_parts=() ext_efi=() ext_fat=()

	while IFS= read -r partition; do
		[[ -n "$partition" ]] && int_parts+=("$partition")
	done < <(diskutil list internal physical 2>/dev/null | awk '$NF ~ /^disk[0-9]+s[0-9]+$/ {print $NF}')

	for partition in ${int_parts[@]+"${int_parts[@]}"}; do
		content=$(_plist_value "/dev/${partition}" Content || :)
		case "$content" in
			EFI | C12A7328-F81F-11D2-BA4B-00A0C93EC93B)
				int_efi+=("$partition")
				;;
		esac
	done

	if (( ${#int_efi[@]} > 0 )); then
		_select_efi_candidate "internal" "${int_efi[@]}"
		return 0
	fi

	while IFS= read -r partition; do
		[[ -n "$partition" ]] && ext_parts+=("$partition")
	done < <(diskutil list external physical 2>/dev/null | awk '$NF ~ /^disk[0-9]+s[0-9]+$/ {print $NF}')

	for partition in ${ext_parts[@]+"${ext_parts[@]}"}; do
		content=$(_plist_value "/dev/${partition}" Content || :)
		case "$content" in
			EFI | C12A7328-F81F-11D2-BA4B-00A0C93EC93B)
				ext_efi+=("$partition")
				;;
		esac
	done

	if (( ${#ext_efi[@]} > 0 )); then
		_select_efi_candidate "external" "${ext_efi[@]}"
		return 0
	fi

	for partition in ${ext_parts[@]+"${ext_parts[@]}"}; do
		fs_type=$(_plist_value "/dev/${partition}" FilesystemType || :)
		if [[ "$fs_type" == "msdos" ]]; then
			ext_fat+=("$partition")
		fi
	done

	if (( ${#ext_fat[@]} > 0 )); then
		_select_efi_candidate "external" "${ext_fat[@]}"
		return 0
	fi

	return 1
}

_cleanup_linux() {
	if [[ -n "${_LINUX_TMP_MOUNT:-}" && -d "$_LINUX_TMP_MOUNT" ]]; then
		sudo umount "$_LINUX_TMP_MOUNT" 2>/dev/null || :
		rmdir "$_LINUX_TMP_MOUNT" 2>/dev/null || :
		_LINUX_TMP_MOUNT=""
	fi
}

_resolve_linux_source() {
	local input="$1"
	if [[ "$input" == /dev/* ]]; then
		[[ -b "$input" ]] || _error "Block device not found: $input"
		local mnt
		mnt=$(lsblk -rno MOUNTPOINT "$input" 2>/dev/null | head -n 1) || :
		if [[ -n "$mnt" && -d "$mnt" ]]; then
			if _has_fw_files "${mnt}/firmware"; then
				SOURCE_DIR="${mnt}/firmware"
				return 0
			elif _has_fw_files "$mnt"; then
				SOURCE_DIR="$mnt"
				return 0
			fi
			return 1
		fi
		if [[ "$DRY_RUN" == true ]]; then
			_info "[dry-run] Would mount ${input} read-only to check for firmware."
			return 1
		fi
		local tmp_mnt
		tmp_mnt=$(mktemp -d "${TMPDIR:-/tmp}/brcm_efi.XXXXXX")
		if sudo mount -o ro "$input" "$tmp_mnt" 2>/dev/null; then
			if _has_fw_files "${tmp_mnt}/firmware"; then
				_LINUX_TMP_MOUNT="$tmp_mnt"
				SOURCE_DIR="${tmp_mnt}/firmware"
				return 0
			elif _has_fw_files "$tmp_mnt"; then
				_LINUX_TMP_MOUNT="$tmp_mnt"
				SOURCE_DIR="$tmp_mnt"
				return 0
			fi
			sudo umount "$tmp_mnt" 2>/dev/null || :
		fi
		rmdir "$tmp_mnt" 2>/dev/null || :
		return 1
	fi

	if _has_fw_files "$input"; then
		SOURCE_DIR="$input"
		return 0
	fi
	if _has_fw_files "${input}/firmware"; then
		SOURCE_DIR="${input}/firmware"
		return 0
	fi
	return 1
}

_find_efi_fw_linux() {
	if _has_fw_files "$SOURCE_DIR"; then
		return 0
	fi

	command -v lsblk &>/dev/null || return 1

	local esp_guid="c12a7328-f81f-11d2-ba4b-00a0c93ec93b"
	local dev parttype mnt
	local -a unmounted_efis=()

	while IFS= read -r line; do
		read -r dev parttype mnt <<< "$line"
		[[ "${parttype,,}" == "$esp_guid" ]] || continue
		if [[ -n "${mnt:-}" && -d "$mnt" ]]; then
			if _has_fw_files "${mnt}/firmware"; then
				SOURCE_DIR="${mnt}/firmware"
				return 0
			fi
		else
			unmounted_efis+=("$dev")
		fi
	done < <(lsblk -rno PATH,PARTTYPE,MOUNTPOINT 2>/dev/null)

	local tmp_mnt
	for dev in ${unmounted_efis[@]+"${unmounted_efis[@]}"}; do
		if [[ "$DRY_RUN" == true ]]; then
			_info "[dry-run] Would mount EFI partition ${dev} read-only to check for firmware."
			continue
		fi
		tmp_mnt=$(mktemp -d "${TMPDIR:-/tmp}/brcm_efi.XXXXXX")
		if sudo mount -o ro "$dev" "$tmp_mnt" 2>/dev/null; then
			if _has_fw_files "${tmp_mnt}/firmware"; then
				_LINUX_TMP_MOUNT="$tmp_mnt"
				SOURCE_DIR="${tmp_mnt}/firmware"
				_info "Found firmware on EFI partition ${dev} (mounted read-only)."
				return 0
			fi
			sudo umount "$tmp_mnt" 2>/dev/null || :
		fi
		rmdir "$tmp_mnt" 2>/dev/null || :
	done

	return 1
}

_verify_manifest() {
	local dir="$1"
	local manifest="${dir}/manifest.json"
	[[ -f "$manifest" ]] || return 0

	local macos_str
	macos_str=$(sed -n 's/.*"macos"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' "$manifest" | head -n 1)
	[[ -n "$macos_str" ]] && _info "Firmware source macOS: ${macos_str}"

	local sha_cmd=""
	if command -v sha256sum &>/dev/null; then
		sha_cmd="sha256sum"
	elif command -v shasum &>/dev/null; then
		sha_cmd="shasum -a 256"
	else
		_warn "No sha256 tool found; skipping manifest.json checksum verification."
		return 0
	fi

	local in_sha=false line name expected actual count=0
	while IFS= read -r line; do
		if [[ "$line" == *'"sha256"'* ]]; then
			in_sha=true
			continue
		fi
		if [[ "$in_sha" == true ]]; then
			[[ "$line" == *'}'* ]] && break
			if [[ "$line" =~ \"([^\"]+)\"[[:space:]]*:[[:space:]]*\"([0-9a-f]{64})\" ]]; then
				name="${BASH_REMATCH[1]}"
				expected="${BASH_REMATCH[2]}"
				if [[ ! -f "${dir}/${name}" ]]; then
					_warn "Manifest lists missing file: ${name}"
					continue
				fi
				actual=$($sha_cmd "${dir}/${name}" | awk '{print $1}')
				if [[ "$actual" != "$expected" ]]; then
					_error "Checksum mismatch for ${name} (expected ${expected}, got ${actual})."
				fi
				count=$(( count + 1 ))
			fi
		fi
	done < "$manifest"

	if (( count > 0 )); then
		_success "Verified ${count} firmware checksum(s) from manifest.json."
	fi
}

_build_manifest() {
	local macos_ver macos_build
	macos_ver="$(sw_vers -productVersion 2>/dev/null || echo "unknown")"
	macos_build="$(sw_vers -buildVersion 2>/dev/null || echo "unknown")"

	printf '{\n'
	printf '  "macos": "%s (%s)",\n' "$macos_ver" "$macos_build"
	printf '  "sha256": {\n'

	local first=true f name hash
	for f in "$@"; do
		[[ -f "$f" ]] || continue
		name="$(basename "$f")"
		[[ "$name" == "manifest.json" ]] && continue
		hash="$(shasum -a 256 "$f" | awk '{print $1}')"
		if [[ "$first" == true ]]; then
			first=false
		else
			printf ',\n'
		fi
		printf '    "%s": "%s"' "$name" "$hash"
	done

	printf '\n  }\n'
	printf '}\n'
}

_get_fw() {
	local bt_base="/usr/share/firmware/bluetooth"
	local wifi_files bt_chipset bt_files="" stage_dir
	_STAGE_DIR=""
	_TMP_MOUNT=""
	_MOUNTED_BY_US=false

	wifi_files=$(/usr/sbin/ioreg -l -w0 2>/dev/null | grep '"RequestedFiles"' | grep -oE '"[^"]+"' | tr -d '"' | grep -E '/([^/]+\.(trx|clmb|txcb)|P-[^/]+\.txt)$' | sed 's|^|/usr/share/firmware/wifi/|' | sort -u) || :
	bt_chipset=$(system_profiler SPBluetoothDataType 2>/dev/null | grep "Chipset:" | grep -oE 'BCM_?[0-9A-Z]+' | tr -d '_' | head -n 1) || :

	if [[ "$bt_chipset" == BCM4377* && -d "$bt_base" ]]; then
		bt_files=$(find "$bt_base" -maxdepth 1 -type f \( -iname "${bt_chipset}*.bin" -o -iname "${bt_chipset}*.ptb" \) | sort)
	fi

	echo "[Wi-Fi Firmware]"
	if [[ -n "$wifi_files" ]]; then
		echo "$wifi_files"
	else
		_warn "macOS did not report active Wi-Fi firmware in IORegistry. Enable Wi-Fi, reboot macOS, and retry."
	fi
	echo ""

	echo "[Bluetooth PCIe Firmware]"
	if [[ "$bt_chipset" != BCM4377* ]]; then
		_info "No PCIe Bluetooth in this Mac (${bt_chipset:-no chipset reported}), skipping Bluetooth firmware."
	elif [[ -n "$bt_files" ]]; then
		echo "$bt_files"
		if ! printf '%s\n' "$bt_files" | grep -q '\.ptb$'; then
			_warn "No Bluetooth PTB file was found; Bluetooth may stay off."
		fi
	else
		_info "No PCIe Bluetooth firmware found for ${bt_chipset}."
	fi

	if [[ "$DRY_RUN" == true ]]; then
		echo ""
		if [[ -z "$wifi_files" && -z "$bt_files" ]]; then
			_error "No firmware files could be gathered from macOS."
		fi
		local file_count=0 f
		if [[ -n "$wifi_files" ]]; then
			while IFS= read -r f; do
				[[ -n "$f" ]] && file_count=$(( file_count + 1 ))
			done <<< "$wifi_files"
		fi
		if [[ -n "$bt_files" ]]; then
			while IFS= read -r f; do
				[[ -n "$f" ]] && file_count=$(( file_count + 1 ))
			done <<< "$bt_files"
		fi
		local macos_ver macos_build
		macos_ver="$(sw_vers -productVersion 2>/dev/null || echo "unknown")"
		macos_build="$(sw_vers -buildVersion 2>/dev/null || echo "unknown")"
		_info "[dry-run] Would generate manifest.json (macOS ${macos_ver} (${macos_build}), ${file_count} files)."
		if [[ -n "${1:-}" ]]; then
			if [[ "$1" == /dev/* ]]; then
				[[ -b "$1" ]] || _error "Block device not found: $1"
				_info "[dry-run] Would copy firmware to EFI partition ($1:/firmware)."
			else
				_info "[dry-run] Would save firmware and manifest.json to: $1"
			fi
			return 0
		fi
		if _find_efi_dev; then
			_info "[dry-run] Detected ${EFI_KIND} EFI partition: /dev/${EFI_DEV}"
			_info "[dry-run] Would copy firmware to ${EFI_KIND} EFI partition (/dev/${EFI_DEV}:/firmware)."
		else
			_error "No EFI partition detected."
		fi
		return 0
	fi

	stage_dir=$(mktemp -d "${TMPDIR:-/tmp}/brcm_fw_stage.XXXXXX")
	_STAGE_DIR="$stage_dir"

	_cleanup_get_fw() {
		if [[ "${_MOUNTED_BY_US:-false}" == true && -n "${_TMP_MOUNT:-}" && -d "$_TMP_MOUNT" ]]; then
			sudo umount "$_TMP_MOUNT" 2>/dev/null || diskutil unmount "$_TMP_MOUNT" 2>/dev/null || :
			rmdir "$_TMP_MOUNT" 2>/dev/null || :
		fi
		if [[ -n "${_STAGE_DIR:-}" && -d "$_STAGE_DIR" ]]; then
			rm -rf "$_STAGE_DIR" 2>/dev/null || :
		fi
	}
	trap _cleanup_get_fw EXIT INT TERM

	if [[ -n "$wifi_files" ]]; then
		while IFS= read -r f; do
			[[ -n "$f" ]] && _copy_file_contents "$f" "$stage_dir/$(basename "$f")"
		done <<< "$wifi_files"
	fi

	if [[ -n "$bt_files" ]]; then
		while IFS= read -r f; do
			[[ -n "$f" ]] && _copy_file_contents "$f" "$stage_dir/$(basename "$f")"
		done <<< "$bt_files"
	fi

	local staged_count
	staged_count=$(find "$stage_dir" -type f | wc -l | tr -d ' ')
	if (( staged_count == 0 )); then
		_error "No firmware files could be gathered from macOS."
	fi

	if [[ -n "$wifi_files" ]]; then
		_validate_wl_files "$stage_dir"
	fi

	_build_manifest "$stage_dir"/* > "${stage_dir}/manifest.json"
	echo ""
	local saved_to_efi=false
	local efi_kind="" efi_dev=""

	if [[ -n "${1:-}" ]]; then
		if [[ "$1" == /dev/* ]]; then
			[[ -b "$1" ]] || _error "Block device not found: $1"
			efi_dev="${1#/dev/}"
			if [[ "$(_plist_value "/dev/${efi_dev}" Internal || :)" == "true" ]]; then
				efi_kind="internal"
			else
				efi_kind="external"
			fi
		else
			mkdir -p "$1"
			cp -R "$stage_dir"/* "$1/"
			_success "Firmware saved to: $1"
			_cleanup_get_fw
			trap - EXIT INT TERM
			return 0
		fi
	else
		if ! _find_efi_dev; then
			_error "No EFI partition detected."
		fi
		efi_kind="$EFI_KIND"
		efi_dev="$EFI_DEV"

		_info "Detected ${efi_kind} EFI partition: /dev/${efi_dev}"
		if ! _confirm "Write firmware and manifest.json to ${efi_kind} EFI partition (/dev/${efi_dev}:/firmware)?" Y; then
			_warn "Gathering aborted."
			_cleanup_get_fw
			trap - EXIT INT TERM
			return 0
		fi
	fi
	local existing_mount target_dir=""
	existing_mount=$(_plist_value "/dev/${efi_dev}" MountPoint || :)

	if [[ -n "$existing_mount" && -d "$existing_mount" ]]; then
		target_dir="${existing_mount}/firmware"
	else
		_TMP_MOUNT=$(mktemp -d "${TMPDIR:-/tmp}/efi_mount.XXXXXX")
		_info "Mounting /dev/${efi_dev}..."
		local _attempt
		for _attempt in 1 2 3; do
			if sudo mount -t msdos "/dev/${efi_dev}" "$_TMP_MOUNT" 2>/dev/null || sudo mount_msdos "/dev/${efi_dev}" "$_TMP_MOUNT" 2>/dev/null; then
				_MOUNTED_BY_US=true
				target_dir="${_TMP_MOUNT}/firmware"
				break
			fi
			sleep 2
		done
		if [[ -z "$target_dir" ]]; then
			_warn "Could not mount /dev/${efi_dev}."
			rmdir "$_TMP_MOUNT" 2>/dev/null || :
			_TMP_MOUNT=""
		fi
	fi

	if [[ -n "$target_dir" ]]; then
		local required_bytes=1048576 available_kib f
		for f in "$stage_dir"/*; do
			[[ -f "$f" ]] && required_bytes=$(( required_bytes + $(stat -f %z "$f") ))
		done
		available_kib=$(df -k "$(dirname "$target_dir")" | awk 'END {print $4}')
		if [[ ! "$available_kib" =~ ^[0-9]+$ || $(( available_kib * 1024 )) -lt $required_bytes ]]; then
			_error "Not enough free space on ${efi_kind} EFI partition (/dev/${efi_dev})."
		fi

		mkdir -p "$target_dir"
		for f in "$stage_dir"/*; do
			[[ -f "$f" ]] || continue
			cp "$f" "$target_dir/$(basename "$f")"
			cmp "$f" "$target_dir/$(basename "$f")" || _error "Verification failed for $(basename "$f")."
		done
		sync
		saved_to_efi=true

		if [[ "$_MOUNTED_BY_US" == true ]]; then
			_info "Unmounting temporary EFI mount point..."
			sudo umount "$_TMP_MOUNT" 2>/dev/null || diskutil unmount "$_TMP_MOUNT" 2>/dev/null || :
			rmdir "$_TMP_MOUNT" 2>/dev/null || :
			_TMP_MOUNT=""
			_MOUNTED_BY_US=false
		fi
	fi

	echo ""
	if [[ "$saved_to_efi" == true ]]; then
		_success "Firmware successfully copied directly to ${efi_kind} EFI partition (/dev/${efi_dev})."
	else
		_error "Could not write directly to the ${efi_kind} EFI partition (/dev/${efi_dev})."
	fi

	_cleanup_get_fw
	trap - EXIT INT TERM
}

_validate_wl_files() {
	local dir="$1"
	WL_TRX="$(_pick_one '.trx firmware' "${dir}"/*.trx)"
	WL_CLM="$(_pick_one '.clmb regulatory blob' "${dir}"/*.clmb)"
	WL_TXCAP="$(_pick_one '.txcb TxCap blob' "${dir}"/*.txcb)"
	WL_NVRAM="$(_pick_one 'P-*.txt NVRAM file' "${dir}"/P-*.txt)"

	WL_CLM_STEM="$(basename "${WL_CLM}" .clmb)"
	WL_TXCAP_STEM="$(basename "${WL_TXCAP}" .txcb)"
	local nvram_name
	nvram_name="$(basename "${WL_NVRAM}")"

	if [[ "${WL_CLM_STEM}" != "${WL_TXCAP_STEM}" ]]; then
		_error ".clmb and .txcb files do not use the same board name."
	fi

	if [[ "${nvram_name}" =~ ^P-([^_]+)_M-([^_]+)_V-([^_]+)__m-(.+)\.txt$ ]]; then
		local nvram_board="${BASH_REMATCH[1]}"
		WL_NVRAM_MODULE="${BASH_REMATCH[2]}"
		WL_NVRAM_VENDOR="${BASH_REMATCH[3]}"
		WL_NVRAM_VERSION="${BASH_REMATCH[4]}"
	else
		_error "Unexpected NVRAM filename: ${nvram_name}"
	fi

	if [[ "${nvram_board}" != "${WL_CLM_STEM}" ]]; then
		_error "NVRAM board name does not match .clmb/.txcb board name."
	fi

	WL_BOARD_BASE="$(basename "${WL_TRX}" .trx)"

	if [[ "${WL_CLM_STEM}" != "${WL_BOARD_BASE}" && "${WL_CLM_STEM}" != "${WL_BOARD_BASE}-"* ]]; then
		_error "Board name ${WL_CLM_STEM} does not extend the .trx board name ${WL_BOARD_BASE}."
	fi
}

_kernel_log() {
	if (( EUID == 0 )); then
		dmesg
	else
		sudo dmesg
	fi
}

_has_bcm4377() {
	local device vendor identifier
	for device in /sys/bus/pci/devices/*; do
		[[ -r "${device}/vendor" && -r "${device}/device" ]] || continue
		vendor=$(<"${device}/vendor")
		identifier=$(<"${device}/device")
		[[ "$vendor" == 0x14e4 && "$identifier" == 0x5fa0 ]] && return 0
	done
	return 1
}

_install_wl_fw() {
	[[ -d "$SOURCE_DIR" ]] || _error "Need to copy firmware from macOS first."

	_validate_wl_files "$SOURCE_DIR"

	local klog requested_bin prefix target_bin target_prefix
	klog="$(_kernel_log)"

	requested_bin="$(
		printf '%s\n' "$klog" |
		sed -n 's|.*Direct firmware load for \(brcm/brcmfmac[^ ]*\.apple,[^ ]*\.bin\) failed with error -2.*|\1|p' |
		head -n 1
	)" || :

	if [[ -z "${requested_bin}" ]]; then
		requested_bin="$(
			printf '%s\n' "$klog" |
			sed -n 's|.*Direct firmware load for \(brcm/brcmfmac[^ ]*\.bin\) failed with error -2.*|\1|p' |
			head -n 1
		)" || :
	fi

	if [[ -z "${requested_bin}" ]]; then
		prefix="$(
			printf '%s\n' "$klog" |
			sed -n 's|.*brcmf_fw_alloc_request: using \(brcm/brcmfmac[^ ]*-pcie\) for chip .*|\1|p' |
			head -n 1
		)" || :
		if [[ -n "${prefix}" ]]; then
			requested_bin="${prefix}.apple,${WL_BOARD_BASE}-${WL_NVRAM_MODULE}-${WL_NVRAM_VENDOR}-${WL_NVRAM_VERSION}.bin"
		fi
	fi

	if [[ -z "${requested_bin}" ]]; then
		_error "No missing brcmfmac .bin firmware request found in dmesg."
	fi

	target_bin="${requested_bin#brcm/}"

	if [[ "${requested_bin}" == "${target_bin}" ]]; then
		_error "Unexpected firmware path in dmesg: ${requested_bin}"
	fi

	local target_clm target_txcap target_nvram
	if [[ "${target_bin}" == brcmfmac*-pcie.apple,* ]]; then
		target_prefix="${target_bin%%.apple,*}"
		target_clm="${target_prefix}.apple,${WL_CLM_STEM}.clm_blob"
		target_txcap="${target_prefix}.apple,${WL_TXCAP_STEM}.txcap_blob"
		target_nvram="${target_prefix}.apple,${WL_BOARD_BASE}-${WL_NVRAM_MODULE}-${WL_NVRAM_VENDOR}-${WL_NVRAM_VERSION}.txt"
	elif [[ "${target_bin}" == brcmfmac*-pcie.bin ]]; then
		target_prefix="${target_bin%%.bin}"
		target_clm="${target_prefix}.clm_blob"
		target_txcap="${target_prefix}.txcap_blob"
		target_nvram="${target_prefix}.txt"
	else
		_error "Unexpected brcmfmac filename: ${target_bin}"
	fi

	echo "[Wi-Fi Firmware]"
	echo "  ${WL_TRX} -> ${DEST_DIR}/${target_bin}"
	echo "  ${WL_CLM} -> ${DEST_DIR}/${target_clm}"
	echo "  ${WL_TXCAP} -> ${DEST_DIR}/${target_txcap}"
	echo "  ${WL_NVRAM} -> ${DEST_DIR}/${target_nvram}"
	echo ""

	if [[ "$DRY_RUN" == true ]]; then
		_info "[dry-run] Skipping Wi-Fi firmware install and brcmfmac_wcc driver reload."
		return 0
	fi

	if ! _confirm "Install Wi-Fi firmware to ${DEST_DIR}?" Y; then
		_warn "Wi-Fi installation aborted."
		return 0
	fi

	sudo install -d -m 0755 "${DEST_DIR}"
	sudo install -m 0644 "${WL_TRX}" "${DEST_DIR}/${target_bin}"
	sudo install -m 0644 "${WL_CLM}" "${DEST_DIR}/${target_clm}"
	sudo install -m 0644 "${WL_TXCAP}" "${DEST_DIR}/${target_txcap}"
	sudo install -m 0644 "${WL_NVRAM}" "${DEST_DIR}/${target_nvram}"

	_info "Reloading brcmfmac..."
	if lsmod | grep -q '^brcmfmac '; then
		sudo modprobe -rv brcmfmac_wcc
	    sudo modprobe -rv brcmfmac
		sleep 5
	fi
	sudo modprobe -v brcmfmac
	sudo modprobe -v brcmfmac_wcc

	if command -v systemctl &>/dev/null; then
		local svc
		for svc in iwd wpa_supplicant; do
			if systemctl is-active --quiet "${svc}.service"; then
				_info "Restarting ${svc}..."
				sudo systemctl restart "${svc}.service"
			fi
		done
	fi
	_success "Wi-Fi firmware installed."
}

_install_bt_fw() {
	[[ -d "$SOURCE_DIR" ]] || _error "Need to copy firmware from macOS first."
	if ! _has_bcm4377; then
		_info "No BCM4377 Bluetooth PCIe function (14e4:5fa0) found, skipping Bluetooth firmware."
		return 0
	fi

	local klog
	klog="$(_kernel_log)"

	if printf '%s\n' "$klog" | grep -Fq 'unable to determine board type'; then
		local model
		model=$(cat /sys/class/dmi/id/product_name 2>/dev/null) || model="unknown"
		_warn "This Mac (${model}) is missing from the kernel Bluetooth board table."
		_error "hci_bcm4377 stops before asking for firmware; installing firmware cannot fix this."
	fi

	local name_re='^BCM([0-9]{4})([A-Z][0-9])_.*_PCIE_([^_]+)_MFG_([^_]+)_.*_PROD\.signed\.bin$'
	local -a bases=() bins=() ptbs=()
	local blob bin_name chip stepping board vendor vendor_suffix

	for blob in "$SOURCE_DIR"/BCM4377*_PROD.signed.bin; do
		[[ -s "$blob" ]] || continue
		bin_name="${blob##*/}"
		[[ "$bin_name" =~ $name_re ]] || continue
		chip="${BASH_REMATCH[1]}"
		stepping="${BASH_REMATCH[2]}"
		board="${BASH_REMATCH[3]}"
		vendor="${BASH_REMATCH[4]}"
		[[ "$chip" == 4377 ]] || continue

		case "$vendor" in
			GEN) vendor_suffix="" ;;
			MUR) vendor_suffix="-m" ;;
			USI) vendor_suffix="-u" ;;
			*) continue ;;
		esac

		local -a ptb_files=("${SOURCE_DIR}/BCM${chip}${stepping}__PCIE_${board}_MFG_${vendor}__PRODK_R_.ptb")
		(( ${#ptb_files[@]} == 1 )) && [[ -s "${ptb_files[0]}" ]] || continue

		bases+=("brcmbt${chip}${stepping,,}-apple,${board,,}${vendor_suffix}")
		bins+=("$blob")
		ptbs+=("${ptb_files[0]}")
	done

	(( ${#bases[@]} > 0 )) || _error "No usable BCM4377 firmware found in ${SOURCE_DIR}."

	local requested_line
	requested_line="$(
		printf '%s\n' "$klog" |
		sed -n "s|.*Unable to load firmware; tried '\(brcm/brcmbt[^']*\.bin\)' and '\(brcm/brcmbt[^']*\.bin\)'.*|\1 \2|p" |
		head -n 1
	)" || :

	local -a requested=() requested_bases=()
	if [[ -n "$requested_line" ]]; then
		read -r -a requested <<< "$requested_line"
		local req
		for req in "${requested[@]}"; do
			[[ "$req" == brcm/brcmbt4377*.bin ]] || _error "Unexpected Bluetooth firmware request: ${req}"
			req="${req#brcm/}"
			requested_bases+=("${req%.bin}")
		done
	fi

	local selected=-1 i base
	if (( ${#requested_bases[@]} > 0 )); then
		for i in "${!bases[@]}"; do
			for base in "${requested_bases[@]}"; do
				if [[ "${bases[i]}" == "$base" ]]; then
					selected=$i
					break 2
				fi
			done
		done
		if (( selected < 0 )); then
			(( ${#bases[@]} == 1 )) || _error "None of the Bluetooth blobs in ${SOURCE_DIR} match ${requested_bases[*]}."
			[[ "${bases[0]%%-apple,*}" == "${requested_bases[0]%%-apple,*}" ]] || \
				_error "The Bluetooth firmware in ${SOURCE_DIR} is for a different chip than ${requested_bases[0]}."
			_warn "${bins[0]##*/} does not match ${requested_bases[0]}; installing under the requested name."
			bases[0]="${requested_bases[0]}"
			selected=0
		fi
	else
		(( ${#bases[@]} == 1 )) || _error "hci_bcm4377 did not report a firmware request and ${SOURCE_DIR} holds ${#bases[@]} candidates."
		selected=0
	fi

	local target_base="${bases[selected]}"
	local bin_file="${bins[selected]}"
	local ptb_file="${ptbs[selected]}"
	local target_bin="${DEST_DIR}/${target_base}.bin"
	local target_ptb="${DEST_DIR}/${target_base}.ptb"

	echo "[Bluetooth PCIe Firmware]"
	echo "  ${bin_file} -> ${target_bin}"
	echo "  ${ptb_file} -> ${target_ptb}"
	echo ""

	if [[ "$DRY_RUN" == true ]]; then
		_info "[dry-run] Skipping Bluetooth firmware install and hci_bcm4377 driver reload."
		return 0
	fi

	if ! _confirm "Install Bluetooth firmware to ${DEST_DIR}?" Y; then
		_warn "Bluetooth installation aborted."
		return 0
	fi

	sudo install -d -m 0755 "$DEST_DIR"
	sudo install -m 0644 "$bin_file" "$target_bin"
	sudo install -m 0644 "$ptb_file" "$target_ptb"

	_info "Reloading hci_bcm4377 driver..."
	if lsmod | grep -q '^hci_bcm4377 '; then
		sudo modprobe -rv hci_bcm4377
		sleep 5
	fi
	sudo modprobe -v hci_bcm4377
	_success "Bluetooth firmware installed."
}
