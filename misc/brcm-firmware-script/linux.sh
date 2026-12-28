distro=$(awk -F= '$1=="ID" { gsub(/"/, "", $2); print toupper(substr($2,1,1)) substr($2,2) }' /etc/os-release 2>/dev/null) || :
distro="${distro:-Linux}"
_info "Running on ${distro}, preparing to install firmware..."
_tip "Note: If you previously installed firmware via your package manager (e.g. 'apple-bcm-firmware'), please remove it first to avoid conflicts."
echo ""

if [[ "$DRY_RUN" == true ]]; then
	_info "Dry-run mode enabled: no files will be installed, EFI partitions mounted, or drivers reloaded."
	echo ""
fi

_check_conflicting_pkg
trap _cleanup_linux EXIT INT TERM

if (( ${#POSITIONAL_ARGS[@]} > 0 )); then
	if ! _resolve_linux_source "${POSITIONAL_ARGS[0]}"; then
		_warn "Firmware files not found in '${POSITIONAL_ARGS[0]}'."
		_error "Check the path or EFI partition and try again."
	fi
elif ! _find_efi_fw_linux; then
	_warn "Firmware files not found in '${SOURCE_DIR}', standard EFI paths, or any EFI System Partition."
	if [[ -t 0 ]]; then
		user_fw_path=""
		read -r -p "Enter firmware directory or EFI partition (/dev/...), or press Enter to abort: " user_fw_path
		if [[ -n "$user_fw_path" ]]; then
			if ! _resolve_linux_source "$user_fw_path"; then
				_error "Firmware files not found in '${user_fw_path}'."
			fi
		else
			_error "Need to copy firmware from macOS first."
		fi
	else
		_error "Need to copy firmware from macOS first."
	fi
fi

_info "Found firmware in: ${SOURCE_DIR}"
_verify_manifest "$SOURCE_DIR"
echo ""

_install_wl_fw
echo ""
_install_bt_fw

if [[ "$DRY_RUN" == true ]]; then
	_info "Dry run complete. No changes were made."
fi
