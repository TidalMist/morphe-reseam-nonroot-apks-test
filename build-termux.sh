#!/usr/bin/env bash
set -euo pipefail

pr() { echo -e "\\033[0;32m[+] $1\\033[0m"; }
epr() { echo -e "\\033[0;31m[-] $1\\033[0m" >&2; }
ask() {
	local answer
	for ((n = 0; n < 3; n++)); do
		pr "$1"
		if read -r answer; then
			case "$answer" in y|Y) return 0 ;; n|N) return 1 ;; esac
		fi
		pr "Please answer y or n."
	done
	return 1
}
SCRIPT_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
cd "$SCRIPT_DIR"
if [ ! -f build.sh ] || [ ! -f utils.sh ]; then
	epr "Run build-termux.sh from a checked-out project containing build.sh and utils.sh."
	exit 1
fi
if ! command -v pkg >/dev/null 2>&1; then
	epr "Termux package manager 'pkg' was not found."
	exit 1
fi
if [ ! -f "$HOME/.rvmm_$(date '+%Y%m')" ]; then
	pr "Installing required Termux packages (without updating or replacing this repository)."
	pkg update -y
	pkg install -y openssl git wget curl jq openjdk-17 zip unzip coreutils findutils python
	: >"$HOME/.rvmm_$(date '+%Y%m')"
fi
if ! python3 -c 'import tomllib' >/dev/null 2>&1; then
	pr "Installing Python 3.11+ for ordered config parsing."
	pkg install -y python
fi
if [ "$(uname -m)" != x86_64 ]; then
	pr "Patch engines are detected from release bundle assets. Any enabled profile resolving to .reseam requires Linux x86_64 and must run in GitHub Actions on ubuntu-latest."
fi
if [ -z "${ANDROID_HOME:-${ANDROID_SDK_ROOT:-}}" ]; then
	pr "ANDROID_HOME/ANDROID_SDK_ROOT is not set. APK publication requires Android Build Tools (aapt2, zipalign, apksigner)."
fi
chmod +x build.sh
if ask "Open config.toml for customizations? [y/n]"; then
	command -v nano >/dev/null 2>&1 || pkg install -y nano
	nano config.toml
fi
if ! ask "Start building from this checkout? [y/n]"; then exit 0; fi
./build.sh
if [ ! -d build ] || [ -z "$(find build -maxdepth 1 -type f -print -quit)" ]; then
	epr "No build outputs were produced."
	exit 1
fi
pr "Requesting shared-storage permission."
termux-setup-storage
until [ -d "$HOME/storage/downloads" ]; do sleep 1; done
destination="$HOME/storage/downloads/morphe-reseam-nonroot-apks"
mkdir -p "$destination"
find build -maxdepth 1 -type f -exec cp -f -- {} "$destination/" \;
pr "Build outputs copied to /sdcard/Download/morphe-reseam-nonroot-apks."
