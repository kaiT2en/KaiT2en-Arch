_info "Running on macOS, preparing to gather firmware..."
_tip "Tip: For best results, ensure macOS is up to date before gathering to obtain the latest firmware."
echo ""

if [[ "$DRY_RUN" == true ]]; then
	_info "Dry-run mode enabled: no files will be copied or partitions mounted."
	echo ""
fi

_get_fw ${POSITIONAL_ARGS[@]+"${POSITIONAL_ARGS[@]}"}
