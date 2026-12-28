distro=$(awk -F= '$1=="ID" { gsub(/"/, "", $2); print toupper(substr($2,1,1)) substr($2,2) }' /etc/os-release 2>/dev/null); distro="${distro:-Linux}"
_info "Running on ${distro}, preparing to install firmware..."
_tip "Note: If you previously installed firmware via your package manager (e.g. 'apple-bcm-firmware'), please remove it first to avoid conflicts."
echo ""

if [[ "$DRY_RUN" == true ]]; then
	_info "Dry-run mode enabled: no files will be installed or drivers reloaded."
	echo ""
fi

_check_conflicting_pkg

if (( ${#POSITIONAL_ARGS[@]} > 0 )); then
	SOURCE_DIR="${POSITIONAL_ARGS[0]}"
fi

if [[ ! -d "$SOURCE_DIR" ]] || ! find "$SOURCE_DIR" -maxdepth 1 \( -name '*.trx' -o -name '*.bin' \) 2>/dev/null | grep -q .; then
	_warn "Firmware files not found in '${SOURCE_DIR}' or EFI boot directories (/boot/firmware, /boot/efi/firmware, /efi/firmware)."
	_error "Need to copy firmware from macOS first."
fi

_info "Found firmware in: ${SOURCE_DIR}"
_verify_manifest "$SOURCE_DIR"
echo ""

_install_wl_fw
echo ""
_install_bt_fw

if [[ "$DRY_RUN" == true ]]; then
	_success "Dry run complete. No changes were made."
fi
