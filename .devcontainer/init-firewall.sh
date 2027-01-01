#!/bin/bash
set -e

# Optionen (vor dem Flush auswerten, damit ein Tippfehler die Firewall nicht offen laesst):
#   --dev-https PORTS  Zuschaltung "HTTPS ueber Host-Traefik" (.devcontainer/https/
#                      devcontainer.json): PORTS (kommagetrennt) eingehend fuer Traefik
#                      oeffnen, ausgehend 80/443 zu host.docker.internal (Traefik) erlauben.
dev_https_ports=""
while [ $# -gt 0 ]; do
    case "$1" in
        --dev-https)
            dev_https_ports="${2-}"
            printf '%s' "$dev_https_ports" | grep -Eq '^[0-9]+(,[0-9]+)*$' || {
                echo "init-firewall: --dev-https braucht Ports, z. B. --dev-https 5173,8080" >&2
                exit 1
            }
            shift 2
            ;;
        *)
            echo "init-firewall: unbekannte Option '$1'" >&2
            exit 1
            ;;
    esac
done

# GitHub wechselt seine IPs laufend, eine einmalige DNS-Aufloesung veraltet. Deshalb die
# veroeffentlichten Bereiche fuer Web und Git laden -- VOR dem Sperren, danach ist
# api.github.com nicht mehr erreichbar. Laeuft das Skript bei aktiver Sperre erneut, gilt die
# zuletzt geladene Liste (nur root darf sie schreiben).
github_ranges_file=/var/lib/init-firewall/github-ranges

load_github_ranges() {
    local ranges
    # -q: keine .curlrc auswerten (das Skript laeuft per sudo fuer den User dev)
    ranges=$(curl -q -fsS --connect-timeout 5 --max-time 10 https://api.github.com/meta | node -e '
        const meta = JSON.parse(require("fs").readFileSync(0, "utf8"));
        // Nur IPv4; Praefixe kuerzer als /16 nie uebernehmen (Schutz vor z. B. 0.0.0.0/0).
        const ok = (c) => {
            const m = /^(\d{1,3})\.(\d{1,3})\.(\d{1,3})\.(\d{1,3})\/(\d{1,2})$/.exec(c);
            return m && m.slice(1, 5).every((o) => o <= 255) && m[5] >= 16 && m[5] <= 32;
        };
        const list = [...new Set([...meta.web, ...meta.git])].filter(ok);
        if (!list.length) process.exit(1);
        console.log(list.join("\n"));
    ' 2>/dev/null) || return 1
    [ -n "$ranges" ] || return 1
    mkdir -p "$(dirname "$github_ranges_file")"
    printf '%s\n' "$ranges" > "$github_ranges_file"
}

if ! load_github_ranges; then
    if [ -s "$github_ranges_file" ]; then
        echo "GitHub-IP-Bereiche nicht abrufbar, nutze die zuletzt geladene Liste." >&2
    else
        echo "WARNUNG: GitHub-IP-Bereiche nicht abrufbar, github.com wird nur per DNS" \
             "freigegeben und kann bei IP-Wechsel ausfallen." >&2
    fi
fi

iptables -F
iptables -P OUTPUT DROP
iptables -P INPUT DROP
iptables -P FORWARD DROP

iptables -A OUTPUT -o lo -j ACCEPT
iptables -A INPUT -i lo -j ACCEPT
iptables -A OUTPUT -p udp --dport 53 -j ACCEPT
iptables -A OUTPUT -p tcp --dport 53 -j ACCEPT

iptables -A INPUT -m state --state ESTABLISHED,RELATED -j ACCEPT

allow_host() {
    ips=$(getent ahosts "$1" | awk '{print $1}' | sort -u)
    if [ -n "$ips" ]; then
        for ip in $ips; do
            iptables -A OUTPUT -d "$ip" -p tcp -j ACCEPT
        done
    else
        echo "WARNUNG: Konnte $1 nicht auflösen, wird nicht freigegeben." >&2
    fi
}

allow_host api.anthropic.com
allow_host claude.ai             # OAuth-Login (Account-Authentifizierung)
allow_host platform.claude.com  # OAuth Token-Austausch/-Refresh/-Revoke (ersetzt console.anthropic.com)
allow_host console.anthropic.com # Legacy-Fallback fuer OAuth
allow_host github.com
allow_host codeload.github.com
if [ -s "$github_ranges_file" ]; then
    while read -r range; do
        iptables -A OUTPUT -d "$range" -p tcp -m multiport --dports 22,443 -j ACCEPT
    done < "$github_ranges_file"
    echo "GitHub: $(wc -l < "$github_ranges_file") IP-Bereiche freigegeben."
fi

# Projektspezifische interne Services werden von Claude hier ergänzt, z. B.:
# iptables -A OUTPUT -d postgres -p tcp --dport 5432 -j ACCEPT

if [ -n "$dev_https_ports" ]; then
    # Host-Traefik verbindet sich auf die Bridge-IP dieses Containers: Ports eingehend
    # oeffnen und die Antworten darauf erlauben (OUTPUT ist sonst Default-Deny).
    iptables -A OUTPUT -m state --state ESTABLISHED,RELATED -j ACCEPT
    for port in ${dev_https_ports//,/ }; do
        iptables -A INPUT -p tcp --dport "$port" -j ACCEPT
    done
    # Ausgehend zum Traefik (devsecure), damit *.<domain> auch aus dem Container erreichbar
    # ist. host.docker.internal kommt aus extra_hosts (host-gateway) in docker-compose.https.yml.
    gw_ips=$(getent ahostsv4 host.docker.internal | awk '{print $1}' | sort -u)
    if [ -n "$gw_ips" ]; then
        for ip in $gw_ips; do
            iptables -A OUTPUT -d "$ip" -p tcp --dport 443 -j ACCEPT
            iptables -A OUTPUT -d "$ip" -p tcp --dport 80 -j ACCEPT
        done
    else
        echo "WARNUNG: host.docker.internal nicht aufloesbar (extra_hosts fehlt?) -" \
             "Traefik aus dem Container nicht erreichbar." >&2
    fi
    echo "Dev-HTTPS: eingehend ${dev_https_ports}, ausgehend 80/443 zu host.docker.internal."
fi

echo "Firewall aktiv: Default-Deny-Egress mit Allowlist."
