#!/usr/bin/env bash
# Runs ON A HYPERVISOR (piped to `bash -s` as root by the prepare scripts) when LAN_MODE=private:
# gives the simulators a LAN of their own instead of the lab's, for where there is no lab LAN to
# bridge onto (a cloud VPC, which drops frames from MACs it didn't assign and runs no DHCP for
# them).
#
# The LAN is $BRIDGE on each hypervisor, the two joined by a VXLAN over the hypervisors' own
# network. The aarch64 hypervisor (ROLE=gateway) is the LAN's router at the CIDR's .1: it runs
# dnsmasq (DHCP from .100 to .250, and DNS forwarded to its own resolvers), forwards between the
# LAN and its uplink, and NATs whatever leaves for anywhere but NO_NAT. Whatever is in NO_NAT (the
# cloud network: the cluster's nodes) must route the CIDR back to the gateway hypervisor. The x86
# hypervisor (ROLE=member) only bridges, at .2. With no x86 hypervisor (zero-trust only), there's
# no PEER and no VXLAN. NO_NAT defaults to the uplink's own subnet. Idempotent.
set -euo pipefail

ROLE=${ROLE:?gateway or member}
BRIDGE=${BRIDGE:?the LAN bridge}
CIDR=${CIDR:?the LAN, a /24}
VNI=${VNI:?the VXLAN id}
LOCAL=${LOCAL:-}
PEER=${PEER:-}
NO_NAT=${NO_NAT:-}
HOSTS_DIR=${HOSTS_DIR:-/var/lib/dnsmasq/dpusimaas-hosts}

fail() {
    echo "$*" >&2
    exit 1
}

[[ "$CIDR" =~ ^([0-9]+\.[0-9]+\.[0-9]+)\.0/24$ ]] || fail "CIDR must be a /24 like 192.168.200.0/24 (got $CIDR)"
net=${BASH_REMATCH[1]}
gateway=$net.1
case "$ROLE" in
    gateway) address=$gateway ;;
    member) address=$net.2 ;;
    *) fail "ROLE must be gateway or member (got $ROLE)" ;;
esac
vxlan=dsl-vx$VNI

[ -z "$PEER" ] || [ -n "$LOCAL" ] || fail "a PEER needs this hypervisor's LOCAL address"
[ -n "$PEER" ] || [ "$ROLE" = gateway ] || fail "a member needs the gateway as its PEER"
uplink=$(ip -4 -o route get "${PEER:-1.1.1.1}" | sed -n 's/.* dev \([^ ]*\).*/\1/p' | head -1)
[ -n "$uplink" ] || fail "no route to ${PEER:-the internet}"
if [ -z "$NO_NAT" ]; then
    NO_NAT=$(ip -4 -o route show dev "$uplink" scope link proto kernel | awk '{print $1}' | paste -sd,)
fi
uplink_mtu=$(cat "/sys/class/net/$uplink/mtu")
# The simulators' MTU is 1500 (openshift-dpf's SIMULATED_DPUS_ONLY wants NODES_MTU=1500); VXLAN
# takes 50 bytes of the uplink's.
mtu=1500
if [ "$uplink_mtu" -lt 1550 ]; then
    mtu=$((uplink_mtu - 50))
    echo "WARNING: $uplink's MTU is $uplink_mtu, so $BRIDGE's is only $mtu" >&2
fi

echo "Private LAN $CIDR on $BRIDGE ($address, MTU $mtu), uplink $uplink${PEER:+, VXLAN $VNI to $PEER}"

if ! nmcli -g GENERAL.STATE connection show "bridge-$BRIDGE" >/dev/null 2>&1; then
    nmcli connection add type bridge ifname "$BRIDGE" con-name "bridge-$BRIDGE" \
        bridge.stp no 802-3-ethernet.mtu "$mtu" \
        ipv4.method manual ipv4.addresses "$address/24" ipv4.never-default yes \
        ipv6.method disabled
fi
nmcli connection modify "bridge-$BRIDGE" 802-3-ethernet.mtu "$mtu" \
    ipv4.method manual ipv4.addresses "$address/24"
if [ -n "$PEER" ] && ! nmcli -g GENERAL.STATE connection show "$vxlan" >/dev/null 2>&1; then
    nmcli connection add type vxlan ifname "$vxlan" con-name "$vxlan" \
        vxlan.id "$VNI" vxlan.local "$LOCAL" vxlan.remote "$PEER" vxlan.destination-port 4789 \
        802-3-ethernet.mtu "$mtu" connection.master "$BRIDGE" connection.slave-type bridge
fi
nmcli connection up "bridge-$BRIDGE" >/dev/null
if [ -n "$PEER" ]; then
    nmcli connection modify "$vxlan" vxlan.local "$LOCAL" vxlan.remote "$PEER" 802-3-ethernet.mtu "$mtu"
    nmcli connection up "$vxlan" >/dev/null
fi

if systemctl is-active --quiet firewalld; then
    firewall-cmd -q --permanent --add-port=4789/udp
    firewall-cmd -q --permanent --zone=trusted --add-interface="$BRIDGE"
    for policy in dpusimaas-from-lan dpusimaas-to-lan; do
        firewall-cmd -q --permanent --info-policy="$policy" >/dev/null 2>&1 ||
            firewall-cmd -q --permanent --new-policy="$policy"
    done
    firewall-cmd -q --permanent --policy=dpusimaas-from-lan --add-ingress-zone=trusted
    firewall-cmd -q --permanent --policy=dpusimaas-from-lan --add-egress-zone=ANY
    firewall-cmd -q --permanent --policy=dpusimaas-from-lan --set-target=ACCEPT
    firewall-cmd -q --permanent --policy=dpusimaas-to-lan --add-ingress-zone=ANY
    firewall-cmd -q --permanent --policy=dpusimaas-to-lan --add-egress-zone=trusted
    firewall-cmd -q --permanent --policy=dpusimaas-to-lan --set-target=ACCEPT
    firewall-cmd -q --reload
fi

[ "$ROLE" = gateway ] || { echo "$BRIDGE is up"; exit 0; }

dnf -q -y install dnsmasq nftables

echo 'net.ipv4.ip_forward = 1' > /etc/sysctl.d/90-dpusimaas.conf
sysctl -q -p /etc/sysctl.d/90-dpusimaas.conf

# NAT for everything leaving the LAN, except the LAN itself and NO_NAT (comma-separated CIDRs),
# which reach the LAN's addresses as they are. In its own table, so firewalld leaves it alone.
no_nat=$CIDR
for cidr in ${NO_NAT//,/ }; do no_nat+=", $cidr"; done
install -d /etc/dpusimaas
cat > /etc/dpusimaas/private-lan.nft <<EOF
table ip dpusimaas
delete table ip dpusimaas
table ip dpusimaas {
    chain postrouting {
        type nat hook postrouting priority srcnat; policy accept;
        ip saddr $CIDR ip daddr != { $no_nat } oifname != "$BRIDGE" masquerade
    }
    chain forward {
        type filter hook forward priority mangle; policy accept;
        oifname "$BRIDGE" tcp flags syn tcp option maxseg size set rt mtu
        iifname "$BRIDGE" tcp flags syn tcp option maxseg size set rt mtu
    }
}
EOF
cat > /etc/systemd/system/dpusimaas-private-lan.service <<'EOF'
[Unit]
Description=dpusimaas private LAN: NAT and forwarding
After=network-online.target
Wants=network-online.target

[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=/usr/sbin/nft -f /etc/dpusimaas/private-lan.nft
ExecStop=/usr/sbin/nft delete table ip dpusimaas

[Install]
WantedBy=multi-user.target
EOF

# dpusimaas names host-trusted hosts here (its --dhcp-hosts-dir); under /var/lib/dnsmasq so
# dnsmasq's SELinux domain may read it.
install -d -m 0755 "$HOSTS_DIR"
restorecon -R /var/lib/dnsmasq 2>/dev/null || true
cat > /etc/dpusimaas/dnsmasq.conf <<EOF
interface=$BRIDGE
bind-interfaces
dhcp-authoritative
dhcp-range=$net.100,$net.250,255.255.255.0,12h
dhcp-option=option:router,$gateway
dhcp-option=option:dns-server,$gateway
dhcp-option=option:mtu,$mtu
dhcp-hostsdir=$HOSTS_DIR
dhcp-leasefile=/var/lib/dnsmasq/dpusimaas.leases
log-dhcp
EOF
# Its own unit: the system dnsmasq (and libvirt's) stay as they are.
cat > /etc/systemd/system/dpusimaas-dnsmasq.service <<'EOF'
[Unit]
Description=dpusimaas private LAN: DHCP and DNS
After=network-online.target
Wants=network-online.target

[Service]
ExecStart=/usr/sbin/dnsmasq --keep-in-foreground --conf-file=/etc/dpusimaas/dnsmasq.conf
Restart=on-failure

[Install]
WantedBy=multi-user.target
EOF
systemctl daemon-reload
systemctl enable -q dpusimaas-private-lan dpusimaas-dnsmasq
systemctl restart dpusimaas-private-lan dpusimaas-dnsmasq
systemctl is-active dpusimaas-private-lan dpusimaas-dnsmasq
echo "$BRIDGE is up, routing $CIDR"
