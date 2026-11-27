#!/usr/bin/env bash
# chmod 700 pangolin-manager.sh
# ./pangolin-manager.sh
set -Eeuo pipefail
umask 077

# ==========================================
# PANGOLIN KONFIGURATION
# ==========================================

INSTALL="CLI"       # CLI, NEWT oder NONE
REMOVE="NEWT"       # CLI, NEWT oder NONE
REMOVE_CONFIRM_DEFAULT="YES" # YES oder NO: Standard bei Enter, Abfrage bleibt

NAS_SYSTEMD_FIX="YES" # YES: NAS mit altem systemd (z.B. 219), NO: Ubuntu/Debian

SITE_ID="xxxxxxxxxxxxxxxxxxxxx"
SITE_SECRET="xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx"
PANGOLIN_ENDPOINT="https://pangolin.de"

SITE_PORT="50191"        # 1-65535, leer = Standard

# ==========================================
# DOCKER KONFIGURATION
# ==========================================

DOCKER_INTEGRATION="YES"  # YES oder NO
DOCKER_SOCKET="unix:///var/run/docker.sock"

# ==========================================
# SYSTEMPFADE
# ==========================================

CLI_SERVICE="pangolin-site"
NEWT_SERVICE="newt"

CLI_UNIT="/etc/systemd/system/pangolin-site.service"
NEWT_UNIT="/etc/systemd/system/newt.service"

CLI_DIR="/etc/pangolin-site"
NEWT_DIR="/etc/newt"

CLI_ENV="$CLI_DIR/site.env"
NEWT_ENV="$NEWT_DIR/newt.env"

CLI_RUNNER="/usr/local/sbin/pangolin-site-run"

OLD_SERVICE=""
OLD_ACTIVE=0
NEW_STARTED=0

# ==========================================
# MELDUNGEN
# ==========================================

info() {
    printf '[INFO] %s\n' "$*"
}

warn() {
    printf '[WARN] %s\n' "$*" >&2
}

die() {
    printf '[ERROR] %s\n' "$*" >&2
    exit 1
}

# ==========================================
# GRUNDPRÜFUNGEN
# ==========================================

[ "$(id -u)" -eq 0 ] ||
    die "Bitte als root ausführen."

command -v systemctl >/dev/null ||
    die "systemctl fehlt."

[ -d /run/systemd/system ] ||
    die "System verwendet kein systemd."

case "$NAS_SYSTEMD_FIX" in
    YES|NO) ;;
    *) die "NAS_SYSTEMD_FIX muss YES oder NO sein." ;;
esac

if [ "$NAS_SYSTEMD_FIX" = "NO" ]; then
    command -v apt-get >/dev/null ||
        die "apt-get fehlt. Für NAS NAS_SYSTEMD_FIX=YES setzen."
fi

case "$INSTALL" in
    CLI|NEWT|NONE) ;;
    *) die "INSTALL ungültig." ;;
esac

case "$REMOVE" in
    CLI|NEWT|NONE) ;;
    *) die "REMOVE ungültig." ;;
esac

case "$REMOVE_CONFIRM_DEFAULT" in
    YES|NO) ;;
    *) die "REMOVE_CONFIRM_DEFAULT muss YES oder NO sein." ;;
esac

case "$DOCKER_INTEGRATION" in
    YES|NO) ;;
    *) die "DOCKER_INTEGRATION ungültig." ;;
esac

if [ "$INSTALL" != "NONE" ]; then
    [ "$INSTALL" != "$REMOVE" ] ||
        die "INSTALL und REMOVE dürfen nicht gleich sein."

    [ -n "$SITE_ID" ] ||
        die "SITE_ID fehlt."

    [ -n "$SITE_SECRET" ] ||
        die "SITE_SECRET fehlt."

    [ -n "$PANGOLIN_ENDPOINT" ] ||
        die "Endpoint fehlt."

    if [[ "$SITE_ID" == *xxxxxxxx* ]] ||
       [[ "$SITE_SECRET" == *xxxxxxxx* ]]; then
        die "Bitte echte Zugangsdaten eintragen."
    fi

    # Site-Port prüfen
    if [ -n "$SITE_PORT" ]; then
        [[ "$SITE_PORT" =~ ^[0-9]+$ ]] ||
            die "SITE_PORT ist keine Zahl."

        (( 10#$SITE_PORT >= 1 &&
           10#$SITE_PORT <= 65535 )) ||
            die "SITE_PORT außerhalb 1-65535."
    fi
fi

# ==========================================
# PAKETE
# ==========================================

install_dependencies() {
    if ! command -v curl >/dev/null ||
       [ ! -d /etc/ssl/certs ]; then

        if [ "$NAS_SYSTEMD_FIX" = "YES" ]; then
            die "Bitte curl und CA-Zertifikate über die NAS-Paketverwaltung installieren."
        fi

        info "Installiere Grundpakete ..."

        apt-get update
        DEBIAN_FRONTEND=noninteractive \
            apt-get install -y \
            curl ca-certificates
    fi
}

# ==========================================
# SYSTEMD
# ==========================================

running() {
    systemctl is-active --quiet "$1"
}

unit_exists() {
    systemctl cat "$1.service" >/dev/null 2>&1
}

disable_service() {
    local service="$1"

    if [ "$NAS_SYSTEMD_FIX" = "YES" ]; then
        # Alte NAS-systemd-Versionen unterstützen --now nicht.
        systemctl stop "$service" 2>/dev/null || true
        systemctl disable "$service" 2>/dev/null || true
    else
        systemctl disable --now "$service" 2>/dev/null || true
    fi
}

stop_old() {
    local service="$1"

    if running "$service"; then
        OLD_SERVICE="$service"
        OLD_ACTIVE=1

        info "Stoppe $service ..."
        systemctl stop "$service"
    fi
}

start_service() {
    local service="$1"

    systemctl daemon-reload
    systemctl enable "$service"

    if running "$service"; then
        systemctl restart "$service"
    else
        systemctl start "$service"
    fi

    sleep 5

    running "$service" ||
        die "$service läuft nicht."

    NEW_STARTED=1
    info "$service läuft."
}

# ==========================================
# DOCKER PRÜFEN
# ==========================================

check_docker() {
    [ "$DOCKER_INTEGRATION" = "YES" ] ||
        return 0

    local socket_path="${DOCKER_SOCKET#unix://}"

    if [ -S "$socket_path" ]; then
        info "Docker-Socket gefunden."
    else
        warn "Docker-Socket fehlt: $socket_path"
    fi
}

# ==========================================
# PANGOLIN CLI INSTALLIEREN
# ==========================================

install_cli() {
    info "Installiere Pangolin CLI ..."

    if ! command -v pangolin >/dev/null; then
        local tmp
        tmp=$(mktemp)

        curl -fsSL \
            https://static.pangolin.net/get-cli.sh \
            -o "$tmp"

        bash "$tmp"
        rm -f "$tmp"
        hash -r
    fi

    local binary
    binary=$(command -v pangolin) ||
        die "Pangolin CLI fehlt."

    install -d -m 0700 "$CLI_DIR"

    # Sicherstellen, dass kein alter Docker-Drop-in
    # die neue Konfiguration überschreibt.
    if [ -f "${CLI_UNIT}.d/docker.conf" ]; then
        info "Entferne alten Docker-Drop-in."
        rm -f "${CLI_UNIT}.d/docker.conf"
    fi

    # Konfiguration geschützt speichern
    {
        printf 'SITE_ID=%q\n' "$SITE_ID"
        printf 'SITE_SECRET=%q\n' "$SITE_SECRET"
        printf 'PANGOLIN_ENDPOINT=%q\n' \
            "$PANGOLIN_ENDPOINT"
        printf 'SITE_PORT=%q\n' "$SITE_PORT"
        printf 'DOCKER_INTEGRATION=%q\n' \
            "$DOCKER_INTEGRATION"
        printf 'DOCKER_SOCKET=%q\n' \
            "$DOCKER_SOCKET"
    } > "$CLI_ENV"

    chmod 600 "$CLI_ENV"

    # Wrapper mit variablen Parametern
    cat > "$CLI_RUNNER" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail

source /etc/pangolin-site/site.env

ARGS=(
    up site
    -id "$SITE_ID"
    -secret "$SITE_SECRET"
    -endpoint "$PANGOLIN_ENDPOINT"
)

if [ -n "$SITE_PORT" ]; then
    ARGS+=(-port "$SITE_PORT")
fi

if [ "$DOCKER_INTEGRATION" = "YES" ]; then
    ARGS+=(-docker-socket "$DOCKER_SOCKET")
fi

exec pangolin "${ARGS[@]}"
EOF

    chmod 700 "$CLI_RUNNER"

    cat > "$CLI_UNIT" <<EOF
[Unit]
Description=Pangolin CLI Site
Wants=network-online.target
After=network-online.target

[Service]
Type=simple
User=root
Group=root
ExecStart=$CLI_RUNNER
Restart=always
RestartSec=3
UMask=0077
PrivateTmp=true

[Install]
WantedBy=multi-user.target
EOF

    chmod 644 "$CLI_UNIT"

    systemctl daemon-reload

    info "Pangolin CLI konfiguriert."
}

# ==========================================
# NEWT INSTALLIEREN
# ==========================================

install_newt() {
    info "Installiere Newt ..."

    if ! command -v newt >/dev/null; then
        local tmp
        tmp=$(mktemp)

        curl -fsSL \
            https://static.pangolin.net/get-newt.sh \
            -o "$tmp"

        bash "$tmp"
        rm -f "$tmp"
        hash -r
    fi

    local binary
    binary=$(command -v newt) ||
        die "Newt-Binary fehlt."

    install -d -m 0700 "$NEWT_DIR"

    # Konfiguration
    {
        printf 'NEWT_ID=%s\n' "$SITE_ID"
        printf 'NEWT_SECRET=%s\n' "$SITE_SECRET"
        printf 'PANGOLIN_ENDPOINT=%s\n' \
            "$PANGOLIN_ENDPOINT"

        if [ -n "$SITE_PORT" ]; then
            printf 'PORT=%s\n' "$SITE_PORT"
        fi

        if [ "$DOCKER_INTEGRATION" = "YES" ]; then
            printf 'DOCKER_SOCKET=%s\n' \
                "$DOCKER_SOCKET"
        fi
    } > "$NEWT_ENV"

    chmod 600 "$NEWT_ENV"

    cat > "$NEWT_UNIT" <<EOF
[Unit]
Description=Newt Pangolin Site
Wants=network-online.target
After=network-online.target

[Service]
Type=simple
User=root
Group=root
EnvironmentFile=$NEWT_ENV
ExecStart=$binary
Restart=always
RestartSec=3
UMask=0077
PrivateTmp=true

[Install]
WantedBy=multi-user.target
EOF

    chmod 644 "$NEWT_UNIT"
    systemctl daemon-reload

    info "Newt konfiguriert."
}

# ==========================================
# NEWT ENTFERNEN
# ==========================================

remove_newt() {
    info "Entferne Newt ..."

    disable_service "$NEWT_SERVICE"

    rm -f "$NEWT_UNIT"
    rm -rf "$NEWT_DIR"
    rm -f /usr/local/bin/newt

    systemctl daemon-reload
    systemctl reset-failed || true

    info "Newt entfernt."
}

# ==========================================
# CLI ENTFERNEN
# ==========================================

remove_cli() {
    info "Entferne Pangolin Site ..."

    disable_service "$CLI_SERVICE"

    rm -f "$CLI_UNIT"
    rm -rf "${CLI_UNIT}.d"
    rm -rf "$CLI_DIR"
    rm -f "$CLI_RUNNER"

    # CLI-Binary absichtlich behalten.
    systemctl daemon-reload
    systemctl reset-failed || true

    info "Pangolin Site-Service entfernt."
}

# ==========================================
# ROLLBACK
# ==========================================

rollback() {
    local code=$?
    trap - EXIT

    if [ "$code" -ne 0 ]; then
        warn "Installation fehlgeschlagen."

        if [ "$OLD_ACTIVE" -eq 1 ]; then
            warn "Starte vorherigen Dienst ..."

            if [ "$INSTALL" = "CLI" ]; then
                systemctl stop "$CLI_SERVICE" || true
            elif [ "$INSTALL" = "NEWT" ]; then
                systemctl stop "$NEWT_SERVICE" || true
            fi

            systemctl start "$OLD_SERVICE" || true
        fi
    fi

    exit "$code"
}

trap rollback EXIT

# ==========================================
# HAUPTPROGRAMM
# ==========================================

info "======================================"
info "PANGOLIN CLIENT MANAGER"
info "Ubuntu / Debian / NAS mit systemd"
info "======================================"
info "INSTALL: $INSTALL"
info "REMOVE:  $REMOVE"
info "PORT:    ${SITE_PORT:-Standard}"
info "DOCKER:  $DOCKER_INTEGRATION"
info "NAS-FIX: $NAS_SYSTEMD_FIX"
info "======================================"

if [ "$INSTALL" = "NONE" ] &&
   [ "$REMOVE" = "NONE" ]; then
    info "Keine Änderungen."
    exit 0
fi

if [ "$INSTALL" != "NONE" ]; then
    install_dependencies
    check_docker
fi

# Installation vorbereiten
case "$INSTALL" in
    CLI)
        install_cli
        ;;
    NEWT)
        install_newt
        ;;
esac

# Alten Dienst stoppen
case "$INSTALL" in
    CLI)
        stop_old "$NEWT_SERVICE"
        ;;
    NEWT)
        stop_old "$CLI_SERVICE"
        ;;
esac

# Neuen Dienst starten
case "$INSTALL" in
    CLI)
        start_service "$CLI_SERVICE"
        ;;
    NEWT)
        start_service "$NEWT_SERVICE"
        ;;
esac

# Vorherigen Dienst gegen Doppelstart sichern
if [ "$OLD_ACTIVE" -eq 1 ]; then
    systemctl disable "$OLD_SERVICE" || true
fi

# ==========================================
# ENTFERNUNG
# ==========================================

if [ "$REMOVE" != "NONE" ]; then
    echo ""
    warn "Vor dem Entfernen bitte prüfen:"
    warn "Pangolin-Site online?"
    warn "Ressourcen erreichbar?"
    warn "Docker-Integration funktioniert?"

    echo ""

    if [ "$REMOVE_CONFIRM_DEFAULT" = "YES" ]; then
        remove_prompt="[JA/nein]"
    else
        remove_prompt="[ja/NEIN]"
    fi

    # EOF ist keine Bestätigung (z.B. Ausführung ohne Terminal).
    if read -r -p \
        "$REMOVE wirklich entfernen? $remove_prompt: " answer; then
        if [ -z "$answer" ]; then
            if [ "$REMOVE_CONFIRM_DEFAULT" = "YES" ]; then
                answer="ja"
            else
                answer="nein"
            fi
        fi
    else
        answer="nein"
    fi

    if [ "${answer,,}" = "ja" ]; then
        case "$REMOVE" in
            NEWT) remove_newt ;;
            CLI) remove_cli ;;
        esac
    else
        info "Entfernung übersprungen."
    fi
fi

# ==========================================
# ABSCHLUSSSTATUS
# ==========================================

trap - EXIT

echo ""
info "======================================"
info "ABSCHLUSSSTATUS"
info "======================================"

for service in "$CLI_SERVICE" "$NEWT_SERVICE"; do
    if running "$service"; then
        info "$service: AKTIV"
    elif unit_exists "$service"; then
        warn "$service: INAKTIV"
    else
        info "$service: NICHT INSTALLIERT"
    fi
done

info "Fertig."
