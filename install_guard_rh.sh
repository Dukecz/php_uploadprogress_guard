#!/usr/bin/env bash
# install_guard_rh.sh: install, update or remove hp_uploadprogress_guard on RHEL/Fedora PHP
#
#   sudo ./install_guard_rh.sh                    the PHP selected by `php` plus all Remi PHP versions
#   sudo ./install_guard_rh.sh --php php --php php56
#   sudo ./install_guard_rh.sh --ref <tag|commit> install exactly the revision you audited (default: main)
#   sudo ./install_guard_rh.sh --online           download even when run from an unpacked release bundle
#   sudo ./install_guard_rh.sh --reload           also reload PHP-FPM and Apache (after a config test)
#   sudo ./install_guard_rh.sh --remove [--reload]
#
# Re-running updates the module and keeps an existing ini (and so any mode / allow_ips you set).
# Without --reload, running PHP-FPM / Apache processes pick up changes on their next reload.
# Read this script before running it as root.

set -euo pipefail

REPO_RAW="https://raw.githubusercontent.com/HOSTED-POWER/php_uploadprogress_guard"
NAME="hp_uploadprogress_guard"
REF="main"
REF_SET=0
ONLINE=0
RELOAD=0
REMOVE=0
BINS=()
VERSIONS=()
EXTDIRS=()
INIDIRS=()
SELECTORS=()

die() { echo "ERROR: $*" >&2; exit 1; }
usage() { sed -n '2,12p' "$0" | sed 's/^# \{0,1\}//'; exit "${1:-0}"; }

while [ $# -gt 0 ]; do
	case "$1" in
		--php) [ $# -ge 2 ] || usage 1; SELECTORS+=("$2"); shift 2 ;;
		--ref) [ $# -ge 2 ] || usage 1; REF="$2"; REF_SET=1; shift 2 ;;
		--online) ONLINE=1; shift ;;
		--reload) RELOAD=1; shift ;;
		--remove) REMOVE=1; shift ;;
		-h|--help) usage 0 ;;
		*) echo "unknown option: $1" >&2; usage 1 ;;
	esac
done

[ "$(id -u)" -eq 0 ] || die "run as root (sudo $0 ...)"

add_binary() {
	local php="$1" required="${2:-0}" resolved existing version extdir inidir
	[ -x "$php" ] || return 0
	resolved=$(readlink -f "$php")
	for existing in "${BINS[@]}"; do
		[ "$existing" = "$resolved" ] && return 0
	done
	version=$("$resolved" -n -r 'echo PHP_MAJOR_VERSION, ".", PHP_MINOR_VERSION;' 2>/dev/null) \
		|| die "cannot query PHP version from $resolved"
	case "$version" in
		5.4|5.5|5.6|7.0|7.1|7.2|7.3|7.4|8.0|8.1|8.2|8.3|8.4|8.5) ;;
		*)
			if [ "$required" -eq 1 ]; then die "PHP $version: no prebuilt module for this version (5.4 to 8.5)"; fi
			return 0
			;;
	esac
	extdir=$("$resolved" -n -r 'echo PHP_EXTENSION_DIR;' 2>/dev/null) \
		|| die "cannot query extension_dir from $resolved"
	inidir=$(LC_ALL=C "$resolved" --ini 2>/dev/null | sed -n 's/^Scan for additional .ini files in: *//p' | head -n1)
	if [ -z "$inidir" ] || [ "$inidir" = "(none)" ] || [ ! -d "$inidir" ]; then
		die "cannot find a PHP ini scan directory for $resolved"
	fi
	[ -d "$extdir" ] || die "extension directory $extdir missing for $resolved"
	BINS+=("$resolved")
	VERSIONS+=("$version")
	EXTDIRS+=("$extdir")
	INIDIRS+=("$inidir")
}

main_php=$(command -v php || true)
MAIN_PHP=""
if [ -n "$main_php" ]; then
	MAIN_PHP=$(readlink -f "$main_php")
	add_binary "$MAIN_PHP" 1
fi
for php in /opt/remi/php*/root/usr/bin/php; do
	[ -x "$php" ] || continue
	add_binary "$php"
done
[ ${#BINS[@]} -gt 0 ] || die "no supported PHP installation found (PHP 5.4 to 8.5)"

if [ ${#SELECTORS[@]} -gt 0 ]; then
	selected_bins=()
	selected_versions=()
	selected_extdirs=()
	selected_inidirs=()
	for selector in "${SELECTORS[@]}"; do
		case "$selector" in
			php)
				[ -n "$MAIN_PHP" ] || die "no PHP CLI found on PATH for --php php"
				candidate="$MAIN_PHP"
				;;
			php[0-9][0-9])
				candidate="/opt/remi/$selector/root/usr/bin/php"
				[ -x "$candidate" ] || die "no Remi PHP installation found for --php $selector"
				candidate=$(readlink -f "$candidate")
				;;
			*) die "invalid --php selector '$selector' (use php or a Remi name such as php56)" ;;
		esac
		found=0
		for i in "${!BINS[@]}"; do
			[ "${BINS[$i]}" = "$candidate" ] || continue
			found=1
			already=0
			for selected in "${selected_bins[@]}"; do [ "$selected" = "$candidate" ] && already=1; done
			if [ "$already" -eq 0 ]; then
				selected_bins+=("${BINS[$i]}")
				selected_versions+=("${VERSIONS[$i]}")
				selected_extdirs+=("${EXTDIRS[$i]}")
				selected_inidirs+=("${INIDIRS[$i]}")
			fi
		done
		[ "$found" -eq 1 ] || die "no supported PHP installation found for --php $selector"
	done
	BINS=("${selected_bins[@]}")
	VERSIONS=("${selected_versions[@]}")
	EXTDIRS=("${selected_extdirs[@]}")
	INIDIRS=("${selected_inidirs[@]}")
fi

fpm_binary() {
	case "$1" in
		/opt/remi/php[0-9][0-9]/root/usr/bin/php)
			echo "${1%/bin/php}/sbin/php-fpm" ;;
		*)
			command -v php-fpm 2>/dev/null || true ;;
	esac
}
fpm_service() {
	case "$1" in
		/opt/remi/php[0-9][0-9]/root/usr/bin/php)
			local digits
			digits=$(basename "$(dirname "$(dirname "$(dirname "$(dirname "$1")")")")")
			echo "$digits-php-fpm" ;;
		*) echo "php-fpm" ;;
	esac
}

reload_services() {
	local i php fpm service
	FAILED=0
	for i in "${!BINS[@]}"; do
		php="${BINS[$i]}"
		fpm=$(fpm_binary "$php")
		if [ -z "$fpm" ] || [ ! -x "$fpm" ]; then continue; fi
		service=$(fpm_service "$php")
		if ! command -v systemctl >/dev/null 2>&1 || ! systemctl is-active --quiet "$service"; then
			echo "  $service is not running, nothing to reload"
			continue
		fi
		if ! "$fpm" -t >/dev/null 2>&1; then
			echo "  NOT reloading $service: $fpm -t reports a configuration error"
			FAILED=1
		elif systemctl reload "$service"; then echo "  reloaded $service"
		else echo "  NOT reloading $service: systemctl reload failed"; FAILED=1; fi
	done
	if command -v httpd >/dev/null 2>&1 && command -v systemctl >/dev/null 2>&1 \
			&& systemctl is-active --quiet httpd && httpd -M 2>/dev/null | grep -qiE '(^|[[:space:]])php[^[:space:]]*_module'; then
		if ! httpd -t >/dev/null 2>&1; then
			echo "  NOT reloading httpd: httpd -t reports a configuration error"
			FAILED=1
		elif systemctl reload httpd; then echo "  reloaded httpd (mod_php)"
		else echo "  NOT reloading httpd: systemctl reload failed"; FAILED=1; fi
	fi
}

print_reload_hint() {
	local i fpm
	echo "Active for the CLI now. Reload running PHP-FPM / Apache processes to activate it:"
	for i in "${!BINS[@]}"; do
		fpm=$(fpm_binary "${BINS[$i]}")
		if [ -n "$fpm" ] && [ -x "$fpm" ]; then echo "  systemctl reload $(fpm_service "${BINS[$i]}")"; fi
	done
	if command -v httpd >/dev/null 2>&1 && httpd -M 2>/dev/null | grep -qiE '(^|[[:space:]])php[^[:space:]]*_module'; then
		echo "  systemctl reload httpd"
	fi
	echo "(or re-run with --reload). Check on the site itself: phpinfo() shows the $NAME block."
}

if [ "$REMOVE" -eq 1 ]; then
	for i in "${!BINS[@]}"; do
		rm -f "${INIDIRS[$i]}/20-$NAME.ini" "${EXTDIRS[$i]}/$NAME.so"
		echo "PHP ${VERSIONS[$i]} (${BINS[$i]}): removed"
	done
	if [ "$RELOAD" -eq 1 ]; then reload_services; else
		echo "Running PHP-FPM / Apache processes keep the module until their next reload."
		FAILED=0
	fi
	exit "$FAILED"
fi

case "$(uname -m)" in
	x86_64|amd64) SUFFIX="" ;;
	aarch64|arm64) SUFFIX="-aarch64" ;;
	*) die "no prebuilt module for $(uname -m) (x86_64 and aarch64 only); build from source, see the README" ;;
esac

WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT
# An unpacked release bundle has linux/, ini/ and SHA256SUMS next to this script: use those files.
HERE=$(cd "$(dirname "$0")" && pwd)
BUNDLE=""
if [ "$ONLINE" -eq 0 ] && [ "$REF_SET" -eq 0 ] && [ -d "$HERE/linux" ] && [ -d "$HERE/ini" ] && [ -f "$HERE/SHA256SUMS" ]; then
	BUNDLE="$HERE"
fi
fetch() { # fetch <repo path> <local file>
	if [ -n "$BUNDLE" ]; then
		case "$1" in
			dist/SHA256SUMS) sed -n 's#^\([0-9a-f]\{64\}\)  linux/#\1  #p' "$BUNDLE/SHA256SUMS" > "$2"; [ -s "$2" ] ;;
			dist/*) cp "$BUNDLE/linux/${1#dist/}" "$2" ;;
			ansible/mods-available-*) cp "$BUNDLE/ini/${1#ansible/}" "$2" ;;
			*) return 1 ;;
		esac
		return
	fi
	if command -v curl >/dev/null 2>&1; then curl -fsSL "$REPO_RAW/$REF/$1" -o "$2"
	elif command -v wget >/dev/null 2>&1; then wget -qO "$2" "$REPO_RAW/$REF/$1"
	else die "need curl or wget"; fi
}
fetch dist/SHA256SUMS "$WORK/SHA256SUMS" || die "cannot download dist/SHA256SUMS at ref '$REF'"
fetch ansible/mods-available-$NAME.ini "$WORK/$NAME.ini" || die "cannot download the ini at ref '$REF'"
if [ -n "$BUNDLE" ]; then echo "Source: release bundle $BUNDLE ($(uname -m))"; else echo "Source: $REPO_RAW/$REF ($(uname -m))"; fi

FAILED=0
INSTALLED=0
for i in "${!BINS[@]}"; do
	php="${BINS[$i]}"
	v="${VERSIONS[$i]}"
	extdir="${EXTDIRS[$i]}"
	inidir="${INIDIRS[$i]}"
	file="$NAME-$v$SUFFIX.so"
	if ! fetch "dist/$file" "$WORK/$file"; then echo "PHP $v ($php): cannot download dist/$file at ref '$REF', skipped"; FAILED=1; continue; fi
	if ! (cd "$WORK" && grep " $file\$" SHA256SUMS | sha256sum -c --quiet - >/dev/null 2>&1); then
		echo "PHP $v ($php): checksum of $file does not match dist/SHA256SUMS, skipped (nothing changed)"; FAILED=1; continue
	fi
	new="$extdir/.$NAME.so.new"
	install -m 0644 "$WORK/$file" "$new"
	if ! out=$("$php" -n -d "extension=$new" --ri "$NAME" 2>&1) || ! printf '%s\n' "$out" | grep -q '^version =>'; then
		rm -f "$new"
		echo "PHP $v ($php): $file does not load into $php, skipped (nothing changed):"
		printf '%s\n' "$out" | grep -m2 -iE 'warning|error|unable' | sed 's/^/    /' || true
		FAILED=1; continue
	fi
	mv -f "$new" "$extdir/$NAME.so"
	ini="$inidir/20-$NAME.ini"
	if [ -f "$ini" ]; then note="ini kept"; else install -m 0644 "$WORK/$NAME.ini" "$ini"; note="ini installed"; fi
	got=$("$php" --ri "$NAME" 2>/dev/null | sed -n 's/^version => //p')
	[ -n "$got" ] || { echo "PHP $v ($php): installed but not loaded by the CLI, check $ini"; FAILED=1; continue; }
	echo "PHP $v ($php): $NAME $got installed ($note: $ini)"
	INSTALLED=$((INSTALLED + 1))
done
if [ "$INSTALLED" -eq 0 ]; then echo "Nothing installed."; exit 1; fi
if [ "$RELOAD" -eq 1 ]; then reload_services; else print_reload_hint; fi
exit "$FAILED"
