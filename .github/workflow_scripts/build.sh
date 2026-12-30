#!/usr/bin/env bash
set -e

source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

install_base() {
  pacman --sync --refresh --sysupgrade --noconfirm --needed base-devel git
}

disable_debug() {
  sed --in-place --regexp-extended '/^[[:space:]]*OPTIONS=/ s/(^|[[:space:](])debug\b/\1!debug/g' /etc/makepkg.conf
  echo "makepkg options: $(grep --extended-regexp '^[[:space:]]*OPTIONS=' /etc/makepkg.conf)"
}

grant_pacman() {
  echo "$user ALL=(root) NOPASSWD: /usr/bin/pacman" > "/etc/sudoers.d/$user"
  chmod 440 "/etc/sudoers.d/$user"
}

run_makepkg() {
  setup_repos_for_package "$1"
  makepkg_as_user "$1" --syncdeps --noconfirm --clean --cleanbuild --force
  makepkg_as_user "$1" --printsrcinfo > "$1/.SRCINFO"
}

build_unsigned() {
  local pkgdir="${1:?package directory required}"
  step setup_repos
  step install_base
  step disable_debug
  step create_user
  step grant_pacman
  step run_makepkg "$pkgdir"
}

build_unsigned "$@"
