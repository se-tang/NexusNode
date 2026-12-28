#!/usr/bin/env bash
# Offline tests for the tsubasa exit: rendering, validation, link verification,
# client inventory, deletion and the uninstall whitelist. No root, no network,
# no real service manager and no host paths.
set -euo pipefail
repo=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
source "$repo/tests/r72_fixtures.bash"
eval "$(awk '/^(manage_nodes_menu|manage_core_nodes|node_export|show_all_links)\(\)/,/^}/' "$repo/nexus.sh")"
root=$(mktemp -d)
trap 'rm -rf -- "$root"' EXIT
trap 'echo "Failure at line $LINENO" >&2' ERR

reject() { if "$@"; then echo "Unexpected success: $*" >&2; exit 1; fi; }
is() { [[ $1 == "$2" ]] || { echo "Expected [$2], got [$1]" >&2; exit 1; }; }
# A negated command never trips set -e, so assert absence explicitly.
none() {
    local rc=0
    "$@" >/dev/null || rc=$?
    if (( rc == 0 )); then echo "Unexpected match: $*" >&2; exit 1; fi
    if [[ $1 == grep ]] && (( rc != 1 )); then echo "grep failed ($rc): $*" >&2; exit 1; fi
    return 0
}

setup_tsubasa_case() {
    local d="$root/$1"
    mkdir -p "$d"
    source_all
    setup_env "$d"
    nx_init; nx_prepare_dirs
    nx_directory "$NEXUS_DIR/tsubasa" && nx_directory "$NEXUS_DIR/tsubasa/certs" && nx_directory "$NEXUS_DIR/tsubasa/licenses"
    # A fake binary of the pinned version, with its licence texts already in place,
    # so ensure_tsubasa_binary is satisfied without touching the network.
    cat > "$NEXUS_BIN/tsubasa-tun" <<'EOF'
#!/usr/bin/env bash
[[ $1 == -version ]] && { echo "tsubasa-tun 313.34 (wire protocol 2; go1.27.5 linux/amd64; fec gfni)"; exit 0; }
exit 0
EOF
    chmod 755 "$NEXUS_BIN/tsubasa-tun"; nx_record "$NEXUS_BIN/tsubasa-tun"
    local lic="$NEXUS_DIR/tsubasa/licenses"
    printf 'licence\n' > "$lic/LICENSE"; nx_record "$lic/LICENSE"
    printf 'notice\n' > "$lic/NOTICE"; nx_record "$lic/NOTICE"
    printf 'third party\n' > "$lic/THIRD-PARTY-LICENSES.txt"; nx_record "$lic/THIRD-PARTY-LICENSES.txt"
    # Never let a test reach the network, and never require root for the host checks.
    ts_download() { echo "ts_download must not run in an offline test" >&2; return 1; }
    ts_require_root() { :; }
    ts_gateway_preflight() { :; }
    ts_preflight() { :; }
    # Deterministic host facts.
    get_public_ip() { echo 192.0.2.1; }
    is_port_in_use() { return 1; }
    random_high_port() { echo 23456; }
    ts_service_healthy() { :; }
    open_firewall_port() { :; }
    nx_guard_service() { :; }
    systemctl() { [[ ${1:-} == is-enabled ]] && echo enabled; return 0; }
    # A unit really is written (through a temp file, like the panel does) and recorded,
    # so a rollback has something to restore. The two tx_* flags are the caller's locals.
    create_tsubasa_service() {
        local unit="$NX_OPENRC/nexus-tsubasa" tmp
        [[ $INIT_SYSTEM != systemd ]] || unit="$NX_SYSTEMD/nexus-tsubasa.service"
        tmp=$(mktemp "$unit.tmp.XXXXXX") || return 1
        printf '# NexusNode %s\n' "$NX_ID" > "$tmp" && mv -f -- "$tmp" "$unit" && nx_record "$unit" || { rm -f -- "$tmp"; return 1; }
        tx_unit_written=1; tx_start_attempted=1
    }
    # The service counts as running exactly while its unit exists, as on a real host.
    ui_service_active() { [[ -e $NX_OPENRC/nexus-tsubasa || -e $NX_SYSTEMD/nexus-tsubasa.service ]]; }
    service_ctl() { :; }
    nx_restart_verified() { :; }
    nx_clear_crashed_service() { :; }
    ip() {
        case "$*" in
            # A host that also runs a VPN client: 0.0.0.0/1 + 128.0.0.0/1, docker,
            # the LAN, and the exit's own tsub0 route.
            *'route show'*) printf '%s\n' '0.0.0.0/1 dev wg0 scope link' '128.0.0.0/1 dev wg0 scope link' 'default via 192.168.0.1 dev eth0' '172.17.0.0/16 dev docker0 scope link' '192.168.0.0/24 dev eth0 scope link' '10.9.0.0/24 dev tsub0 scope link' ;;
            *) return 1 ;;
        esac
    }
    PASS=0123456789abcdef0123456789abcdef
}

# ============================================================================
# 01: rendering — every mode produces a config the validator accepts, and the
#     link / snippet pair that goes with it.
# ============================================================================
test_01_render() {
    echo "--- Test 01: exit.toml / peers.toml / link / snippet for three current modes and legacy dual migration"
    local mode port sni look tcp f
    for mode in udp dual quic faketcp; do
        (
            setup_tsubasa_case "r01-$mode"
            port=15399; sni=''; look=''; tcp=''
            case "$mode" in
                dual) sni=www.kernel.org; tcp=15443 ;;
                quic) look=www.kernel.org:443 ;;
            esac
            f="$NX_RUN/exit.toml"
            ts_render_exit "$f" "$mode" "$port" 10.9.0.1/24 "$sni" "$look" '' "$tcp"
            ts_validate_exit "$f"
            is "$(nx_tsubasa_meta "$f" mode)" "$mode"
            is "$(nx_tsubasa_field "$f" mode)" server
            is "$(nx_tsubasa_field "$f" tun-addr)" 10.9.0.1/24
            # The validator must not accept a config whose mode marker was edited.
            sed 's/^# nexus-mode: .*/# nexus-mode: udp/' "$f" > "$NX_RUN/exit.edited"
            [[ $mode == udp ]] || reject ts_validate_exit "$NX_RUN/exit.edited"

            f=$(nx_tsubasa_peers)
            ts_render_peers "$f" node1 "$PASS" 10.9.0.3
            ts_validate_peers "$f" 10.9.0.1/24
            is "$(nx_tsubasa_clients)" node1
            is "$(nx_tsubasa_client_field node1 password)" "$PASS"
            is "$(nx_tsubasa_client_field node1 ips)" 10.9.0.3

            local link snippet
            link=$(ts_render_link "$mode" 192.0.2.1 "$port" "$PASS" node1 "$sni" "$look" "$tcp")
            snippet=$(ts_render_client_snippet "$mode" node1 10.9.0.3 10.9.0.1/24 "$link")
            case "$mode" in
                udp)
                    is "$link" "tsubasa://$PASS@192.0.2.1:15399?obfs=tls#node1"
                    grep -q 'nodes = \["tsubasa://' <<< "$snippet"
                    grep -q 'active = "node1"' <<< "$snippet"
                    grep -q 'tun-addr = "10.9.0.3/24"' <<< "$snippet"
                    grep -q 'prefix = "tls"' <<< "$snippet"
                    none grep -q 'tcp-insecure' <<< "$snippet" ;;
                dual)
                    is "$(sed -n 1p <<< "$link")" "tsubasa://$PASS@192.0.2.1:15399?obfs=tls#node1"
                    is "$(sed -n 2p <<< "$link")" "tsubasa://$PASS@192.0.2.1:15443?transport=tcp&sni=www.kernel.org#node1-tcp"
                    # yamabiko refuses duplicate node names, so the two lines differ in name.
                    [[ $(grep -c '^tsubasa://' <<< "$link") == 2 ]]
                    none grep -E 'tcp-insecure|transport=tcp' <<< "$snippet"
                    is "$(grep -o 'tsubasa://' <<< "$snippet" | wc -l)" 1
                    grep -Fxq 'active = "node1"' <<< "$snippet"
                    reject ts_render_client_snippet dual node1 10.9.0.3 10.9.0.1/24 "$link" --tcp >/dev/null ;;
                quic)
                    is "$link" "tsubasa://$PASS@192.0.2.1:15399?look=quic&sni=www.kernel.org#node1"
                    # look and obfs are mutually exclusive in yamabiko.
                    none grep -q 'obfs' <<< "$link"
                    none grep -q '\[obfs\]' <<< "$snippet"
                    grep -q 'enabled = true' <<< "$snippet" ;;
                faketcp)
                    is "$link" "tsubasa://$PASS@192.0.2.1:15399?transport=faketcp-auto&obfs=tls#node1"
                    grep -q 'prefix = "tls"' <<< "$snippet" ;;
            esac
        )
    done
    # A config edited behind the panel's back is refused.
    (
        setup_tsubasa_case r01-tamper
        ts_render_exit "$NX_RUN/exit.toml" udp 15399 10.9.0.1/24 '' '' '' ''
        # obfs-prefix must stay "tls": fake-TCP warns about a non-TLS prefix otherwise.
        sed -i 's/^obfs-prefix = "tls"/obfs-prefix = "http"/' "$NX_RUN/exit.toml"
        reject ts_validate_exit "$NX_RUN/exit.toml"
        sed -i 's/^obfs-prefix = "http"/obfs-prefix = "tls"/' "$NX_RUN/exit.toml"
        sed -i 's/^mode = "server"/mode = "client"/' "$NX_RUN/exit.toml"
        reject ts_validate_exit "$NX_RUN/exit.toml"
    )
    echo "PASS: 01"
}

# ============================================================================
# 02: peers validation — the rules tsubasa itself enforces.
# ============================================================================
test_02_peers() {
    echo "--- Test 02: peers.toml validation"
    (
        setup_tsubasa_case r02
        local f="$NX_RUN/peers.toml"
        # Empty file: tsubasa exits 1 on a peers file without a section.
        : > "$f"; reject ts_validate_peers "$f" 10.9.0.1/24
        # Missing password / ips.
        printf '[a]\npassword = "%s"\n' "$PASS" > "$f"; reject ts_validate_peers "$f" 10.9.0.1/24
        printf '[a]\nips = ["10.9.0.3"]\n' > "$f"; reject ts_validate_peers "$f" 10.9.0.1/24
        # An unknown key is refused by tsubasa.
        printf '[a]\npassword = "%s"\nips = ["10.9.0.3"]\nrefuse = "lost in March"\n' "$PASS" > "$f"
        ts_validate_peers "$f" 10.9.0.1/24
        printf '[a]\npassword = "%s"\nips = ["10.9.0.3"]\nfoo = 1\n' "$PASS" > "$f"
        reject ts_validate_peers "$f" 10.9.0.1/24
        # Duplicate password, duplicate address, address outside the subnet.
        printf '[a]\npassword = "%s"\nips = ["10.9.0.3"]\n[b]\npassword = "%s"\nips = ["10.9.0.4"]\n' "$PASS" "$PASS" > "$f"
        reject ts_validate_peers "$f" 10.9.0.1/24
        printf '[a]\npassword = "%s"\nips = ["10.9.0.3"]\n[b]\npassword = "%s"\nips = ["10.9.0.3"]\n' "$PASS" "${PASS:1}0" > "$f"
        reject ts_validate_peers "$f" 10.9.0.1/24
        printf '[a]\npassword = "%s"\nips = ["10.10.0.3"]\n' "$PASS" > "$f"
        reject ts_validate_peers "$f" 10.9.0.1/24
        # The exit address, the network address and the broadcast address are not client addresses.
        printf '[a]\npassword = "%s"\nips = ["10.9.0.1"]\n' "$PASS" > "$f"
        reject ts_validate_peers "$f" 10.9.0.1/24
        printf '[a]\npassword = "%s"\nips = ["10.9.0.0"]\n' "$PASS" > "$f"
        reject ts_validate_peers "$f" 10.9.0.1/24
        printf '[a]\npassword = "%s"\nips = ["10.9.0.255"]\n' "$PASS" > "$f"
        reject ts_validate_peers "$f" 10.9.0.1/24
        printf '[a]\npassword = "%s"\nips = ["10.9.0.2"]\n' "$PASS" > "$f"
        ts_validate_peers "$f" 10.9.0.1/24
        # The same rules hold for the network form and for a /30.
        ts_validate_peers "$f" 10.9.0.0/24
        printf '[a]\npassword = "%s"\nips = ["10.9.0.6"]\n' "$PASS" > "$f"
        ts_validate_peers "$f" 10.9.0.5/30
        printf '[a]\npassword = "%s"\nips = ["10.9.0.7"]\n' "$PASS" > "$f"
        reject ts_validate_peers "$f" 10.9.0.5/30
        # 64 is the limit.
        : > "$f"
        local i
        for (( i = 1; i <= 65; i++ )); do
            printf '[n%s]\npassword = "%s"\nips = ["10.9.0.%s"]\n' "$i" "$(printf '%032x' "$i")" "$(( i + 1 ))" >> "$f"
        done
        reject ts_validate_peers "$f" 10.9.0.1/24
        head -n $(( 3 * 64 )) "$f" > "$f.64"; mv "$f.64" "$f"
        ts_validate_peers "$f" 10.9.0.1/24
    )
    echo "PASS: 02"
}

# ============================================================================
# 03: subnet and address helpers
# ============================================================================
test_03_subnet() {
    echo "--- Test 03: subnet helpers and route overlap"
    (
        setup_tsubasa_case r03
        is "$(ts_subnet_network 10.9.0.5/24)" 10.9.0.0/24
        is "$(ts_subnet_network 10.9.0.5/30)" 10.9.0.4/30
        is "$(ts_subnet_host 10.9.0.0/24 1)" 10.9.0.1
        is "$(ts_subnet_host 10.9.0.0/24 2)" 10.9.0.2
        reject ts_subnet_network 10.9.0.1/16
        reject ts_subnet_network 300.1.1.1/24
        reject ts_subnet_network 10.9.0.1
        # A route at least as specific as the candidate and overlapping it wins
        # against tsub0's connected route, so it is a conflict: same prefix, or
        # the route inside the wider candidate.
        ts_subnet_conflict 172.17.0.1/16
        ts_subnet_conflict 192.168.0.1/24
        ts_subnet_conflict 192.168.0.1/16
        # A shorter prefix always loses to tsub0's connected route: a VPN's
        # 0.0.0.0/1 and docker's /16 do not block a /24 inside them.
        ! ts_subnet_conflict 172.17.5.1/24
        ! ts_subnet_conflict 10.10.0.1/24
        ! ts_subnet_conflict 192.168.0.1/25
        # The exit's own route is ignored, and neighbours of a route are free.
        ! ts_subnet_conflict 10.9.0.1/24
        ! ts_subnet_conflict 10.9.1.1/24
        ! ts_subnet_conflict 172.16.0.1/16
        ! ts_subnet_conflict 172.18.0.1/24
        ! ts_subnet_conflict 192.168.1.1/24
        # Picking must never echo a diagnostic into the captured value.
        local out rc=0
        out=$(ts_pick_subnet 192.168.0.1/24 2>/dev/null) || rc=$?
        [[ $rc == 1 && -z $out ]] || { echo "ts_pick_subnet leaked: [$out] rc=$rc" >&2; exit 1; }
        is "$(ts_pick_subnet '' 2>/dev/null)" 10.9.0.1/24
        ts_valid_port 1; ts_valid_port 65535
        reject ts_valid_port ''; reject ts_valid_port 0; reject ts_valid_port 0001
        reject ts_valid_port 65536; reject ts_valid_port abc
        # Next free client address skips the ones already handed out.
        local f="$NEXUS_DIR/tsubasa/peers.toml"
        ts_render_peers "$f" node1 "$PASS" 10.9.0.2; nx_record "$f"
        ts_render_peers "$NX_RUN/p2.toml" node2 "${PASS:1}" 10.9.0.3
        cat "$NX_RUN/p2.toml" >> "$f"
        is "$(ts_next_client_name)" node3
        is "$(ts_next_client_ip 10.9.0.1/24)" 10.9.0.4
        is "$(ts_next_client_ip 10.9.0.0/24)" 10.9.0.4
        # A /30 has exactly one client address: once it is handed out there is none left.
        ts_render_peers "$f" node1 "$PASS" 10.9.0.6; nx_record "$f"
        reject ts_next_client_ip 10.9.0.5/30
        reject ts_next_client_ip 10.9.0.4/30
        reject ts_valid_client_name Node1
        reject ts_valid_client_name 'a b'
        reject ts_valid_client_name node-tcp
        ts_valid_client_name node-1
    )
    echo "PASS: 03"
}

# ============================================================================
# 04: link verification — a link must match the client section it claims.
# ============================================================================
test_04_verify_link() {
    echo "--- Test 04: link verification and tampering"
    local mode port sni look tcp
    for mode in udp dual quic faketcp; do
        (
            setup_tsubasa_case "r04-$mode"
            port=15399; sni=''; look=''; tcp=''
            case "$mode" in dual) sni=www.kernel.org; tcp=15443 ;; quic) look=www.kernel.org:443 ;; esac
            local exit_ peers link_file link
            exit_=$(nx_tsubasa_exit); peers=$(nx_tsubasa_peers); link_file="$NEXUS_DIR/links/tsubasa_node1.txt"
            ts_render_exit "$exit_" "$mode" "$port" 10.9.0.1/24 "$sni" "$look" '' "$tcp"; nx_record "$exit_"
            ts_render_peers "$peers" node1 "$PASS" 10.9.0.3; nx_record "$peers"
            link=$(ts_render_link "$mode" 192.0.2.1 "$port" "$PASS" node1 "$sni" "$look" "$tcp")
            printf '%s\n' "$link" > "$link_file"; nx_record "$link_file"

            nx_verify_node_link "$link_file"
            is "$NX_LINK_KEY" tsubasa
            is "$NX_LINK_TAG" node1
            is "$NX_LINK_PORT" 15399
            is "$NX_LINK_TOTAL" 1
            is "$NX_LINK_CFG" "$peers"

            # Tampered copies are refused (they are not the recorded file, so rc=1).
            local bad
            bad="$NX_RUN/bad.txt"
            sed 's/@192\.0\.2\.1:/@198.51.100.1:/' "$link_file" > "$bad"; reject nx_verify_node_link "$bad"
            sed 's/^tsubasa:\/\/[0-9a-f]*/tsubasa:\/\/ffffffffffffffffffffffffffffffff/' "$link_file" > "$bad"; reject nx_verify_node_link "$bad"
            sed 's/#node1$/#node2/' "$link_file" > "$bad"; reject nx_verify_node_link "$bad"
            # A link file the panel does not own is never trusted.
            printf '%s\n' "$link" > "$NX_RUN/unowned.txt"; reject nx_verify_node_link "$NX_RUN/unowned.txt"
            # The recorded file itself, with the client removed from peers, is stale (rc=2).
            cp -p "$peers" "$NX_RUN/peers.bak"
            ts_render_peers "$peers" other "${PASS:1}" 10.9.0.4; nx_record "$peers"
            local rc=0
            nx_verify_node_link "$link_file" || rc=$?
            [[ $rc == 2 ]] || { echo "Expected stale (2), got $rc" >&2; exit 1; }
            cp -p "$NX_RUN/peers.bak" "$peers"; nx_record "$peers"
            nx_verify_node_link "$link_file"
        )
    done
    (
        setup_tsubasa_case r04-dual-extra
        local exit_ peers link_file
        exit_=$(nx_tsubasa_exit); peers=$(nx_tsubasa_peers); link_file="$NEXUS_DIR/links/tsubasa_node1.txt"
        ts_render_exit "$exit_" dual 15399 10.9.0.1/24 www.kernel.org '' '' 15443; nx_record "$exit_"
        ts_render_peers "$peers" node1 "$PASS" 10.9.0.3; nx_record "$peers"
        local link; link=$(ts_render_link dual 192.0.2.1 15399 "$PASS" node1 www.kernel.org '' 15443)
        # Only the UDP line: the dual deployment needs both.
        head -n 1 <<< "$link" > "$link_file"; nx_record "$link_file"
        local rc=0
        nx_verify_node_link "$link_file" || rc=$?
        [[ $rc == 2 ]] || { echo "Half a dual link must be stale (got $rc)" >&2; exit 1; }
        # Wrong TCP port on the second line.
        printf '%s\n' "${link%%$'\n'*}" > "$link_file"
        printf '%s\n' "${link#*$'\n'}" | sed 's/:15443?/:15444?/' >> "$link_file"; nx_record "$link_file"
        local rc=0
        nx_verify_node_link "$link_file" || rc=$?
        [[ $rc == 2 ]] || { echo "Wrong TCP port must be stale (got $rc)" >&2; exit 1; }
        # Wrong SNI on the second line.
        printf '%s\n' "${link%%$'\n'*}" > "$link_file"
        printf '%s\n' "${link#*$'\n'}" | sed 's/sni=www.kernel.org/sni=www.example.org/' >> "$link_file"; nx_record "$link_file"
        local rc=0
        nx_verify_node_link "$link_file" || rc=$?
        [[ $rc == 2 ]] || { echo "Wrong SNI must be stale (got $rc)" >&2; exit 1; }
        # The unmodified pair verifies.
        printf '%s\n' "$link" > "$link_file"; nx_record "$link_file"
        nx_verify_node_link "$link_file"
    )
    echo "PASS: 04"
}

# ============================================================================
# 05: deploy, add client, delete client, inventory
# ============================================================================
test_05_lifecycle() {
    echo "--- Test 05: deploy / add client / delete client / inventory"
    (
        setup_tsubasa_case r05
        local L="$NEXUS_DIR/links"
        # A deploy without a name picks node1 and the default subnet; the card is rendered.
        deploy_tsubasa_node udp 23456 '' '' '' '' '' '' create > "$NX_RUN/card"
        grep -q '部署完成' "$NX_RUN/card"
        grep -q '^nodes = ' "$NX_RUN/card"
        none grep -E '节点链接|^[[:space:]]*tsubasa://' "$NX_RUN/card"
        is "$(nx_tsubasa_clients | tr '\n' ' ')" 'node1 '
        is "$(nx_tsubasa_field "$(nx_tsubasa_exit)" listen)" ':23456'
        is "$(nx_tsubasa_field "$(nx_tsubasa_exit)" tun-addr)" '10.9.0.1/24'
        is "$(nx_tsubasa_client_field node1 ips)" 10.9.0.2
        nx_tsubasa_deployed
        nx_verify_node_link "$L/tsubasa_node1.txt"
        none compgen -G "$NEXUS_DIR/tsubasa/.tx.*"

        # A second deploy is refused unless --replace is given.
        add_tsubasa_client node2 > "$NX_RUN/add2a"
        reject deploy_tsubasa_node udp 23456 '' node3 '' '' '' '' create
        is "$(nx_tsubasa_clients | tr '\n' ' ')" 'node1 node2 '
        [[ -f $L/tsubasa_node2.txt ]]

        # Replace keeps the same client name and drops every stale link.
        nx_confirm() { :; }
        deploy_tsubasa_node udp 23456 '' node1 '' '' '' '' replace > "$NX_RUN/card2"
        grep -q '部署完成' "$NX_RUN/card2"
        is "$(nx_tsubasa_clients | tr '\n' ' ')" 'node1 '
        [[ -f $L/tsubasa_node1.txt ]]
        [[ ! -e $L/tsubasa_node2.txt ]]
        nx_verify_node_link "$L/tsubasa_node1.txt"

        # Add clients: named, automatic, and the refusals.
        add_tsubasa_client node2 > "$NX_RUN/add2"
        grep -q '已新增 tsubasa 客户端 node2' "$NX_RUN/add2"
        none grep -E '节点链接|^[[:space:]]*tsubasa://' "$NX_RUN/add2"
        add_tsubasa_client > "$NX_RUN/add3"
        grep -q '已新增 tsubasa 客户端 node3' "$NX_RUN/add3"
        is "$(nx_tsubasa_clients | tr '\n' ' ')" 'node1 node2 node3 '
        is "$(nx_tsubasa_client_field node2 ips)" 10.9.0.3
        is "$(nx_tsubasa_client_field node3 ips)" 10.9.0.4
        reject add_tsubasa_client node2
        reject add_tsubasa_client 'Bad Name'
        reject add_tsubasa_client node-tcp
        is "$(nx_tsubasa_clients | tr '\n' ' ')" 'node1 node2 node3 '
        for n in node1 node2 node3; do nx_verify_node_link "$L/tsubasa_$n.txt"; done

        # Inventory lists every client with its link and no stale entry.
        nx_node_inventory
        is "${#NX_NAMES[@]}" 3
        is "${NX_NAMES[0]}" tsubasa_node1
        is "${NX_LINKS[1]}" "$L/tsubasa_node2.txt"
        for i in 0 1 2; do [[ -z ${NX_STALE[i]:-} ]] || { echo "Unexpected stale: ${NX_STALE[i]}" >&2; exit 1; }; done

        # Delete one client: section and link go, the others stay valid.
        nx_confirm() { :; }
        nx_delete_node "$L/tsubasa_node2.txt" '' d
        is "$(nx_tsubasa_clients | tr '\n' ' ')" 'node1 node3 '
        [[ ! -e $L/tsubasa_node2.txt ]]
        nx_verify_node_link "$L/tsubasa_node1.txt"
        nx_verify_node_link "$L/tsubasa_node3.txt"
        is "$NX_LINK_TOTAL" 2
        # The deleted client cannot be deleted again.
        reject nx_delete_node "$L/tsubasa_node2.txt" '' d
        none compgen -G "$NEXUS_DIR/tsubasa/.tx.*"

        # A link whose client section was removed from peers.toml by hand is stale;
        # cleaning it only removes the file and never touches the running config.
        awk '/^\[node3\]$/ { skip = 1; next } /^\[/ { skip = 0 } !skip' \
            "$(nx_tsubasa_peers)" > "$NX_RUN/peers.hand"
        cp "$NX_RUN/peers.hand" "$(nx_tsubasa_peers)"; nx_record "$(nx_tsubasa_peers)"
        is "$(nx_tsubasa_clients | tr '\n' ' ')" 'node1 '
        local rc=0
        nx_verify_node_link "$L/tsubasa_node3.txt" || rc=$?
        [[ $rc == 2 ]] || { echo "Expected stale (got $rc)" >&2; exit 1; }
        # A stale link is cleaned through the "c" action, never the "d" one.
        nx_confirm() { :; }
        reject nx_delete_node "$L/tsubasa_node3.txt" '' d
        [[ -e $L/tsubasa_node3.txt ]]
        nx_delete_node "$L/tsubasa_node3.txt" '' c
        [[ ! -e $L/tsubasa_node3.txt ]]
        is "$(nx_tsubasa_clients | tr '\n' ' ')" 'node1 '
        nx_verify_node_link "$L/tsubasa_node1.txt"

        # The last client is removed together with the whole core.
        uninstall_core() { [[ $1 == tsubasa ]] || { echo "Wrong core: $1" >&2; exit 1; }; echo uninstalled >> "$NX_RUN/actions"; }
        nx_confirm() { :; }
        nx_delete_node "$L/tsubasa_node1.txt" '' d
        grep -q uninstalled "$NX_RUN/actions"
    )
    echo "PASS: 05"
}

# ============================================================================
# 06: a failed transaction leaves nothing behind
# ============================================================================
test_06_rollback() {
    echo "--- Test 06: failed health check rolls the deployment back"
    (
        setup_tsubasa_case r06
        local unit="$NX_OPENRC/nexus-tsubasa"
        ts_service_healthy() { ui_err 'simulated: port not listening'; return 1; }
        reject deploy_tsubasa_node udp 23456 '' node1 '' '' '' '' create > "$NX_RUN/out"
        grep -q '已撤销本次 tsubasa 部署' "$NX_RUN/out"
        [[ ! -e $(nx_tsubasa_exit) ]]
        [[ ! -e $(nx_tsubasa_peers) ]]
        [[ ! -e $NEXUS_DIR/links/tsubasa_node1.txt ]]
        # The unit this transaction wrote is gone again, and no recovery directory is kept.
        [[ ! -e $unit ]]
        none compgen -G "$NEXUS_DIR/tsubasa/.tx.*"
        ! nx_tsubasa_deployed

        # A pre-existing deployment survives a failed replace.
        ts_service_healthy() { :; }
        deploy_tsubasa_node udp 15399 '' node1 '' '' '' '' create > /dev/null
        [[ -f $unit ]]
        local before; before=$(nx_signature "$(nx_tsubasa_peers)")
        local unit_before; unit_before=$(nx_signature "$unit")
        ts_service_healthy() { return 1; }
        nx_confirm() { :; }
        reject deploy_tsubasa_node udp 15398 '' node1 '' '' '' '' replace > "$NX_RUN/out2"
        grep -q '已撤销本次 tsubasa 部署' "$NX_RUN/out2"
        is "$(nx_signature "$(nx_tsubasa_peers)")" "$before"
        is "$(nx_signature "$unit")" "$unit_before"
        is "$(nx_tsubasa_meta "$(nx_tsubasa_exit)" mode)" udp
        nx_verify_node_link "$NEXUS_DIR/links/tsubasa_node1.txt"
        none compgen -G "$NEXUS_DIR/tsubasa/.tx.*"

        # A failed add-client leaves peers.toml and the link set untouched.
        ts_service_healthy() { :; }
        add_tsubasa_client node2 > /dev/null
        local before2; before2=$(nx_signature "$(nx_tsubasa_peers)")
        ts_service_healthy() { return 1; }
        reject add_tsubasa_client node3 > "$NX_RUN/out3"
        grep -q '已撤销本次客户端变更' "$NX_RUN/out3"
        is "$(nx_signature "$(nx_tsubasa_peers)")" "$before2"
        [[ ! -e $NEXUS_DIR/links/tsubasa_node3.txt ]]
        nx_verify_node_link "$NEXUS_DIR/links/tsubasa_node2.txt"
        none compgen -G "$NEXUS_DIR/tsubasa/.tx.*"
    )
    (
        # The same failure on a systemd host: the unit is written, then restored.
        setup_tsubasa_case r06-systemd
        export INIT_SYSTEM=systemd
        local unit="$NX_SYSTEMD/nexus-tsubasa.service"
        ts_service_healthy() { return 1; }
        reject deploy_tsubasa_node udp 23456 '' node1 '' '' '' '' create > "$NX_RUN/out"
        grep -q '已撤销本次 tsubasa 部署' "$NX_RUN/out"
        [[ ! -e $unit ]]
        [[ ! -e $(nx_tsubasa_exit) ]]
        none compgen -G "$NEXUS_DIR/tsubasa/.tx.*"
        ts_service_healthy() { :; }
        deploy_tsubasa_node udp 15399 '' node1 '' '' '' '' create > /dev/null
        [[ -f $unit ]]
        local unit_before; unit_before=$(nx_signature "$unit")
        ts_service_healthy() { return 1; }
        nx_confirm() { :; }
        reject deploy_tsubasa_node udp 15398 '' node1 '' '' '' '' replace > "$NX_RUN/out2"
        is "$(nx_signature "$unit")" "$unit_before"
        is "$(nx_tsubasa_meta "$(nx_tsubasa_exit)" mode)" udp
        nx_verify_node_link "$NEXUS_DIR/links/tsubasa_node1.txt"
        none compgen -G "$NEXUS_DIR/tsubasa/.tx.*"
    )
    echo "PASS: 06"
}

# ============================================================================
# 07: uninstall whitelist — every path the panel creates must be known
# ============================================================================
test_07_uninstall_preflight() {
    echo "--- Test 07: uninstall preflight knows every tsubasa path"
    (
        setup_tsubasa_case r07
        local L="$NEXUS_DIR/links"
        deploy_tsubasa_node udp 15398 '' node1 '' '' '' '' create > /dev/null
        add_tsubasa_client node2 > /dev/null
        # Everything the panel would create on a real host.
        local f
        for f in "$NEXUS_DIR/tsubasa/certs/cert.pem" "$NEXUS_DIR/tsubasa/certs/key.pem" \
                 "$NEXUS_DIR/tsubasa/licenses/LICENSE" "$NEXUS_DIR/tsubasa/licenses/NOTICE" \
                 "$NEXUS_DIR/tsubasa/licenses/THIRD-PARTY-LICENSES.txt" \
                 "$NX_SYSTEMD/nexus-tsubasa.service" "$NX_OPENRC/nexus-tsubasa" \
                 "$NX_STATE/log/nexus-tsubasa.log"; do
            mkdir -p "$(dirname "$f")"; printf 'x\n' > "$f"
            # The panel records what it creates; the OpenRC log file is recorded by inode.
            if [[ $f == *.log ]]; then nx_record "$f" inode; else nx_record "$f"; fi
        done
        nx_uninstall_preflight
        # A foreign file inside the tsubasa directory blocks the uninstall.
        printf 'x\n' > "$NEXUS_DIR/tsubasa/foreign.conf"
        reject nx_uninstall_preflight
        rm -f "$NEXUS_DIR/tsubasa/foreign.conf"
        nx_uninstall_preflight
        # A foreign file among the links blocks it too.
        printf 'x\n' > "$L/tsubasa_node9.txt"
        reject nx_uninstall_preflight
        rm -f "$L/tsubasa_node9.txt"
        nx_uninstall_preflight
    )
    (
        setup_tsubasa_case r07-residue
        # Residue scanning must tolerate a host without iptables / nft.
        iptables() { return 127; }; nft() { return 127; }; ip() { return 1; }
        nx_tsubasa_residue
        [[ -z $(nx_tsubasa_residue) ]]
    )
    echo "PASS: 07"
}

# ============================================================================
# 08: no value-returning helper may print to stdout on failure
# ============================================================================
test_08_no_stdout_leak() {
    echo "--- Test 08: captured helpers never leak UI text"
    (
        setup_tsubasa_case r08
        local fn out rc
        for fn in "ts_pick_subnet 10.9.0.1" "ts_pick_subnet 192.168.0.1/24" "ts_pick_subnet 999.1.1.1/24" \
                  "ts_valid_port 0" "ts_valid_port abc" "ts_subnet_network 10.9.0.1/8" \
                  "ts_render_link bogus 1.2.3.4 1 $PASS n '' '' ''" "ts_asset_name mips"; do
            rc=0
            out=$($fn 2>/dev/null) || rc=$?
            [[ $rc != 0 && -z $out ]] || { echo "Leak from [$fn]: rc=$rc out=[$out]" >&2; exit 1; }
        done
        # The diagnostics still reach the user on stderr.
        out=$(ts_pick_subnet 192.168.0.1/24 2>&1 >/dev/null) || true
        grep -q '冲突' <<< "$out"
    )
    echo "PASS: 08"
}

test_09_release() (
    echo '--- Test 09: offline release, checksum, upgrade and rollback'
    setup_tsubasa_case r09
    deploy_tsubasa_node udp 15300 '' node1 >/dev/null
    is "$TSUBASA_VERSION" 313.34
    is "$(ts_pinned_hash "$(ts_asset_name amd64)")" 3b021ad7aa36b9c31b0aa3940bccf31f66a40106e9891218618b9243a04ea95b
    is "$(ts_pinned_hash "$(ts_asset_name arm64)")" 3bb2efcc7d868d6e393a38afd4812283125e4a2b50091b2f426eaf07389f7654
    # Restore the real download path, replacing only network I/O and the pin
    # for our synthetic archive. The fixture has no executable bit in tar.
    eval "$(awk '/^ts_download\(\)/,/^}/' "$repo/core/tsubasa.sh")"
    local asset top hash bin="$NEXUS_BIN/tsubasa-tun" lic="$NEXUS_DIR/tsubasa/licenses"
    uname() { echo x86_64; }
    asset=$(ts_asset_name x86_64); top=${asset%.tar.gz}
    [[ $(ts_pinned_hash "$asset") =~ ^[0-9a-f]{64}$ ]]
    [[ $(ts_pinned_hash "$(ts_asset_name aarch64)") =~ ^[0-9a-f]{64}$ ]]
    reject ts_asset_name unknown
    mkdir "$root/$top"
    cp "$bin" "$root/$top/tsubasa-tun"; chmod 644 "$root/$top/tsubasa-tun"
    for f in LICENSE NOTICE THIRD-PARTY-LICENSES.txt; do echo new > "$root/$top/$f"; done
    tar -czf "$root/$asset" -C "$root" "$top"
    hash=$(sha256sum < "$root/$asset"); hash=${hash%% *}
    printf '%s  %s\n' "${hash^^}" "$asset" > "$NX_RUN/sums"
    is "$(ts_expected_hash "$NX_RUN/sums" "$asset")" "$hash"
    printf '%s *%s\n' "$hash" "$asset" > "$NX_RUN/sums"
    is "$(ts_expected_hash "$NX_RUN/sums" "$asset")" "$hash"
    reject ts_expected_hash "$NX_RUN/sums" "${asset%.gz}"
    printf 'bad  %s\n' "$asset" > "$NX_RUN/sums"
    reject ts_expected_hash "$NX_RUN/sums" "$asset"
    ts_pinned_hash() { printf '%s' "$hash"; }
    run_step() {
        cp "$root/$asset" "$work/$asset"
        printf '%s *%s\n' "$hash" "$asset" > "$work/$sums"
        if [[ ${corrupt:-} == yes ]]; then echo bad >> "$work/$asset"; fi
    }
    # Recreate an owned 301.01 dual deployment, including two distinct clients.
    add_tsubasa_client tablet >/dev/null
    local cfg link name peers_sig
    cfg=$(nx_tsubasa_exit); peers_sig=$(nx_signature "$(nx_tsubasa_peers)")
    ts_render_exit "$cfg" dual 15300 10.9.0.1/24 www.kernel.org '' '' 15443; nx_record "$cfg"
    for name in node1 tablet; do
        link="$NEXUS_DIR/links/tsubasa_$name.txt"
        ts_render_link dual 192.0.2.1 15300 "$(nx_tsubasa_client_field "$name" password)" "$name" www.kernel.org '' 15443 > "$link"; nx_record "$link"
    done
    for name in cert key; do link="$NEXUS_DIR/tsubasa/certs/$name.pem"; echo fixture > "$link"; nx_record "$link"; done
    sed -i 's/313.34/300.07/' "$bin"; nx_record "$bin"
    nx_confirm() { :; }
    local before old_license corrupt=yes
    before=$(nx_signature "$bin"); old_license=$(nx_signature "$lic/LICENSE")
    reject upgrade_tsubasa_binary > "$NX_RUN/out"
    grep -q '哈希不一致' "$NX_RUN/out"
    is "$(nx_signature "$bin")" "$before"
    corrupt=no
    (
        ts_pinned_hash() { printf '%064d' 0; }
        reject upgrade_tsubasa_binary > "$NX_RUN/out"
        grep -q '固定的摘要不符' "$NX_RUN/out"
        is "$(nx_signature "$bin")" "$before"
    )
    (
        ts_check_config() { return 1; }
        reject upgrade_tsubasa_binary > "$NX_RUN/out"
        is "$(nx_signature "$bin")" "$before"
        is "$(nx_tsubasa_meta "$cfg" mode)" dual
        nx_verify_node_link "$NEXUS_DIR/links/tsubasa_tablet.txt"
    )
    ts_service_healthy() { [[ $(ts_version "$bin") == 300.07 ]]; }
    reject upgrade_tsubasa_binary > "$NX_RUN/out"
    grep -q '已恢复原版本' "$NX_RUN/out"
    is "$(nx_signature "$bin")" "$before"; is "$(nx_signature "$lic/LICENSE")" "$old_license"
    is "$(nx_tsubasa_meta "$cfg" mode)" dual; nx_verify_node_link "$NEXUS_DIR/links/tsubasa_tablet.txt"
    nx_owned "$bin"; ts_licenses_present
    ts_service_healthy() { :; }
    upgrade_tsubasa_binary > "$NX_RUN/out"
    is "$(ts_version "$bin")" "$TSUBASA_VERSION"; is "$(<"$lic/LICENSE")" new
    nx_owned "$bin"; ts_licenses_present
    is "$(nx_tsubasa_meta "$cfg" mode)" udp; none grep 'tcp-' "$cfg"
    is "$(nx_signature "$(nx_tsubasa_peers)")" "$peers_sig"
    for name in node1 tablet; do
        link="$NEXUS_DIR/links/tsubasa_$name.txt"; nx_verify_node_link "$link"
        is "$(wc -l < "$link")" 1; grep -Fq ':15300?obfs=tls' "$link"
    done
    none compgen -G "$NX_STATE/download.*"
    # A failed file restore must retain the snapshots for manual review.
    (
        local rc=0 recovery
        nx_restore_file() { return 1; }
        ts_service_healthy() { return 1; }
        ts_install_release 1 > "$NX_RUN/recovery" || rc=$?
        is "$rc" 2
        recovery=$(compgen -G "$NX_STATE/download.*")
        [[ -s $recovery/old-3.hl || -s $recovery/old-3.copy ]]
        grep -Fq "$recovery" "$NX_RUN/recovery"
        reject nx_uninstall_preflight > "$NX_RUN/blocked"
        grep -Fq "$recovery" "$NX_RUN/blocked"
        [[ -s $recovery/old-3.hl || -s $recovery/old-3.copy ]]
    )
    printf '#!/bin/bash\ntouch "%s"\n' "$NX_RUN/foreign-executed" > "$bin"
    reject ensure_tsubasa_binary >/dev/null
    reject upgrade_tsubasa_binary >/dev/null
    reject add_tsubasa_client node2 >/dev/null
    [[ ! -e $NX_RUN/foreign-executed ]]
    echo 'PASS: 09'
)

test_10_cli() (
    echo '--- Test 10: CLI, saved profiles, concurrent changes and dashboard'
    setup_tsubasa_case r10
    eval "$(awk '/^handle_cli_args\(\)/,/^}/' "$repo/nexus.sh")"
    install_base_deps() { :; }
    deploy_xray_node() { return 0; }
    reject handle_cli_args add xray --subnet 10.2.0.1/24 >/dev/null
    (
        install_base_deps() { touch "$NX_RUN/deps"; }
        add_tsubasa_client() { printf '%s' "$1" > "$NX_RUN/client"; }
        bad_client() {
            local rc=0
            handle_cli_args add tsubasa-client "$@" > "$NX_RUN/error" || rc=$?
            is "$rc" 1
            [[ -s $NX_RUN/error && ! -e $NX_RUN/client && ! -e $NX_RUN/deps ]]
        }
        bad_client; bad_client ''; bad_client -x; bad_client --replace
        bad_client phone other; bad_client phone --replace; bad_client phone --
        bad_client phone-tcp; bad_client BadName
        local flag
        for flag in port tcp-port subnet max-rate sni look-site sni-mode sni-region client hop unknown; do
            bad_client phone "--$flag" other
            bad_client "--$flag" other phone
        done
        handle_cli_args add tsubasa-client phone-2
        is "$(<"$NX_RUN/client")" phone-2
    )
    eval "$(awk '/^print_cli_help\(\)/,/^}/' "$repo/nexus.sh")"
    print_cli_help > "$NX_RUN/help"
    grep -F -- '--look-site' "$NX_RUN/help" | grep -Fq "(默认 $TSUBASA_DEFAULT_LOOK_SITE)"
    local args
    for args in '' 'phone' '--qr'; do
        local rc=0
        handle_cli_args links tsubasa $args > "$NX_RUN/not-installed" || rc=$?
        is "$rc" 1; grep -Fq 'tsubasa 尚未部署。' "$NX_RUN/not-installed"
    done
    reject handle_cli_args add tsubasa udp --port 15300 --sni example.org >/dev/null
    reject handle_cli_args add tsubasa udp --port 15300 --max-rate 100 >/dev/null
    ts_valid_rate 1.5G; ts_valid_rate 100M; reject ts_valid_rate 0G
    reject handle_cli_args add tsubasa quic --port 443 --look-site example.org:65536 >/dev/null
    tui_tsubasa_menu <<< 0 > /dev/null
    reject handle_cli_args add tsubasa udp >/dev/null
    reject handle_cli_args add tsubasa dual --port 443 >/dev/null
    reject handle_cli_args add tsubasa dual --port 443 --tcp-port 443 >/dev/null
    reject handle_cli_args add tsubasa dual --port 443 --tcp-port 65536 >/dev/null
    reject handle_cli_args add tsubasa dual --port 443 --tcp-port 23456 --client phone --sni example.org >/dev/null
    reject handle_cli_args add tsubasa udp --port 443 --tcp-port 23456 >/dev/null
    handle_cli_args add tsubasa udp --port 443 --client phone > "$NX_RUN/card"
    none grep 'tcp-listen' "$(nx_tsubasa_exit)"
    nx_probe_auto_port 443; reject nx_probe_auto_port 23456; reject nx_probe_auto_port 23888
    handle_cli_args links tsubasa phone > "$NX_RUN/profile"
    grep -Fq 'active = "phone"' "$NX_RUN/profile"
    grep -Fq 'tun-addr = "10.9.0.2/24"' "$NX_RUN/profile"
    none grep -E 'tcp-insecure|transport=tcp' "$NX_RUN/profile"
    reject handle_cli_args links tsubasa phone --tcp >/dev/null
    tui_tsubasa_menu <<< 0 > "$NX_RUN/deploy-menu"
    none grep -E '显示.*二维码|查看.*配置$|tsubasa://' "$NX_RUN/deploy-menu"
    show_all_links > "$NX_RUN/all"
    grep -Fq 'nx links tsubasa phone' "$NX_RUN/all"; none grep 'tsubasa://' "$NX_RUN/all"
    manage_nodes_menu <<< $'3\n0\n0' > "$NX_RUN/ts-menu"
    grep -q '1. phone' "$NX_RUN/ts-menu"; none grep 'tsubasa://' "$NX_RUN/ts-menu"
    none grep 'TCP 优先' "$NX_RUN/ts-menu"
    reject handle_cli_args links tsubasa --tcp >/dev/null
    qrencode() { [[ $* == '-l M -m 4 -t ANSIUTF8' ]] || return 1; cat > "$NX_RUN/qr-stdin"; echo QRTEST; }
    handle_cli_args links tsubasa --qr > "$NX_RUN/art"
    sed '/^#/d' "$NX_RUN/profile" | cmp - "$NX_RUN/qr-stdin"
    none grep 'tsubasa://' "$NX_RUN/art"
    manage_nodes_menu <<< $'3\n2\n\n0\n0' > "$NX_RUN/tui-qr"
    sed '/^#/d' "$NX_RUN/profile" | cmp - "$NX_RUN/qr-stdin"
    grep -Fxq QRTEST "$NX_RUN/tui-qr"
    reject handle_cli_args links tsubasa phone --wrong >/dev/null
    reject handle_cli_args links tsubasa missing >/dev/null
    reject handle_cli_args links tsubasa ../phone >/dev/null
    nx_confirm() { add_tsubasa_client tablet >/dev/null; }
    reject handle_cli_args add tsubasa udp --port 443 --replace > "$NX_RUN/out"
    grep -q '配置已变化' "$NX_RUN/out"
    handle_cli_args links tsubasa tablet > "$NX_RUN/profile2"
    grep -Fq 'tun-addr = "10.9.0.3/24"' "$NX_RUN/profile2"
    reject handle_cli_args links tsubasa --qr >/dev/null
    manage_nodes_menu <<< $'3\n1\n99\n02\n0\n0\n0' > "$NX_RUN/multi"
    grep -Fxq 'active = "tablet"' "$NX_RUN/multi"
    manage_nodes_menu <<< $'3\n1\n\n0\n0\n0' > "$NX_RUN/multi"
    grep -Fxq 'active = "phone"' "$NX_RUN/multi"
    manage_nodes_menu <<< $'3\n1\n0\n0\n0' > "$NX_RUN/multi"
    none grep 'tsubasa://' "$NX_RUN/multi"
    manage_nodes_menu <<< $'3\n2\n2\n\n0\n0' > "$NX_RUN/multi-qr"
    handle_cli_args links tsubasa tablet | sed '/^#/d' | cmp - "$NX_RUN/qr-stdin"
    none grep 'tsubasa://' "$NX_RUN/multi-qr"
    ( nx_delete_node() { is "${1##*/}" tsubasa_tablet.txt; is "$2" "$(nx_signature "$(nx_tsubasa_peers)")"; is "$3" d; touch "$NX_RUN/deleted"; }
      manage_nodes_menu <<< $'3\nd\n2\n0\n0' >/dev/null; [[ -e $NX_RUN/deleted ]] )
    nx_confirm() { :; }
    local cfg sig
    cfg=$(nx_tsubasa_exit); sig=$(nx_signature "$cfg")
    ts_service_healthy() { return 1; }
    reject handle_cli_args add tsubasa udp --port 15300 --replace > "$NX_RUN/out"
    is "$(nx_signature "$cfg")" "$sig"
    nx_owned "$cfg"; nx_verify_node_link "$NEXUS_DIR/links/tsubasa_tablet.txt"
    ui_service_active() { [[ $1 == nexus-tsubasa ]]; }
    ui_header > "$NX_RUN/header"; grep -q '单核运行' "$NX_RUN/header"
    ui_service_active() { [[ $1 == nexus-xray ]]; }
    ui_header > "$NX_RUN/header"; grep -q 'tsubasa.*未运行' "$NX_RUN/header"
    ui_service_active() { :; }
    ui_header > "$NX_RUN/header"; grep -q '三核运行' "$NX_RUN/header"
    local missing
    for missing in "$(nx_tsubasa_exit)" "$(nx_tsubasa_peers)"; do
        mv "$missing" "$missing.saved"
        reject nx_tsubasa_deployed
        ui_header > "$NX_RUN/header"; grep -q 'tsubasa.*配置异常' "$NX_RUN/header"
        reject handle_cli_args links tsubasa > "$NX_RUN/error"
        grep -q '配置不完整' "$NX_RUN/error"
        manage_nodes_menu <<< $'3\n0\n0' > "$NX_RUN/menu" 2> "$NX_RUN/stderr"
        [[ ! -s $NX_RUN/stderr ]]; none grep '优先二维码' "$NX_RUN/menu"
        tui_tsubasa_menu <<< '' > "$NX_RUN/menu"; grep -q '配置不完整' "$NX_RUN/menu"
        mv "$missing.saved" "$missing"; nx_tsubasa_deployed
    done
    echo 'PASS: 10'
)

test_11_units() (
    echo '--- Test 11: actual service definitions and conservative uninstall'
    setup_tsubasa_case r11
    source "$repo/core/tsubasa.sh"
    ts_preflight() { :; }; ts_require_root() { :; }; ts_gateway_preflight() { :; }; ts_service_healthy() { :; }
    ts_download() { return 1; }
    run_step() { printf '%s\n' "$2" > "$NX_RUN/command"; }
    local tx_service=nexus-tsubasa tx_unit_written=0 tx_start_attempted=0 unit
    INIT_SYSTEM=systemd
    create_tsubasa_service
    unit="$NX_SYSTEMD/nexus-tsubasa.service"
    nx_owned "$unit"; grep -Fxq "ExecStart=$(nx_service_cmd nexus-tsubasa)" "$unit"
    grep -q 'systemctl restart nexus-tsubasa' "$NX_RUN/command"
    grep -q '^CapabilityBoundingSet=.*CAP_NET_BIND_SERVICE' "$unit"
    nx_remove "$unit"
    INIT_SYSTEM=openrc; mkdir "$NX_RUN/openrc"
    create_tsubasa_service
    unit="$NX_OPENRC/nexus-tsubasa"
    nx_owned "$unit"; grep -Fq "command=\"$NEXUS_BIN/tsubasa-tun\"" "$unit"
    grep -q 'rc-service nexus-tsubasa restart' "$NX_RUN/command"
    nx_owned "$NX_STATE/log/nexus-tsubasa.log" inode
    deploy_tsubasa_node udp 15300 '' node1 >/dev/null
    (
        eval "$(awk '/^ts_service_healthy\(\)/,/^}/' "$repo/core/tsubasa.sh")"
        sleep() { :; }; ip() { :; }; ts_last_error() { :; }
        ss() { return 1; }; reject ts_service_healthy >/dev/null
        ss() { :; }; reject ts_service_healthy >/dev/null
        ss() { echo 'UNCONN 0 0 0.0.0.0:15300 0.0.0.0:*'; }; ts_service_healthy
    )
    nx_tsubasa_residue() { printf 'link tsub0\nnft ip tsubasa_gw\n'; }
    ip() { touch "$NX_RUN/modified-net"; }; nft() { touch "$NX_RUN/modified-net"; }
    uninstall_core tsubasa > "$NX_RUN/out"
    grep -q '无法确认归属' "$NX_RUN/out"
    [[ ! -e $NX_RUN/modified-net && ! -e $unit && ! -e $NEXUS_DIR/tsubasa && ! -e $NEXUS_BIN/tsubasa-tun ]]
    echo 'PASS: 11'
)

test_12_container() (
    echo '--- Test 12: root without NET_ADMIN, missing TUN, early abort'
    setup_tsubasa_case r12
    reject ts_check_gateway_access 00000000800405fb "$NX_RUN/no-tun" > "$NX_RUN/errors"
    grep -q 'CAP_NET_ADMIN' "$NX_RUN/errors"; grep -q '缺少 TUN' "$NX_RUN/errors"
    reject ts_check_gateway_access 00000000800405fb /dev/null >/dev/null
    ts_check_gateway_access 000001ffffffffff /dev/null
    eval "$(awk '/^handle_cli_args\(\)/,/^}/' "$repo/nexus.sh")"
    ts_ask_deploy_port() { touch "$NX_RUN/prompt"; return 1; }
    install_base_deps() { touch "$NX_RUN/deps"; }
    ts_gateway_preflight() { touch "$NX_RUN/gateway"; return 1; }
    ( ts_require_root() { return 1; }; reject tui_tsubasa_deploy udp >/dev/null )
    [[ ! -e $NX_RUN/gateway ]]
    reject tui_tsubasa_deploy dual >/dev/null
    [[ -e $NX_RUN/gateway && ! -e $NX_RUN/prompt && ! -e $NX_RUN/deps ]]
    reject handle_cli_args add tsubasa udp --port 47776 >/dev/null
    [[ ! -e $NX_RUN/deps ]]
    get_public_ip() { touch "$NX_RUN/network"; }
    reject deploy_tsubasa_node udp 47776 >/dev/null
    [[ ! -e $NX_RUN/network && ! -e $(nx_tsubasa_exit) ]]
    echo 'PASS: 12'
)

test_13_tui_ports() (
    echo '--- Test 13: interactive port selection, validation, cancellation and exported profiles'
    setup_tsubasa_case r13
    NON_INTERACTIVE=false
    install_base_deps() { :; }
    is_port_in_use() { touch "$NX_RUN/probed"; return 1; }
    nx_probe_auto_port() { touch "$NX_RUN/probed"; return 1; }
    random_high_port() { touch "$NX_RUN/probed"; return 1; }
    local menu="$NX_RUN/ports" current="$NX_RUN/current"
    tui_tsubasa_menu <<< $'1\n0\n' > "$menu"
    [[ ! -e $(nx_tsubasa_exit) ]]
    reject tui_tsubasa_deploy dual <<< '47776' > "$menu"
    [[ ! -e $(nx_tsubasa_exit) ]]
    tui_tsubasa_menu <<< $'1\nabc\n65536\n047776\n47776\n' > "$menu"
    [[ ! -e $NX_RUN/probed ]]
    is "$(grep -c '请输入 1–65535' "$menu")" 3
    grep -Fq '将使用 UDP 47776' "$menu"
    none grep -E 'tsubasa://|TCP 优先' "$menu"
    is "$(nx_tsubasa_port)" 47776
    none grep 'tcp-listen' "$(nx_tsubasa_exit)"
    ts_show_client node1 > "$current"
    grep -Fq ':47776?obfs=tls#node1' "$current"
    none grep 'transport=tcp' "$current"
    grep -Fxq 'active = "node1"' "$current"
    qrencode() { cat > "$NX_RUN/qr-ports"; echo QRTEST; }
    manage_nodes_menu <<< $'3\n2\n\n0\n0' > "$menu"
    sed '/^#/d' "$current" | cmp - "$NX_RUN/qr-ports"
    (
        setup_tsubasa_case r13-defaults
        install_base_deps() { :; }
        deploy_tsubasa_node() { printf '%s/%s/%s\n' "$1" "$2" "$8" > "$NX_RUN/selected"; }
        local n udp tcp
        for n in 1 2 3; do
            tui_tsubasa_menu <<< "$n"$'\n47780\n' > "$menu"
            grep -Fq '/47780/' "$NX_RUN/selected"; none grep 'TCP 端口' "$menu"
        done
        # Pressing Enter directly fills a valid random high port without probing
        tui_tsubasa_menu <<< $'1\n\n' > "$menu"
        IFS=/ read -r _ udp tcp < "$NX_RUN/selected"
        ts_valid_port "$udp"; [[ -z $tcp ]]
        grep -Fq '随机 ' "$menu"
        tui_tsubasa_menu <<< $'2\n47778\n' > "$menu"; is "$(<"$NX_RUN/selected")" 'quic/47778/'
        tui_tsubasa_menu <<< $'3\n47779\n' > "$menu"; is "$(<"$NX_RUN/selected")" 'faketcp/47779/'
        [[ ! -e $NX_RUN/probed ]]
    )
    echo 'PASS: 13'
)

test_15_port_change() (
    echo '--- Test 15: listener change / atomic rollback'
    local mode before port expected f
    for mode in udp quic faketcp; do (
        setup_tsubasa_case "port-$mode"
        NON_INTERACTIVE=false
        deploy_tsubasa_node "$mode" 47776 '' phone '' '' 100M > /dev/null
        add_tsubasa_client pc > /dev/null
        before=$(cat "$(nx_tsubasa_peers)")
        expected=$(ts_deployment_state)
        tui_tsubasa_menu <<< $'3\n47777\nn' >/dev/null
        is "$(nx_tsubasa_port)" 47776
        tui_tsubasa_menu <<< $'3\nbad\n47778\ny' >/dev/null
        is "$(nx_tsubasa_port)" 47778
        is "$(cat "$(nx_tsubasa_peers)")" "$before"
        is "$(nx_tsubasa_field "$(nx_tsubasa_exit)" max-rate)" 100M
        reject nx_with_lock _ts_change_port_locked 47779 "$expected" >/dev/null
        nx_restart_verified() { [[ $(nx_tsubasa_port) != 47779 ]]; }
        reject tui_tsubasa_change_port <<< $'47779\ny' >/dev/null
        is "$(nx_tsubasa_port)" 47778
        for f in phone pc; do
            nx_verify_node_link "$NEXUS_DIR/links/tsubasa_${f}.txt"
            ts_show_client "$f" | grep -F ':47778?' > /dev/null
        done
        ui_service_active() { return 1; }
        nx_restart_verified() { touch "$NX_RUN/restarted"; return 1; }
        tui_tsubasa_change_port <<< $'47780\ny' >/dev/null
        [[ ! -e $NX_RUN/restarted ]]; is "$(nx_tsubasa_port)" 47780
        echo bad >> "$NEXUS_DIR/links/tsubasa_pc.txt"
        reject tui_tsubasa_change_port <<< $'47781\ny' >/dev/null
        is "$(nx_tsubasa_port)" 47780
    ); done
    echo 'PASS: 15'
)

test_14_readers_deps() (
    echo '--- Test 14: consistent config readers and minimal host dependencies'
    setup_tsubasa_case r14
    local f="$NX_RUN/exit.toml" out="$NX_RUN/out" tool
    ts_render_exit "$f" udp 15399 10.9.0.1/24 '' '' '' ''
    sed -i '/^[a-z]/s/$/  # inline "note"/' "$f"
    ts_validate_exit "$f"
    is "$(nx_tsubasa_field "$f" listen)" :15399
    is "$(nx_tsubasa_field "$f" gateway)" true
    is "$(nx_tsubasa_meta "$f" mode)" udp
    printf 'value = "abc # def" # comment\n' > "$f"
    is "$(nx_tsubasa_field "$f" value)" 'abc # def'
    printf 'value = "bad # comment\n' > "$f"; reject nx_tsubasa_field "$f" value
    printf 'value = "ok" extra\n' > "$f"; reject nx_tsubasa_field "$f" value
    ln -s "$f" "$f.link"; reject nx_tsubasa_field "$f.link" value
    reject nx_tsubasa_meta "$f.link" mode
    eval "$(awk '/^(ts_preflight|ts_download)\(\)/,/^}/' "$repo/core/tsubasa.sh")"
    local absent=' tar '
    command() {
        if [[ $1 == -v ]]; then [[ $absent != *" $2 "* ]]; else builtin command "$@"; fi
    }
    run_step() { printf '%s\n' "$2" > "$NX_RUN/packages"; }
    for PKG_MGR in apt apk dnf yum; do
        BASE_DEPS_DONE=false; install_base_deps
        grep -qw tar "$NX_RUN/packages"
    done
    for tool in tar sha256sum; do
        absent=" $tool "; reject ts_download "$NX_RUN/unused" > "$out"
        grep -Fq "缺少命令 $tool" "$out"; [[ ! -e $NX_RUN/unused ]]
    done
    absent=' sysctl iptables nft '
    reject ts_preflight udp 10.9.0.1/24 '' > "$out"
    grep -Fq '缺少命令 sysctl' "$out"; grep -Fq '缺少 iptables 或 nft' "$out"
    ui_service_active() { :; }
    absent=' iptables '; ts_preflight udp 10.9.0.1/24 ''
    absent=' nft '; ts_preflight udp 10.9.0.1/24 ''
    echo 'PASS: 14'
)

case "${1:-all}" in
    01) test_01_render ;;
    02) test_02_peers ;;
    03) test_03_subnet ;;
    04) test_04_verify_link ;;
    05) test_05_lifecycle ;;
    06) test_06_rollback ;;
    07) test_07_uninstall_preflight ;;
    08) test_08_no_stdout_leak ;;
    09) test_09_release ;;
    10) test_10_cli ;;
    11) test_11_units ;;
    12) test_12_container ;;
    13) test_13_tui_ports ;;
    14) test_14_readers_deps ;;
    15) test_15_port_change ;;
    all)
        test_01_render
        test_02_peers
        test_03_subnet
        test_04_verify_link
        test_05_lifecycle
        test_06_rollback
        test_07_uninstall_preflight
        test_08_no_stdout_leak
        test_09_release
        test_10_cli
        test_11_units
        test_12_container
        test_13_tui_ports
        test_14_readers_deps
        test_15_port_change
        echo "All tsubasa tests passed."
        ;;
esac
