#!/bin/bash
# Installs Dombay on a Mac. Run it with:
#
#   curl -fsSL https://raw.githubusercontent.com/dombayj/wine-launcher/main/install.sh | bash
#
# It uses only the tools that come with macOS (bash 3.2, curl, ditto, codesign). It never uses sudo and
# touches only Dombay.app, never your data in ~/Library/Application Support/Dombay.
#
# Everything is inside functions and main is called on the last line, so a script that was only
# half downloaded does nothing.
#
# Environment variables, for testing only:
#   DOMBAY_ZIP_URL      where to download the zip (also allows file:// and http://127.0.0.1)
#   DOMBAY_INSTALL_DIR  the folder to install into
#   DOMBAY_NO_OPEN      if set to anything, do not open the app at the end

set -euo pipefail

DEFAULT_ZIP_URL="https://github.com/dombayj/wine-launcher/releases/latest/download/Dombay.zip"

# Removed at exit, whatever happens.
WORK_DIR=""
STAGE_DIR=""
OLD_DIR=""

say() {
  printf '%s\n' "$*"
}

die() {
  printf '\nDombay was not installed: %s\n' "$*" >&2
  exit 1
}

cleanup() {
  if [ -n "$WORK_DIR" ] && [ -d "$WORK_DIR" ]; then
    rm -rf "$WORK_DIR"
  fi
  if [ -n "$STAGE_DIR" ] && [ -e "$STAGE_DIR" ]; then
    rm -rf "$STAGE_DIR"
  fi
}

have_terminal() {
  ( : < /dev/tty ) 2> /dev/null
}

check_mac() {
  if [ "$(uname -s)" != "Darwin" ]; then
    die "Dombay is for Macs only."
  fi
  # hw.optional.arm64 is 1 on an Apple chip, even when this shell runs under Rosetta.
  local arm
  arm="$(sysctl -n hw.optional.arm64 2> /dev/null || true)"
  if [ "$arm" != "1" ]; then
    die "Dombay needs a Mac with an Apple chip (M1 or newer). This Mac has an Intel chip."
  fi
  local version major
  version="$(sw_vers -productVersion 2> /dev/null || true)"
  major="${version%%.*}"
  case "$major" in
    ''|*[!0-9]*) die "Could not read the macOS version." ;;
  esac
  if [ "$major" -lt 15 ]; then
    die "Dombay needs macOS 15 or later. This Mac has macOS $version. Update macOS in System Settings first."
  fi
}

check_rosetta() {
  if /usr/bin/arch -x86_64 /usr/bin/true > /dev/null 2>&1; then
    return 0
  fi
  say ""
  say "Dombay runs Windows programs with Wine, which needs Rosetta 2. Rosetta is free and comes from Apple."
  say "This Mac does not have it yet."
  if ! have_terminal; then
    say ""
    say "Install it by pasting this command into the Terminal app, then run the Dombay command again:"
    say "  softwareupdate --install-rosetta"
    exit 1
  fi
  say "Apple will show you its licence. Read it, and type 'agree' only if you accept it."
  printf 'Install Rosetta now? [y/N] '
  local answer=""
  read -r answer < /dev/tty || answer=""
  case "$answer" in
    y|Y|yes|YES|Yes) ;;
    *)
      say ""
      say "Not installed. To install it yourself, paste this into the Terminal app, then run the Dombay command again:"
      say "  softwareupdate --install-rosetta"
      exit 1
      ;;
  esac
  if ! /usr/sbin/softwareupdate --install-rosetta < /dev/tty; then
    say ""
    say "Rosetta was not installed. Paste this into the Terminal app to try again, then run the Dombay command again:"
    say "  softwareupdate --install-rosetta"
    exit 1
  fi
  if ! /usr/bin/arch -x86_64 /usr/bin/true > /dev/null 2>&1; then
    say ""
    say "Rosetta still does not work. Paste this into the Terminal app, then run the Dombay command again:"
    say "  softwareupdate --install-rosetta"
    exit 1
  fi
}

# Prints the zip URL to use. Only https, unless the testing override says otherwise.
zip_url() {
  local url="${DOMBAY_ZIP_URL:-}"
  if [ -z "$url" ]; then
    printf '%s' "$DEFAULT_ZIP_URL"
    return 0
  fi
  case "$url" in
    https://*|file://*) ;;
    http://127.0.0.1|http://127.0.0.1/*|http://127.0.0.1:*) ;;
    *) die "DOMBAY_ZIP_URL must start with https://, file:// or http://127.0.0.1." ;;
  esac
  printf '%s' "$url"
}

# Prints the folder to install into.
install_dir() {
  local dir
  if [ -n "${DOMBAY_INSTALL_DIR:-}" ]; then
    dir="$DOMBAY_INSTALL_DIR"
    mkdir -p "$dir" 2> /dev/null || true
    [ -d "$dir" ] && [ -w "$dir" ] || die "Cannot write to $dir."
  elif [ -d /Applications ] && [ -w /Applications ]; then
    dir="/Applications"
  else
    dir="$HOME/Applications"
    mkdir -p "$dir" 2> /dev/null || true
    [ -d "$dir" ] && [ -w "$dir" ] || die "Cannot write to /Applications or to $dir."
  fi
  printf '%s' "$dir"
}

# True if the Dombay inside this folder is running.
dombay_is_running() {
  local exe="$1/Dombay.app/Contents/MacOS/Dombay"
  local line
  while IFS= read -r line; do
    case "$line" in
      "$exe"|"$exe "*) return 0 ;;
    esac
  done < <(ps -axww -o command= 2> /dev/null || true)
  return 1
}

refuse_if_running() {
  if dombay_is_running "$1"; then
    say ""
    say "Dombay is running. Quit it (Dombay menu > Quit Dombay), then run the same command again."
    say "Nothing was changed."
    exit 1
  fi
}

download() {
  local url="$1" out="$2"
  local protos="=https"
  if [ -n "${DOMBAY_ZIP_URL:-}" ]; then
    protos="=https,file,http"
  fi
  local quiet="-sS"
  if [ -t 2 ]; then
    quiet="--progress-bar"
  fi
  say "Downloading Dombay..."
  if ! curl -fL "$quiet" --proto "$protos" --proto-redir "=https" --retry 2 -o "$out" "$url"; then
    die "the download failed. Check your internet connection and try again."
  fi
  [ -s "$out" ] || die "the download was empty."
}

verify_app() {
  codesign --verify --strict --deep "$1" > /dev/null 2>&1
}

# Prints the path of Dombay.app inside the unpacked folder.
find_app() {
  local found
  found="$(find "$1" -maxdepth 2 -name Dombay.app -type d -print 2> /dev/null | head -n 1 || true)"
  printf '%s' "$found"
}

# Copies the new app next to the old one, swaps them, and keeps the old one if anything fails.
install_app() {
  local new_app="$1" dir="$2"
  local target="$dir/Dombay.app"
  STAGE_DIR="$dir/.Dombay-new.$$"
  OLD_DIR="$dir/.Dombay-old.$$"
  rm -rf "$STAGE_DIR"
  if ! ditto "$new_app" "$STAGE_DIR"; then
    die "could not copy the app into $dir. Nothing was changed."
  fi
  if ! verify_app "$STAGE_DIR"; then
    die "the copied app did not pass the signature check. Nothing was changed."
  fi
  if [ -e "$target" ] || [ -L "$target" ]; then
    if ! mv "$target" "$OLD_DIR"; then
      die "could not move the old Dombay aside. Nothing was changed."
    fi
    if ! mv "$STAGE_DIR" "$target"; then
      mv "$OLD_DIR" "$target" || true
      die "could not put the new Dombay in place. The old one was kept."
    fi
    if ! rm -rf "$OLD_DIR"; then
      say "Note: could not remove the old copy at $OLD_DIR. You can delete it yourself."
    fi
  else
    mv "$STAGE_DIR" "$target" || die "could not put Dombay in $dir."
  fi
  STAGE_DIR=""
  OLD_DIR=""
}

main() {
  trap cleanup EXIT

  say "Installing Dombay"
  check_mac
  check_rosetta

  local url dir target
  url="$(zip_url)"
  dir="$(install_dir)"
  target="$dir/Dombay.app"
  refuse_if_running "$dir"

  WORK_DIR="$(mktemp -d "${TMPDIR:-/tmp}/dombay-install.XXXXXX")" || die "could not make a temporary folder."
  download "$url" "$WORK_DIR/Dombay.zip"

  mkdir "$WORK_DIR/unpacked"
  ditto -x -k "$WORK_DIR/Dombay.zip" "$WORK_DIR/unpacked" || die "the download is not a valid zip file."
  local app
  app="$(find_app "$WORK_DIR/unpacked")"
  [ -n "$app" ] || die "the download does not contain Dombay.app."
  verify_app "$app" || die "the downloaded app did not pass the signature check (codesign), so it was not installed."

  refuse_if_running "$dir"
  install_app "$app" "$dir"

  say ""
  say "Dombay is installed at: $target"
  if xattr -p com.apple.quarantine "$target" > /dev/null 2>&1; then
    say "Note: macOS marked this app as downloaded from the internet, so it may ask you to confirm the first start."
  else
    say "The app has no download quarantine flag, so macOS should open it without a warning."
  fi

  say ""
  say "About your Steam account: Dombay replaces one of Steam's own files (steamwebhelper.exe)."
  say "Valve has not approved this. We know of no bans for it, so the risk is low but not zero."

  if [ -z "${DOMBAY_NO_OPEN:-}" ]; then
    say ""
    say "Opening Dombay..."
    open "$target" || say "Could not open it. Open Dombay from $dir yourself."
  fi
}

main
