#!/bin/bash
# Ohne OVS: nur Docker-macvlan. Mit OVS: Docker-macvlan und normale TAPs.
# DSM/Bond/IP/DHCP, OVS-Bridges und KVM werden nicht umkonfiguriert.
set -Eeuo pipefail
PATH=/var/packages/ContainerManager/target/usr/bin:/var/packages/Docker/target/usr/bin:/usr/local/sbin:/usr/local/bin:/usr/syno/sbin:/usr/syno/bin:/usr/sbin:/usr/bin:/sbin:/bin

# Hier den Modus und die vorhandene Anbindung einstellen.
USE_OVS="Y"
SOURCE="bond0"                 # Nur ohne OVS verwendet.
OVS_BRIDGE="ovs_bond0"          # Vorhandene DSM-OVS-Bridge.
WAIT_SECONDS=180
DOCKER_SERVICE="pkg-ContainerManager-dockerd.service"

# VLAN|Docker-Netz/OVS-Parent|IPv4-Subnetz|Gateway|IPv4-Bereich|IPv6-Subnetz|IPv6-Gateway
VLAN_CONFIG=(
  "1000|vlan1000|192.168.10.0/24|192.168.10.1|192.168.10.192/28|fd05:555:656:1000::/64|fd05:555:656:1000::1"
  "1200|vlan1200|192.168.20.0/24|192.168.20.1|192.168.20.192/28|fd05:555:656:1200::/64|fd05:555:656:1200::1"
  "1300|vlan1300|192.168.30.0/24|192.168.30.1||fd05:555:656:1300::/64|fd05:555:656:1300::1"
)
# Nur mit USE_OVS=Y. Beide 1410-TAPs werden derselben VLAN-Gruppe zugeordnet.
TAP_CONFIG=("1000|tap1000" "1200|tap1200" "1300|tap1300")

BASE="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
fail() { echo "FEHLER: $*" >&2; exit 1; }
exists() { [[ -e "/sys/class/net/$1" ]]; }
master() { if [[ -L /sys/class/net/$1/master ]]; then basename "$(readlink "/sys/class/net/$1/master")"; fi; }
ovs() { ovs-vsctl --timeout=10 "$@"; }
port_bridge() { ovs port-to-br "$1" 2>/dev/null || true; }
parse_vlan() {
    IFS='|' read -r vid net subnet gw range v6 gw6 <<< "$1"
    if [[ "$USE_OVS" == Y ]]; then parent="$net"; else parent="$SOURCE.$vid"; fi
}
check_ovs_port() {
    local name=$1 vlan=$2 type=$3 bridge
    bridge="$(port_bridge "$name")"
    if [[ -n "$bridge" ]]; then
        [[ "$bridge" == "$OVS_BRIDGE" ]] || fail "$name liegt auf fremder OVS-Bridge $bridge"
        [[ "$(ovs get Port "$name" tag)" == "$vlan" ]] || fail "$name hat eine abweichende VLAN-Zuordnung"
        [[ "$(ovs get Interface "$name" type)" == "$type" ]] || fail "$name hat einen abweichenden OVS-Typ"
    elif exists "$name" && [[ "$type" == internal ]]; then
        fail "$name existiert bereits ausserhalb von OVS; keine automatische Loeschung"
    fi
}
check_linux_vlan() {
    local name=$1 vlan=$2 detail
    detail="$(ip -d -o link show dev "$name")"
    [[ "$detail" == *"vlan protocol 802.1Q id $vlan "* ]] || return 1
    [[ "$(cat "/sys/class/net/$name/iflink")" == "$(cat "/sys/class/net/$SOURCE/ifindex")" ]] || fail "$name hat den falschen Uplink"
    [[ -z "$(master "$name")" ]] || fail "$name ist einer Bridge/einem Master untergeordnet"
}

# Ausschliesslich die zwei bekannten leeren Zusatz-Bonds duerfen ersetzt werden.
# Ein korrekter VLAN-Port oder ein DSM-Hostinterface wird nie geloescht.
check_empty_extra_bond() {
    local dev=$1 cfg line count=0 seen='|' upper routes ids id data p endpoints
    [[ "$SOURCE" == bond0 ]] || fail "Keine Bond-Reparatur fuer SOURCE=$SOURCE"
    case "$dev" in bond0.1420|bond0.1430) ;; *) fail "Keine automatische Reparatur fuer $dev";; esac
    [[ -d /sys/class/net/$dev/bonding ]] || fail "$dev ist kein reparierbarer leerer Zusatz-Bond"
    [[ -z "$(cat "/sys/class/net/$dev/bonding/slaves")" && -z "$(master "$dev")" ]] || fail "$dev wird als Bond verwendet"
    for upper in /sys/class/net/"$dev"/upper_*; do
        [[ ! -e "$upper" ]] || fail "$dev hat abhaengige Interfaces"
    done
    [[ -z "$(ip -o addr show dev "$dev" scope global)" ]] || fail "$dev traegt eine Host-IP"
    [[ -z "$(ip -4 route show table all dev "$dev")" ]] || fail "$dev hat IPv4-Routen"
    routes="$(ip -6 route show table all dev "$dev")"
    [[ -z "$(awk '$1 ~ /^fe80:/ {next} $1=="local" && $2 ~ /^fe80:/ {next} $1=="multicast" && $2=="ff00::/8" {next} NF {print}' <<< "$routes")" ]] || fail "$dev hat weitere IPv6-Routen"
    cfg="/etc/sysconfig/network-scripts/ifcfg-$dev"
    if [[ -e "$cfg" || -L "$cfg" ]]; then
        [[ -f "$cfg" && -r "$cfg" && ! -L "$cfg" ]] || fail "Unklare DSM-Datei $cfg"
        while IFS= read -r line || [[ -n "$line" ]]; do
            line=${line%$'\r'}
            [[ "$line" =~ ^[[:space:]]*(#.*)?$ ]] && continue
            case "$line" in BOOTPROTO=static|IPV6INIT=auto|IPV6INIT=auto_dhcp|IPV6_ACCEPT_RA=1) ;; *) fail "Nicht freigegebene DSM-Konfiguration in $cfg";; esac
            [[ "$seen" != *"|${line%%=*}|"* ]] || fail "Doppelter DSM-Schluessel in $cfg"
            seen+="${line%%=*}|"; count=$((count+1))
        done < "$cfg"
        [[ $count == 3 ]] || fail "Abweichende DSM-Datei $cfg"
    fi
    ids="$(docker network ls -q)"
    for id in $ids; do
        data="$(docker network inspect "$id" --format '{{index .Options "parent"}}|{{len .Containers}}')"
        IFS='|' read -r p endpoints <<< "$data"
        if [[ "$p" == "$dev" || "$p" == "$dev".* ]]; then
            [[ "$endpoints" == 0 ]] || fail "Docker-Netz $id auf $dev hat angeschlossene Container"
        fi
    done
}
check_network() {
    local actual head four six current mode extra
    [[ "$network_names" == *$'\n'"$net"$'\n'* ]] || return 0
    actual="$(docker network inspect "$net" --format '{{.Driver}}|{{.EnableIPv6}}|{{range .IPAM.Config}}{{.Subnet}},{{if .Gateway}}{{.Gateway}}{{end}},{{if .IPRange}}{{.IPRange}}{{end}};{{end}}')"
    actual="${actual//,invalid Prefix;/,;}"
    head='macvlan|true|'; four="$subnet,$gw,$range;"; six="$v6,$gw6,;"
    [[ "$actual" == "$head$four$six" || "$actual" == "$head$six$four" ]] || fail "$net: abweichende IPAM-/Driver-Konfiguration: $actual"
    mode="$(docker network inspect "$net" --format '{{index .Options "macvlan_mode"}}')"
    [[ "$mode" == bridge || "$mode" == '<no value>' || -z "$mode" ]] || fail "$net: abweichender macvlan-Modus"
    current="$(docker network inspect "$net" --format '{{index .Options "parent"}}')"
    if [[ "$current" != "$parent" ]]; then
        [[ "$(docker network inspect "$net" --format '{{len .Containers}}')" == 0 ]] || fail "$net: Parent $current -> $parent erst nach Trennen der Container moeglich"
        # Do not silently discard additional options/labels during recreation.
        extra="$(docker network inspect "$net" --format '{{.Internal}}|{{.Attachable}}|{{.Ingress}}|{{.IPAM.Driver}}|{{if .IPAM.Options}}extra{{end}}|{{range .IPAM.Config}}{{if .AuxiliaryAddresses}}extra{{end}}{{end}}|{{if .Labels}}extra{{end}}|{{range $k,$v := .Options}}{{if and (ne $k "parent") (ne $k "macvlan_mode")}}extra{{end}}{{end}}')"
        [[ "$extra" == 'false|false|false|default||||' ]] || fail "$net hat Zusatzoptionen; keine automatische Neuerstellung"
        replace_networks+=("$net")
        echo "Geplant: leeres Docker-Netz $net mit Parent $parent statt $current neu erstellen (Sicherung vorher)."
    fi
}
ready() {
    docker info >/dev/null 2>&1 || return 1
    if [[ "$USE_OVS" == Y ]]; then ovs br-exists "$OVS_BRIDGE" >/dev/null 2>&1
    else exists "$SOURCE"
    fi
}
preflight() {
    local entry tap vlan bridge flags m addresses protected seen='|' seen_taps='|'
    repair_vlans=(); replace_networks=()
    if [[ ${PORTS_ONLY:-N} != Y ]]; then
        network_names=$'\n'"$(docker network ls --format '{{.Name}}')"$'\n'
    fi
    if [[ "$USE_OVS" == Y ]]; then
        ovs br-exists "$OVS_BRIDGE" || fail "DSM-OVS-Bridge $OVS_BRIDGE fehlt"
        if ((${#TAP_CONFIG[@]})); then
            [[ -c /dev/net/tun ]] || fail '/dev/net/tun fehlt; VMM/DSM zuerst regulaer bereitstellen'
        fi
    else
        exists "$SOURCE" || fail "Linux-Uplink $SOURCE fehlt"
        [[ -z "$(master "$SOURCE")" ]] || fail "$SOURCE hat einen Master; Linux-Modus passt nicht zum aktuellen Aufbau"
    fi
    for entry in "${VLAN_CONFIG[@]}"; do
        parse_vlan "$entry"
        [[ "$vid" =~ ^[0-9]+$ ]] && (( vid>=1 && vid<=4094 )) || fail "Ungueltige VLAN-ID $vid"
        [[ "$seen" != *"|$vid|"* ]] || fail "VLAN $vid ist doppelt konfiguriert"
        seen+="$vid|"
        [[ "$net" == "vlan$vid" ]] || fail "Netz/OVS-Parent muss vlan$vid heissen"
        if [[ "$USE_OVS" == Y ]]; then
            [[ "$net" != "$OVS_BRIDGE" ]] || fail 'DSM-Hostport ist kein Docker-Parent'
            check_ovs_port "$parent" "$vid" internal
            if exists "$parent"; then
                # SLAAC on an OVS internal port is harmless; preserve all addresses.
                # Continue to protect configured IPv4 and non-dynamic IPv6 addresses.
                addresses="$(ip -o addr show dev "$parent" scope global)"
                protected="$(awk '$3 == "inet6" && /(^|[[:space:]])dynamic([[:space:]]|$)/ {next} NF {print}' <<< "$addresses")"
                [[ -z "$protected" ]] || fail "$parent traegt eine konfigurierte Host-IP: $protected"
            fi
        elif exists "$parent"; then
            if ! check_linux_vlan "$parent" "$vid"; then
                check_empty_extra_bond "$parent"
                repair_vlans+=("$parent")
                echo "Geplant: geprueften leeren Zusatz-Bond $parent durch echtes VLAN ersetzen."
            fi
        fi
        if [[ ${PORTS_ONLY:-N} != Y ]]; then check_network; fi
    done
    [[ "$USE_OVS" == Y ]] || return 0
    for entry in "${TAP_CONFIG[@]}"; do
        IFS='|' read -r vlan tap <<< "$entry"
        [[ "$seen" == *"|$vlan|"* ]] || fail "TAP $tap: VLAN $vlan ist nicht konfiguriert"
        [[ "$tap" =~ ^tap[[:alnum:]_-]+$ && ${#tap} -le 15 && "$seen_taps" != *"|$tap|"* ]] || fail "Ungueltiger/doppelter TAP $tap"
        seen_taps+="$tap|"
        check_ovs_port "$tap" "$vlan" '""'
        if exists "$tap"; then
            [[ -r /sys/class/net/$tap/tun_flags ]] || fail "$tap ist kein TUN/TAP"
            flags=$(cat "/sys/class/net/$tap/tun_flags")
            (( (flags & 3)==2 )) || fail "$tap ist kein normaler TAP"
            [[ -z "$(ip -o addr show dev "$tap" scope global)" ]] || fail "$tap traegt eine Host-IP"
            m="$(master "$tap")"; bridge="$(port_bridge "$tap")"
            [[ -z "$m" || ( "$m" == ovs-system && "$bridge" == "$OVS_BRIDGE" ) ]] || fail "$tap hat einen fremden Master"
        fi
    done
}
backup_dir() {
    if [[ -z ${BACKUP_DIR:-} ]]; then
        BACKUP_DIR="$BASE/backups/$(date +%Y%m%d-%H%M%S)-$$"
        mkdir -p "$BACKUP_DIR"
    fi
}
contains() { local wanted=$1 item; shift; for item in "$@"; do [[ "$wanted" != "$item" ]] || return 0; done; return 1; }
apply_config() {
    local entry vlan tap dev cfg n
    if [[ "$USE_OVS" == N ]]; then
        for dev in "${repair_vlans[@]}"; do
            check_empty_extra_bond "$dev"
            backup_dir
            cfg="/etc/sysconfig/network-scripts/ifcfg-$dev"
            [[ ! -f "$cfg" ]] || cp -p "$cfg" "$BACKUP_DIR/ifcfg-$dev"
            ip -d link show dev "$dev" > "$BACKUP_DIR/$dev.before.txt"
            ip link delete dev "$dev"
            ip link add link "$SOURCE" name "$dev" type vlan id "${dev##*.}"
        done
    fi
    for entry in "${VLAN_CONFIG[@]}"; do
        parse_vlan "$entry"
        if [[ "$USE_OVS" == Y ]]; then
            if [[ -z "$(port_bridge "$parent")" ]]; then
                ovs add-port "$OVS_BRIDGE" "$parent" tag="$vid" -- set Interface "$parent" type=internal
            fi
            for ((n=0;n<10;n++)); do exists "$parent" && break; sleep 1; done
            exists "$parent" || fail "OVS-Parent $parent wurde nicht bereitgestellt"
        elif ! exists "$parent"; then
            ip link add link "$SOURCE" name "$parent" type vlan id "$vid"
        fi
        ip link set dev "$parent" up
        if [[ ${PORTS_ONLY:-N} == Y ]]; then continue; fi
        if contains "$net" "${replace_networks[@]}"; then
            [[ "$(docker network inspect "$net" --format '{{len .Containers}}')" == 0 ]] || fail "$net hat inzwischen angeschlossene Container"
            backup_dir
            docker network inspect "$net" > "$BACKUP_DIR/$net.json"
            docker network rm "$net"
        fi
        if [[ "$network_names" != *$'\n'"$net"$'\n'* ]] || contains "$net" "${replace_networks[@]}"; then
            args=(network create --driver macvlan -o macvlan_mode=bridge -o "parent=$parent" --ipv6 --subnet "$subnet" --gateway "$gw")
            [[ -z "$range" ]] || args+=(--ip-range "$range")
            args+=(--subnet "$v6" --gateway "$gw6" "$net")
            docker "${args[@]}"
        fi
    done
    [[ "$USE_OVS" == Y ]] || return 0
    for entry in "${TAP_CONFIG[@]}"; do
        IFS='|' read -r vlan tap <<< "$entry"
        if ! exists "$tap"; then ip tuntap add dev "$tap" mode tap; fi
        if [[ -z "$(port_bridge "$tap")" ]]; then ovs add-port "$OVS_BRIDGE" "$tap" tag="$vlan"; fi
        ip link set dev "$tap" up
    done
}
# Prepare OVS before Docker restores its macvlan driver state.
# No service unit or Docker configuration is changed.
prepare_ovs_before_docker() {
    local deadline entry missing=N state
    command -v systemctl >/dev/null || fail 'systemctl fehlt'
    systemctl cat "$DOCKER_SERVICE" >/dev/null || fail "Dienst $DOCKER_SERVICE fehlt"
    deadline=$((SECONDS+WAIT_SECONDS))
    until ovs br-exists "$OVS_BRIDGE" >/dev/null 2>&1; do
        ((SECONDS<deadline)) || fail 'Zeitlimit: DSM-OVS-Bridge nicht bereit'
        sleep 2
    done
    # VMM/DSM supplies TUN/TAP asynchronously during boot. Do not load modules here.
    if ((${#TAP_CONFIG[@]})); then
        deadline=$((SECONDS+WAIT_SECONDS))
        until [[ -c /dev/net/tun ]]; do
            ((SECONDS<deadline)) || fail 'Zeitlimit: /dev/net/tun fehlt weiterhin; VMM/DSM pruefen'
            sleep 2
        done
    fi
    # Validate ports and TAPs before interrupting any containers.
    PORTS_ONLY=Y
    preflight
    for entry in "${VLAN_CONFIG[@]}"; do
        parse_vlan "$entry"
        if ! exists "$parent"; then missing=Y; fi
    done
    state="$(systemctl show "$DOCKER_SERVICE" -p ActiveState)"
    state=${state#ActiveState=}
    case "$state" in
        active|activating|reloading)
            if [[ "$missing" == Y ]]; then
                echo 'OVS-Parents fehlen: Docker kurz stoppen, Ports vorbereiten, Docker starten.'
                systemctl stop "$DOCKER_SERVICE"
                DOCKER_STOPPED=Y
            fi
            ;;
        inactive|failed|deactivating) ;;
        *) fail "Unbekannter Docker-Dienststatus: $state";;
    esac
    apply_config
    PORTS_ONLY=N
    # Start is idempotent when Docker is already active; do not restart it needlessly.
    systemctl start "$DOCKER_SERVICE"
    DOCKER_STOPPED=N
}
restore_docker_on_exit() {
    local rc=$?
    if [[ ${DOCKER_STOPPED:-N} == Y ]]; then
        echo 'VLAN-Vorbereitung fehlgeschlagen; zuvor gestoppten Docker-Dienst wieder starten.' >&2
        systemctl start "$DOCKER_SERVICE" || echo 'FEHLER: Docker bitte manuell starten.' >&2
    fi
    return "$rc"
}
main() {
    local mode=${1:---check} tool deadline
    USE_OVS=${USE_OVS^^}
    [[ "$USE_OVS" == Y || "$USE_OVS" == N ]] || fail 'USE_OVS muss Y oder N sein'
    case "$mode" in --check|--apply|--boot|--plan) ;; *) fail 'Aufruf: script.vlan.sh [--check|--apply|--boot|--plan]';; esac
    if [[ "$mode" == --plan ]]; then
        echo "USE_OVS=$USE_OVS SOURCE=$SOURCE OVS_BRIDGE=$OVS_BRIDGE"
        printf '%s\n' "${VLAN_CONFIG[@]}"
        if [[ "$USE_OVS" == Y ]]; then printf 'TAP: %s\n' "${TAP_CONFIG[@]}"; else echo 'Nur macvlan; keine TAP-/Bridge-/KVM-Einrichtung.'; fi
        return 0
    fi
    # DSM may expose package binaries only after the boot task has started.
    # Wait for the CLI, not for the Docker daemon (OVS must be prepared first).
    if [[ "$mode" == --boot ]]; then
        deadline=$((SECONDS+WAIT_SECONDS))
        while ! command -v docker >/dev/null 2>&1 || { [[ "$USE_OVS" == Y ]] && ! command -v ovs-vsctl >/dev/null 2>&1; }; do
            ((SECONDS<deadline)) || fail 'Zeitlimit: Docker-/OVS-Paketbefehle beim Boot nicht verfuegbar'
            sleep 2
        done
    fi
    for tool in ip docker cat awk grep readlink; do command -v "$tool" >/dev/null || fail "$tool fehlt"; done
    if [[ "$USE_OVS" == Y ]]; then command -v ovs-vsctl >/dev/null || fail 'OVS ist nicht bereit'; fi
    if [[ "$mode" == --check ]]; then
        ready || fail 'Docker oder gewaehlter Uplink/OVS ist nicht bereit'
        preflight
        echo 'Pruefung erfolgreich; nichts geaendert.'
        return 0
    fi
    [[ $EUID == 0 ]] || fail 'root erforderlich'
    command -v flock >/dev/null || fail 'flock fehlt'
    command -v tee >/dev/null || fail 'tee fehlt'
    umask 077
    exec 9>/run/synology-vlan.lock
    flock -n 9 || fail 'Ein anderer VLAN-Lauf ist aktiv'
    mkdir -p "$BASE/logs"
    exec > >(tee -a "$BASE/logs/vlan-$(date +%F).log") 2>&1
    trap 'rc=$?; echo "FEHLER rc=$rc Zeile=$LINENO; keine VM gestartet" >&2; exit "$rc"' ERR
    echo "START $(date -Iseconds) USE_OVS=$USE_OVS"
    if [[ "$USE_OVS" == Y ]]; then
        trap restore_docker_on_exit EXIT
        prepare_ovs_before_docker
    fi
    deadline=$((SECONDS+WAIT_SECONDS))
    until ready; do ((SECONDS<deadline)) || fail 'Zeitlimit: Docker/Uplink/OVS nicht bereit'; sleep 2; done
    preflight
    apply_config
    echo "SUCCESS $(date -Iseconds): Netzwerk bereit; keine VM gestartet."
}
if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then main "$@"; fi
