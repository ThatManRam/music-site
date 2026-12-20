#!/usr/bin/env bash
# One-shot installer for the kiosk + music site on a Debian/Ubuntu machine.
#
#   sudo ./install.sh [options]
#
# Options:
#   --music-paths A:B     Colon-separated host music dirs (default: <repo>/music)
#   --vpn-pool DIR        Directory of Proton *.tcp.ovpn / *.udp.ovpn profiles.
#                         Enables the VPN, kill switch and VPN self-healing.
#   --vpn-auth FILE       Proton OpenVPN credentials (user line, password line).
#   --iface NAME          Network interface for the kill switch (default: auto)
#   --lan CIDR            LAN subnet allowed past the kill switch (default: auto)
#   --no-kiosk            Only install the Dockerised music site
#   --no-music            Only install the kiosk
#   --no-desktop          Don't install XFCE (the normal-user desktop)
#   --remote              Remote view/control of the kiosk screen from your
#                         Tailscale devices (x11vnc + noVNC via tailscale serve)
#   --help
#
# Idempotent: safe to re-run to update files.
set -euo pipefail

REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
KIOSK_DIR="$REPO/kiosk"
KIOSK_USER="kiosk"   # hard-coded in the session wrapper and watcher scripts

MUSIC_PATHS=""
VPN_POOL=""
VPN_AUTH=""
NET_IFACE=""
LAN_SUBNET=""
DO_KIOSK=1
DO_MUSIC=1
DO_DESKTOP=1
DO_REMOTE=0

log()  { printf '\n\033[1;32m==> %s\033[0m\n' "$*"; }
warn() { printf '\033[1;33mWARNING: %s\033[0m\n' "$*" >&2; }
die()  { printf '\033[1;31mERROR: %s\033[0m\n' "$*" >&2; exit 1; }

while [ $# -gt 0 ]; do
    case "$1" in
        --music-paths) MUSIC_PATHS="${2:?}"; shift 2 ;;
        --vpn-pool)    VPN_POOL="${2:?}"; shift 2 ;;
        --vpn-auth)    VPN_AUTH="${2:?}"; shift 2 ;;
        --iface)       NET_IFACE="${2:?}"; shift 2 ;;
        --lan)         LAN_SUBNET="${2:?}"; shift 2 ;;
        --no-kiosk)    DO_KIOSK=0; shift ;;
        --no-music)    DO_MUSIC=0; shift ;;
        --no-desktop)  DO_DESKTOP=0; shift ;;
        --remote)      DO_REMOTE=1; shift ;;
        --help|-h)     sed -n '2,/^# Idempotent/p' "$0"; exit 0 ;;
        *) die "Unknown option: $1" ;;
    esac
done

[ "$(id -u)" -eq 0 ] || die "Run as root: sudo ./install.sh"
command -v apt-get >/dev/null || die "Only apt-based systems (Debian/Ubuntu/Raspberry Pi OS) are supported."

# The user that owns/runs the music site (whoever invoked sudo).
APP_USER="${SUDO_USER:-root}"
APP_UID="$(id -u "$APP_USER")"
APP_GID="$(id -g "$APP_USER")"

if [ -n "$VPN_POOL" ] || [ -n "$VPN_AUTH" ]; then
    [ -d "$VPN_POOL" ] || die "--vpn-pool must be a directory of .ovpn profiles"
    [ -f "$VPN_AUTH" ] || die "--vpn-auth must be the credentials file"
    ENABLE_VPN=1
else
    ENABLE_VPN=0
fi

export DEBIAN_FRONTEND=noninteractive

# Credentials can be supplied via the environment for unattended runs:
#   MUSIC_USERNAME, MUSIC_PASSWORD (music site login), KIOSK_PASSWORD (kiosk login)
ensure_kiosk_user() {
    if ! id "$KIOSK_USER" >/dev/null 2>&1; then
        adduser --disabled-password --gecos "" "$KIOSK_USER"
        if [ -n "${KIOSK_PASSWORD:-}" ]; then
            echo "$KIOSK_USER:$KIOSK_PASSWORD" | chpasswd
        elif [ "$DO_KIOSK" -eq 1 ] && [ -t 0 ]; then
            echo "Set a password for the kiosk login:"
            passwd "$KIOSK_USER"
        elif [ "$DO_KIOSK" -eq 1 ]; then
            warn "No KIOSK_PASSWORD given; set one with: sudo passwd $KIOSK_USER"
        fi
    fi
}

# ---------------------------------------------------------------------------
# Music site (Docker)
# ---------------------------------------------------------------------------
install_music() {
    log "Installing Docker"
    apt-get update -qq
    apt-get install -y -qq docker.io curl ca-certificates openssl
    # Compose v2: package name differs between Debian and Ubuntu.
    if ! docker compose version >/dev/null 2>&1 && ! command -v docker-compose >/dev/null; then
        apt-get install -y -qq docker-compose-v2 2>/dev/null \
            || apt-get install -y -qq docker-compose-plugin 2>/dev/null \
            || apt-get install -y -qq docker-compose
    fi
    systemctl enable --now docker
    [ "$APP_USER" = root ] || usermod -aG docker "$APP_USER"

    local compose
    if docker compose version >/dev/null 2>&1; then
        compose="$(command -v docker) compose"
    else
        compose="$(command -v docker-compose)"
    fi

    log "Configuring music site in $REPO"
    cd "$REPO"

    local paths="${MUSIC_PATHS:-$REPO/music}"
    # Run as the kiosk user so yt-dlp can read its Firefox cookies; the
    # app user's group grants write access to the music dirs and state.
    ensure_kiosk_user
    local KIOSK_UID; KIOSK_UID="$(id -u "$KIOSK_USER")"
    local volumes="      - ./state:/data/state"
    # Firefox keeps its profile in a different place for deb/ESR vs snap builds.
    # Pre-create both (owned by kiosk) so docker doesn't create them as root.
    local rel
    for rel in .config/mozilla/firefox snap/firefox/common/.mozilla/firefox; do
        runuser -u "$KIOSK_USER" -- mkdir -p "/home/$KIOSK_USER/$rel"
        volumes+=$'\n'"      - /home/$KIOSK_USER/$rel:/home/app/$rel:ro"
    done
    local p
    IFS=: read -ra _paths <<<"$paths"
    for p in "${_paths[@]}"; do
        mkdir -p "$p"
        chown "$APP_UID:$APP_GID" "$p" 2>/dev/null || true; chmod g+rwxs "$p" 2>/dev/null || true
        volumes+=$'\n'"      - $p:$p"
    done
    mkdir -p state
    chown "$APP_UID:$APP_GID" state; chmod -R g+rwX state

    # Host networking: the VPN kill switch drops traffic on docker's bridge,
    # which would make published ports unreachable.
    cat > docker-compose.override.yml <<EOF
services:
  music:
    user: "$KIOSK_UID:$KIOSK_UID"
    group_add: ["$APP_GID"]
    network_mode: host
    ports: !reset []
    environment:
      HOME: /home/app
      MUSIC_PATHS: "$paths"
    volumes: !override
$volumes
EOF

    if [ ! -f .env ]; then
        log "Creating .env (choose the music site login)"
        local user pass hash
        user="${MUSIC_USERNAME:-}"
        pass="${MUSIC_PASSWORD:-}"
        if [ -z "$pass" ]; then
            [ -t 0 ] || die "No terminal: set MUSIC_USERNAME and MUSIC_PASSWORD, or run interactively."
            read -rp "Music site username [user]: " user
            while :; do
                read -rsp "Music site password: " pass; echo
                [ -n "$pass" ] && break
            done
        fi
        user="${user:-user}"
        cp .env.example .env
        # Placeholder hash so the compose file validates; replaced below.
        sed -i -E \
            -e "s|^MUSIC_APP_USERNAME=.*|MUSIC_APP_USERNAME=\"$user\"|" \
            -e "s|^MUSIC_APP_SECRET_KEY=.*|MUSIC_APP_SECRET_KEY='$(openssl rand -hex 32)'|" \
            -e "s|^MUSIC_APP_PASSWORD_HASH=.*|MUSIC_APP_PASSWORD_HASH='x'|" \
            -e "/^MUSIC_(STATE_DIR|PATHS|DENO_PATH)=/d" \
            .env
        log "Building image"
        $compose build
        hash="$(MUSIC_PW="$pass" $compose run --rm --no-deps -T -e MUSIC_PW \
            --entrypoint python music -c \
            'import os;from werkzeug.security import generate_password_hash as g;print(g(os.environ["MUSIC_PW"]))')"
        hash="$(printf '%s' "$hash" | tail -n1 | tr -d '\r')"
        # Single quotes stop compose from expanding the '$' in the hash.
        sed -i "s|^MUSIC_APP_PASSWORD_HASH=.*|MUSIC_APP_PASSWORD_HASH='$hash'|" .env
        chown "$APP_UID:$APP_GID" .env
        chmod 600 .env
    else
        log "Building image"
        $compose build
    fi

    # Wait for external drives to mount before starting, so docker never binds
    # an empty mount point and writes music to the root disk instead.
    local mount_dirs=""
    for p in "${_paths[@]}"; do
        case "$p" in "$REPO"/*) ;; *) mount_dirs+=" $p" ;; esac
    done
    local mount_line=""
    [ -n "$mount_dirs" ] && mount_line="RequiresMountsFor=${mount_dirs# }"

    log "Installing music-site.service"
    cat > /etc/systemd/system/music-site.service <<EOF
[Unit]
Description=Music Site (Docker)
Requires=docker.service
After=docker.service network-online.target
Wants=network-online.target
$mount_line

[Service]
Type=simple
WorkingDirectory=$REPO
ExecStart=$compose up --remove-orphans
ExecStop=$compose down
Restart=on-failure
RestartSec=5

[Install]
WantedBy=multi-user.target
EOF
    systemctl daemon-reload
    systemctl enable music-site
    systemctl restart music-site
}

# ---------------------------------------------------------------------------
# Kiosk
# ---------------------------------------------------------------------------
detect_network() {
    if [ -z "$NET_IFACE" ]; then
        NET_IFACE="$(ip -4 route show default | awk '{for(i=1;i<NF;i++) if($i=="dev"){print $(i+1); exit}}')"
    fi
    [ -n "$NET_IFACE" ] || die "Could not detect the network interface; pass --iface."
    if [ -z "$LAN_SUBNET" ]; then
        LAN_SUBNET="$(ip -4 route show dev "$NET_IFACE" scope link | awk '{print $1; exit}')"
    fi
    [ -n "$LAN_SUBNET" ] || die "Could not detect the LAN subnet; pass --lan."
    echo "Network interface: $NET_IFACE, LAN: $LAN_SUBNET"
}

install_kiosk() {
    [ -d "$KIOSK_DIR" ] || die "Missing $KIOSK_DIR"

    log "Installing kiosk packages"
    local pkgs=(lightdm xserver-xorg xinit firefox-esr matchbox-window-manager xprintidle x11-xserver-utils x11-utils python3 python3-gi python3-gi-cairo gir1.2-gtk-3.0 gir1.2-lightdm-1 systemd)
    # Debian ships firefox-esr; Raspberry Pi OS/Ubuntu may ship firefox.
    local esr_candidate
    esr_candidate="$(apt-cache policy firefox-esr 2>/dev/null | awk '/Candidate:/ {print $2}')"
    if [ -z "$esr_candidate" ] || [ "$esr_candidate" = "(none)" ]; then
        pkgs=("${pkgs[@]/firefox-esr/firefox}")
    fi
    [ "$DO_DESKTOP" -eq 1 ] && pkgs+=(xfce4)
    [ "$ENABLE_VPN" -eq 1 ] && pkgs+=(openvpn nftables iputils-ping)
    [ "$DO_REMOTE" -eq 1 ] && pkgs+=(x11vnc novnc websockify)
    apt-get update -qq
    apt-get install -y -qq "${pkgs[@]}"

    log "Creating $KIOSK_USER user"
    ensure_kiosk_user
    usermod -aG audio,video "$KIOSK_USER"

    log "Installing kiosk files"
    install -d /usr/local/sbin /usr/local/libexec /usr/local/share/kiosk /etc/firefox/policies /etc/lightdm/lightdm.conf.d
    install -m 755 "$KIOSK_DIR"/sbin/*              /usr/local/sbin/
    install -m 755 "$KIOSK_DIR"/libexec/*           /usr/local/libexec/
    install -m 644 "$KIOSK_DIR"/share/kiosk_portal.html /usr/local/share/kiosk/
    # The portal shares the music site's galaxy backdrop.
    install -m 644 "$REPO"/static/galaxy.gif /usr/local/share/kiosk/
    # Keep an existing (possibly customised) site list on re-runs.
    [ -f /usr/local/share/kiosk/sites.json ] || install -m 644 "$KIOSK_DIR"/share/sites.json /usr/local/share/kiosk/
    install -m 644 "$KIOSK_DIR"/firefox/policies.json /etc/firefox/policies/policies.json
    # Default to an X11 session; Ubuntu's default session is Wayland-only.
    local x_session=lightdm-xsession
    [ -f /usr/share/xsessions/xfce.desktop ] && x_session=xfce
    sed "s|__X_SESSION__|$x_session|" "$KIOSK_DIR"/etc/50-kiosk.conf > /etc/lightdm/lightdm.conf.d/50-kiosk.conf
    # Animated heat-wave login screen. It falls back to the stock GTK greeter, so only enable it where that exists.
    if [ -e /usr/share/xgreeters/lightdm-gtk-greeter.desktop ]; then
        install -d /usr/local/share/kiosk/greeter
        install -m 644 "$KIOSK_DIR"/etc/kiosk-greeter.desktop /usr/share/xgreeters/kiosk-greeter.desktop
        install -m 644 "$KIOSK_DIR"/share/greeter/heatwave.* /usr/local/share/kiosk/greeter/
        install -m 644 "$KIOSK_DIR"/etc/lightdm-gtk-greeter.conf /etc/lightdm/lightdm-gtk-greeter.conf
        install -m 644 "$KIOSK_DIR"/etc/51-kiosk-greeter.conf /etc/lightdm/lightdm.conf.d/51-kiosk-greeter.conf
    fi
    # Keep the machine awake: no blanking at the login screen, no suspend/hibernate.
    install -m 644 "$KIOSK_DIR"/etc/52-kiosk-no-blank.conf /etc/lightdm/lightdm.conf.d/52-kiosk-no-blank.conf
    install -d /etc/systemd/logind.conf.d
    install -m 644 "$KIOSK_DIR"/etc/kiosk-logind-no-sleep.conf /etc/systemd/logind.conf.d/50-kiosk-no-sleep.conf
    # Never stop retrying Wi-Fi; kiosk-net-watchdog handles what NetworkManager can't.
    if [ -d /etc/NetworkManager/conf.d ]; then
        install -m 644 "$KIOSK_DIR"/etc/kiosk-networkmanager.conf /etc/NetworkManager/conf.d/kiosk-wifi.conf
        systemctl reload NetworkManager 2>/dev/null || true
    fi
    # Forget a previously remembered (e.g. Wayland) session for the kiosk user.
    sed -i "s|^XSession=.*|XSession=$x_session|" /var/lib/AccountsService/users/"$KIOSK_USER" 2>/dev/null || true
    sed -i "s|^Session=.*|Session=$x_session|" /home/"$KIOSK_USER"/.dmrc 2>/dev/null || true

    # Firefox policies directory differs when Firefox is the ESR build.
    if [ -d /usr/lib/firefox-esr ]; then
        install -d /usr/lib/firefox-esr/distribution
        install -m 644 "$KIOSK_DIR"/firefox/policies.json /usr/lib/firefox-esr/distribution/policies.json
    fi

    # Session wrapper must run firefox-esr if that is what is installed.
    if ! command -v firefox >/dev/null && command -v firefox-esr >/dev/null; then
        sed -i 's|^\(\s*\)firefox -kiosk|\1firefox-esr -kiosk|' /usr/local/sbin/lightdm-session-wrapper
    fi

    # Replaced by kiosk-maintenance (updates + reboot on the same schedule).
    if [ -e /etc/systemd/system/kiosk-firefox-restart.timer ]; then
        systemctl disable --now kiosk-firefox-restart.timer 2>/dev/null || true
        rm -f /etc/systemd/system/kiosk-firefox-restart.{service,timer} /usr/local/sbin/kiosk-firefox-restart
    fi

    local units=(kiosk-web.service kiosk-session-watch.service kiosk-logout.path
                 kiosk-logout.service kiosk-maintenance.service kiosk-maintenance.timer
                 kiosk-net-watchdog.service kiosk-net-watchdog.timer)
    if [ "$ENABLE_VPN" -eq 1 ]; then
        units+=(kiosk-vpn-status.service kiosk-vpn-status.timer kiosk-vpn-switch.service
                kiosk-vpn-switch.path kiosk-vpn-heal.service)
    fi
    [ "$DO_REMOTE" -eq 1 ] && units+=(kiosk-vnc.service kiosk-novnc.service)
    local u
    for u in "${units[@]}"; do
        install -m 644 "$KIOSK_DIR/systemd/$u" /etc/systemd/system/"$u"
    done
    if [ "$ENABLE_VPN" -eq 1 ]; then
        install -d /etc/systemd/system/kiosk-vpn-status.service.d
        install -m 644 "$KIOSK_DIR/systemd/kiosk-vpn-status-quiet.conf" \
            /etc/systemd/system/kiosk-vpn-status.service.d/quiet.conf
        install -d /etc/systemd/system/openvpn-client@proton.service.d
        install -m 644 "$KIOSK_DIR/systemd/openvpn-restart.conf" \
            /etc/systemd/system/openvpn-client@proton.service.d/restart.conf
    fi

    if [ "$ENABLE_VPN" -eq 1 ]; then
        log "Configuring VPN and kill switch"
        detect_network
        install -d -m 700 /etc/openvpn/proton-pool /etc/openvpn/client
        cp "$VPN_POOL"/*.ovpn /etc/openvpn/proton-pool/
        install -m 600 "$VPN_AUTH" /etc/openvpn/client/proton.auth
        sed -e "s|__NET_IFACE__|$NET_IFACE|g" -e "s|__LAN_SUBNET__|$LAN_SUBNET|g" \
            "$KIOSK_DIR/etc/nftables.conf.template" > /etc/nftables.conf
        chmod 755 /etc/nftables.conf
        systemctl enable nftables
        # Load rules now (before picking a server, which fills the sets).
        nft -f /etc/nftables.conf
        /usr/local/sbin/select-proton-vpn random
        # Persist the chosen server so the kill switch still allows the VPN
        # handshake after a reboot (the sets are otherwise empty at boot).
        { printf '#!/usr/sbin/nft -f\ntable inet vpn_killswitch\ndelete table inet vpn_killswitch\n\n'
          nft list table inet vpn_killswitch; } > /etc/nftables.conf
        systemctl enable openvpn-client@proton.service
        systemctl restart openvpn-client@proton.service
    else
        warn "No --vpn-pool/--vpn-auth given: VPN, kill switch and VPN status are NOT installed."
    fi

    log "Enabling services"
    systemctl daemon-reload
    systemctl mask sleep.target suspend.target hibernate.target hybrid-sleep.target suspend-then-hibernate.target
    systemctl kill -s HUP systemd-logind 2>/dev/null || true
    echo /usr/sbin/lightdm > /etc/X11/default-display-manager
    if systemctl is-enabled gdm3 >/dev/null 2>&1; then systemctl disable gdm3; fi
    systemctl enable --force lightdm
    systemctl set-default graphical.target
    local enable=(kiosk-web.service kiosk-session-watch.service kiosk-logout.path kiosk-maintenance.timer
                  kiosk-net-watchdog.timer)
    [ "$ENABLE_VPN" -eq 1 ] && enable+=(kiosk-vpn-status.timer kiosk-vpn-switch.path)
    systemctl enable --now "${enable[@]}"

    [ "$DO_REMOTE" -eq 1 ] && install_remote

    echo "Kiosk installed. Reboot to start the graphical login: sudo reboot"
}

# ---------------------------------------------------------------------------
# Remote view of the kiosk screen (Tailscale only)
# ---------------------------------------------------------------------------
install_remote() {
    log "Configuring remote view"
    # noVNC plus our landing page; websockify serves this directory.
    local web=/usr/local/share/kiosk-remote f
    install -d "$web"
    for f in /usr/share/novnc/*; do
        [ "$(basename "$f")" = index.html ] && continue
        ln -sfn "$f" "$web/"
    done
    rm -f "$web/index.html"
    install -m 644 "$KIOSK_DIR"/share/remote/index.html "$web/index.html"

    if [ ! -f /etc/kiosk-remote/passwd ]; then
        echo "Remote view passwords (show again with: sudo kiosk-remote-passwd --show):"
        /usr/local/sbin/kiosk-remote-passwd
    fi
    systemctl enable kiosk-vnc.service kiosk-novnc.service
    systemctl restart kiosk-vnc.service kiosk-novnc.service

    # VNC and websockify listen on 127.0.0.1 only; tailscale serve publishes the
    # viewer over HTTPS to your tailnet (never the LAN or the internet).
    if command -v tailscale >/dev/null && tailscale status >/dev/null 2>&1 \
        && timeout 30 tailscale serve --bg --https=8443 http://127.0.0.1:6080 >/dev/null; then
        local host
        host="$(tailscale status --json | python3 -c 'import json,sys; print(json.load(sys.stdin)["Self"]["DNSName"].rstrip("."))')"
        echo "Remote view: https://$host:8443/"
    else
        warn "Tailscale is not connected (or HTTPS certificates are off). After 'tailscale up', run:"
        warn "  sudo tailscale serve --bg --https=8443 http://127.0.0.1:6080"
    fi
}

[ "$DO_MUSIC" -eq 1 ] && install_music
[ "$DO_KIOSK" -eq 1 ] && install_kiosk

log "Done."
if [ "$DO_MUSIC" -eq 1 ]; then
    echo "Music site: http://$(hostname -I | awk '{print $1}'):5000"
fi
