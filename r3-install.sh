#!/usr/bin/env bash
# Installs r3v3rs3 from a LOCAL release archive and runs it as a systemd service.
# No GitHub download, no Docker installation.
#
#   sudo bash r3-install.sh --local ./r3-server-aarch64-unknown-linux-gnu.tar.xz \
#        --webui 127.0.0.1:46492 --password 'your-password'
#   sudo bash r3-install.sh --uninstall [--purge]
set -euo pipefail

BIN="/usr/local/bin/r3-server"
CLI_BIN="/usr/local/bin/r3"
CONFIG_DIR="/etc/r3v3rs3"
LOG_DIR="/var/log/r3v3rs3"
UNIT="/etc/systemd/system/r3-server.service"
DEFAULT_WEBUI="127.0.0.1:46492"

webui=""
password=""
local_pkg=""
uninstall=false
purge=false

usage() {
	cat <<EOF
Usage: r3-install.sh --local PATH [--webui ADDR] [--password PASSWORD]
       r3-install.sh --uninstall [--purge]

  --local PATH       Local archive to install. Must be named
                     r3-server-<target>.tar.xz or r3v3rs3-<target>.tar.xz.
  --webui ADDR       Admin WebUI listen address, e.g. 127.0.0.1:46492.
                     Default: $DEFAULT_WEBUI
  --password PASS    Admin password for the account created on a fresh install.
                     If omitted, a random password is generated and printed.
  --uninstall        Stop and remove the service and binaries.
  --purge            With --uninstall, also delete $CONFIG_DIR and $LOG_DIR.
EOF
}

die() { echo "error: $*" >&2; exit 1; }
info() { echo "==> $*"; }
warn() { echo "warning: $*" >&2; }

parse_args() {
	while [ $# -gt 0 ]; do
		case "$1" in
		--local)
			[ $# -ge 2 ] || die "--local needs a value"
			local_pkg="$2"; shift 2 ;;
		--webui)
			[ $# -ge 2 ] || die "--webui needs a value"
			webui="$2"; shift 2 ;;
		--password)
			[ $# -ge 2 ] || die "--password needs a value"
			password="$2"; shift 2 ;;
		--uninstall)
			uninstall=true; shift ;;
		--purge)
			purge=true; shift ;;
		-h|--help)
			usage; exit 0 ;;
		*) die "unknown option: $1" ;;
		esac
	done
	if [ "$uninstall" = true ]; then
		[ -z "$local_pkg" ] || die "--local cannot be used with --uninstall"
		[ -z "$webui" ] || die "--webui cannot be used with --uninstall"
		[ -z "$password" ] || die "--password cannot be used with --uninstall"
	else
		[ "$purge" = false ] || die "--purge needs --uninstall"
		[ -n "$local_pkg" ] || die "--local PATH is required"
	fi
}

check_system() {
	[ "$(id -u)" -eq 0 ] || die "run the script as root"
	[ "$(uname -s)" = "Linux" ] || die "r3v3rs3 supports only Linux"
	[ -d /run/systemd/system ] || die "systemd is not running on this system"
	local tool
	for tool in tar xz sha256sum systemctl; do
		command -v "$tool" >/dev/null || die "$tool is required"
	done
}

detect_target() {
	local arch
	case "$(uname -m)" in
	x86_64|amd64) arch=x86_64 ;;
	aarch64|arm64) arch=aarch64 ;;
	*) die "no release binary exists for $(uname -m); use x86_64 or aarch64" ;;
	esac
	if ls /lib/ld-musl-*.so.1 >/dev/null 2>&1; then
		die "this system uses musl libc; build r3v3rs3 from source with cargo instead"
	fi
	echo "$arch-unknown-linux-gnu"
}

choose_webui() {
	if [ -z "$webui" ]; then
		webui="$DEFAULT_WEBUI"
	fi
	[[ "$webui" =~ ^([0-9.]+|\[[0-9a-fA-F:.]+\]):([0-9]+)$ ]] \
		|| die "the WebUI address must be IP:PORT, for example $DEFAULT_WEBUI"
	local port=${BASH_REMATCH[2]}
	[ "$port" -ge 1 ] && [ "$port" -le 65535 ] || die "the WebUI port must be between 1 and 65535"
}

generate_password() {
	local raw
	raw=$(head -c 48 /dev/urandom | base64 | tr -d '/+=')
	printf '%s' "${raw:0:24}"
}

install_from_local() {
	local pkg=$1 target=$2
	[ -f "$pkg" ] || die "local package not found: $pkg"

	local base
	base=$(basename "$pkg")
	case "$base" in
	r3-server-"$target".tar.xz | r3v3rs3-"$target".tar.xz) ;;
	*) die "local package name '$base' does not match target '$target' (expected r3-server-$target.tar.xz or r3v3rs3-$target.tar.xz)" ;;
	esac

	local digest_file=""
	for candidate in "$pkg.sha256" "$pkg.digest"; do
		if [ -f "$candidate" ]; then digest_file="$candidate"; break; fi
	done
	if [ -n "$digest_file" ]; then
		info "Verifying $base with $digest_file"
		sha256sum -c --quiet "$digest_file" || die "sha256 checksum failed for $pkg"
	else
		warn "no checksum file ($pkg.sha256 or $pkg.digest) found; skipping verification"
	fi

	local tmp
	tmp=$(mktemp -d)
	trap "rm -rf '$tmp'" EXIT

	if tar -tf "$pkg" | grep -q "r3-server"; then
		tar -xJf "$pkg" -C "$tmp" r3-server
		install -m 0755 "$tmp/r3-server" "$BIN.new"
	else
		tar -xJf "$pkg" -C "$tmp" r3v3rs3
		install -m 0755 "$tmp/r3v3rs3" "$BIN.new"
	fi

	mv -f "$BIN.new" "$BIN"
	ln -sf "$BIN" "/usr/local/bin/r3v3rs3"
	"$BIN" --help >/dev/null || die "$BIN does not start on this system; the release needs a newer glibc"
	installed_tag="local"
}

create_admin() {
	if [ -s "$CONFIG_DIR/r3v3rs3.db" ] || [ -f "$CONFIG_DIR/accounts.toml" ] || [ -f "$CONFIG_DIR/accounts.toml.migrated" ]; then
		return
	fi
	if [ -z "$password" ]; then
		password=$(generate_password)
	fi
	if ! printf '%s\n' "$password" | R3V3RS3_PASSWORD="$password" "$BIN" add-user --config-dir "$CONFIG_DIR" admin; then
		die "cannot create the admin account"
	fi
	account_created=true
}

create_service_user() {
	if ! id -u r3v3rs3 >/dev/null 2>&1; then
		useradd --system --no-create-home --user-group --shell /usr/sbin/nologin r3v3rs3 2>/dev/null || \
		useradd --system --no-create-home --user-group --shell /bin/false r3v3rs3 2>/dev/null || \
		adduser -S -D -H -s /sbin/nologin r3v3rs3 2>/dev/null || true
	fi
	chown -R r3v3rs3:r3v3rs3 "$CONFIG_DIR" "$LOG_DIR" 2>/dev/null || true
}

write_unit() {
	cat >"$UNIT" <<EOF
[Unit]
Description=r3-server reverse proxy
Documentation=https://r3v3rs3.keremgok.tr/
Wants=network-online.target
After=network-online.target

[Service]
Type=notify
NotifyAccess=main
User=r3v3rs3
Group=r3v3rs3
AmbientCapabilities=CAP_NET_BIND_SERVICE CAP_NET_ADMIN
CapabilityBoundingSet=CAP_NET_BIND_SERVICE CAP_NET_ADMIN
NoNewPrivileges=true
ProtectSystem=strict
ProtectHome=true
PrivateTmp=true
ProtectKernelTunables=true
ProtectControlGroups=true
ReadWritePaths=$CONFIG_DIR $LOG_DIR $(dirname "$BIN")
Environment=R3V3RS3_CONFIG_DIR=$CONFIG_DIR
Environment=R3V3RS3_LOG_DIR=$LOG_DIR
Environment=R3V3RS3_WEBUI=$webui
Environment=MALLOC_ARENA_MAX=2
ExecStart=$BIN start
ExecReload=/bin/kill -USR2 \$MAINPID
KillSignal=SIGINT
Restart=on-failure
RestartSec=5
LimitNOFILE=1048576

[Install]
WantedBy=multi-user.target
EOF
}

wait_for_webui() {
	local host=${webui%:*} port=${webui##*:} attempt
	case "$host" in
	0.0.0.0) host="127.0.0.1" ;;
	"[::]") host="[::1]" ;;
	esac
	for attempt in $(seq 1 30); do
		if curl -fs -o /dev/null "http://$host:$port/" 2>/dev/null; then
			return
		fi
		sleep 1
	done
	systemctl --no-pager status r3-server || true
	journalctl --no-pager -u r3-server -n 50 || true
	die "the server did not start within $attempt seconds"
}

do_uninstall() {
	info "Stopping and disabling r3-server"
	systemctl disable --now r3-server 2>/dev/null || true

	if [ -f "$UNIT" ]; then
		info "Removing $UNIT"
		rm -f "$UNIT"
	fi
	systemctl daemon-reload 2>/dev/null || true
	systemctl reset-failed r3-server 2>/dev/null || true

	info "Removing binaries"
	rm -f "$BIN" "$CLI_BIN" "/usr/local/bin/r3v3rs3" "/usr/local/bin/r3v3rs3-cli"
	rm -f "${BIN}.new"

	if [ "$purge" = true ]; then
		info "Purging $CONFIG_DIR and $LOG_DIR"
		rm -rf "$CONFIG_DIR" "$LOG_DIR"
		if id -u r3v3rs3 >/dev/null 2>&1; then
			info "Removing service user r3v3rs3"
			userdel r3v3rs3 2>/dev/null || true
			groupdel r3v3rs3 2>/dev/null || true
		fi
	else
		info "Keeping $CONFIG_DIR and $LOG_DIR (use --purge to delete them)"
	fi

	cat <<EOF

r3-server has been uninstalled.
EOF
}

main() {
	parse_args "$@"
	check_system
	if [ "$uninstall" = true ]; then
		do_uninstall
		return
	fi
	local target
	target=$(detect_target)
	choose_webui
	install_from_local "$local_pkg" "$target"

	install -d -m 0700 "$CONFIG_DIR"
	install -d -m 0750 "$LOG_DIR"
	create_admin
	create_service_user

	write_unit
	systemctl daemon-reload
	systemctl enable r3-server >/dev/null 2>&1
	systemctl restart r3-server
	wait_for_webui
	create_admin

	local webui_line="http://$webui/"
	cat <<EOF

r3-server $installed_tag is running.

  WebUI:    $webui_line
  Server:   $BIN
  Config:   $CONFIG_DIR
  Logs:     $LOG_DIR and journalctl -u r3-server
  Service:  systemctl status|restart|stop r3-server
  Add user: $BIN add-user --config-dir $CONFIG_DIR <name>
EOF
	if [ "$account_created" = true ]; then
		cat <<EOF

  Admin:    admin
  Password: $password

  The script printed the password only here. Store it in a password manager now.
EOF
	fi
	cat <<EOF

Run the script again with the new archive to upgrade.
EOF
}

installed_tag=""
account_created=false
main "$@"