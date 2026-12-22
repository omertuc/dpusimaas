#!/usr/bin/env bash
# Boot a disposable kernel/initramfs, with only the modeled host PCI NICs.
set -euo pipefail
umask 077
[[ ( $# == 2 || $# == 8 ) && -x $1 && $2 =~ ^[A-Za-z0-9._+-]+$ ]] || {
  echo "Usage: $0 /path/to/qemu-kvm-bf3sim KERNEL [WIRE_PORT LOCAL_CIDR GATEWAY PEER_IP ID PEER_ID]" >&2; exit 2;
}
qemu=$(realpath -- "$1")
k=$2
bios=${QEMU_PC_BIOS:-/usr/share/seabios/bios-256k.bin}
[[ -r /boot/vmlinuz-$k && -r $bios ]]
t=$(mktemp -d)
trap 'rm -rf -- "$t"' EXIT
root=$t/root
mkdir -p "$root"/{bin,dev,proc,sys,modules}
tools=(bash mount kmod)
netdev='user,id=p0,restrict=on'
if [[ $# == 8 ]]; then
  [[ $3 =~ ^[0-9]{4,5}$ && $3 -ge 1024 && $3 -le 65535 && $7 =~ ^[a-z0-9-]+$ && $8 =~ ^[a-z0-9-]+$ && $7 != "$8" ]]
  python3 - "$4" "$5" "$6" <<'PY'
import ipaddress as ip
import sys
local = ip.IPv4Interface(sys.argv[1]); gateway, peer = map(ip.IPv4Address, sys.argv[2:])
assert gateway in local.network and gateway != local.ip and peer not in local.network
PY
  tools+=(ip curl systemd-socket-activate sleep)
  netdev="socket,id=p0,connect=127.0.0.1:$3"
  printf 'addr=%q\ngw=%q\npeer=%q\nid=%q\npeer_id=%q\n' "$4" "$5" "$6" "$7" "$8" > "$root/traffic-env"
fi
for cmd in "${tools[@]}"; do
  src=$(command -v "$cmd")
  install -m 0755 "$src" "$root/bin/$cmd"
  while IFS= read -r lib; do install -D -m 0755 "$lib" "$root$lib"; done < <(
    ldd "$src" | awk '$3 ~ /^\// {print $3} $1 ~ /^\// {print $1}'
  )
done
ln -s kmod "$root/bin/insmod"
modprobe -S "$k" --show-depends igb > "$t/module-list"
while read -r op path _; do
  [[ $op == insmod && $path == /lib/modules/"$k"/* ]]
  install -m 0600 "$path" "$root/modules/${path##*/}"
  printf '/bin/insmod %q\n' "/modules/${path##*/}" >> "$root/load-modules"
done < "$t/module-list"
[[ -s $root/load-modules ]]
cat > "$root/init" <<'INIT'
#!/bin/bash
set -eu
/bin/mount -t proc proc /proc
/bin/mount -t sysfs sysfs /sys
trap 'echo ZERO_TRUST_HOST_DRIVER_FAILED; echo o > /proc/sysrq-trigger' ERR
source /load-modules
for pf in 0 1; do
  dev=/sys/bus/pci/devices/0000:00:04.$pf
  [[ $dev/driver -ef /sys/bus/pci/drivers/igb ]]
  shopt -s nullglob
  nics=("$dev"/net/*)
  [[ ${#nics[@]} == 1 ]]
  printf 'PCI %s bound to igb: %s\n' "${dev##*/}" "${nics[0]##*/}"
done
nics=(/sys/class/net/*)
[[ ${#nics[@]} == 3 && -d /sys/class/net/lo ]]
echo ZERO_TRUST_HOST_DRIVER_PASS
if [[ -r /traffic-env ]]; then
  source /traffic-env
  nic=(/sys/bus/pci/devices/0000:00:04.0/net/*)
  nic=${nic[0]##*/}
  /bin/ip link set lo up
  /bin/ip addr add "$addr" dev "$nic"
  /bin/ip link set "$nic" mtu 1500 up
  /bin/ip route add "$peer/32" via "$gw" dev "$nic"
  [[ -z $(/bin/ip route show default) ]]
  server='IFS= read -r -t 5 req; [[ $req == GET\ /* ]]; while IFS= read -r -t 5 h && [[ $h != $'\''\r'\'' ]]; do :; done; printf "HTTP/1.1 200 OK\r\nContent-Length: %d\r\nConnection: close\r\n\r\n%s" "${#1}" "$1"'
  /bin/systemd-socket-activate --inetd --accept --listen "${addr%/*}:18080" /bin/bash -euc "$server" -- "$id" &
  rx0=$(</sys/class/net/"$nic"/statistics/rx_packets)
  tx0=$(</sys/class/net/"$nic"/statistics/tx_packets)
  query() { /bin/curl -4 --noproxy '*' --interface "$nic" --silent --fail --max-time 3 "http://$peer:18080/"; }
  for _ in {1..16}; do
    if answer=$(query) && [[ $answer == "$peer_id" ]]; then break; fi
    /bin/sleep 2
  done
  for _ in {1..12}; do
    if ! answer=$(query) || [[ $answer != "$peer_id" ]]; then
      /bin/ip neigh show dev "$nic"
      echo "No valid HTTP reply from the other PCIe host."
      exit 1
    fi
  done
  rx1=$(</sys/class/net/"$nic"/statistics/rx_packets)
  tx1=$(</sys/class/net/"$nic"/statistics/tx_packets)
  ((rx1 > rx0 && tx1 > tx0))
  printf 'ZERO_TRUST_PCIE_HOST_TRAFFIC_PASS 12/12 RX %d→%d TX %d→%d\n' "$rx0" "$rx1" "$tx0" "$tx1"
  # Keep serving while the other guest finishes its independent checks.
  /bin/sleep 30
fi
echo o > /proc/sysrq-trigger
INIT
chmod 0755 "$root/init"
(cd "$root" && find . -print0 | cpio --null -o -H newc --quiet) > "$t/initramfs"
serial=MT2643S01234
rc=0
budget=50s
if [[ $# == 8 ]]; then budget=165s; fi
timeout --kill-after=4s "$budget" "$qemu" \
  -machine q35,accel=kvm -cpu host -m 768 -bios "$bios" -L /usr/share/qemu \
  -nodefaults -display none -serial stdio -no-reboot \
  -kernel "/boot/vmlinuz-$k" -initrd "$t/initramfs" \
  -append 'console=ttyS0 rdinit=/init panic=2 sysrq_always_enabled=1' \
  -netdev "$netdev" -netdev user,id=p1,restrict=on \
  -device "igb,id=pf0,netdev=p0,addr=0x4.0,romfile=,multifunction=on,x-vpd-serial=$serial,x-vf-loopback=off,x-pcie-ari-nextfn-1=on" \
  -device "igb,id=pf1,netdev=p1,addr=0x4.1,romfile=,x-vpd-serial=$serial,x-vf-loopback=off" \
  > "$t/console" 2>&1 || rc=$?
if (( rc != 0 )) || ! grep -Fxq 'ZERO_TRUST_HOST_DRIVER_PASS' <(tr -d '\r' < "$t/console"); then
  grep -Ei 'igb|insmod|kernel panic|not found|zero_trust|permission denied|invalid module' "$t/console" | tail -22 >&2
  exit 1
fi
grep -E '^PCI .* bound to igb:' "$t/console" | tr -d '\r'
if [[ $# == 8 ]]; then
  if ! grep -E '^ZERO_TRUST_PCIE_HOST_TRAFFIC_PASS 12/12 ' "$t/console" | tr -d '\r'; then
    grep -Ei 'listen|No valid HTTP|FAILED|cannot|error|permission denied' "$t/console" | tail -22 >&2 || true
    exit 1
  fi
fi
