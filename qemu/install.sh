#!/usr/bin/env bash
# Builds the host's own qemu-kvm with the igb patches next to it and installs it on $HOST (an x86
# RHEL libvirt host) as /usr/libexec/qemu-kvm-bf3sim. The stock qemu-kvm is untouched; a host VM
# uses the patched one by naming it as its <emulator>.
#
# The patches give QEMU's igb NIC what a BlueField's host side has:
#   igb-vpd.patch             a VPD with the card's serial number (x-vpd-serial), and ARI so the
#                             two ports read as one dual-port card (x-pcie-ari-nextfn-1)
#   igb-no-vf-loopback.patch  no VF-to-VF switching inside the NIC (x-vf-loopback=false): all VF
#                             traffic goes out to the DPU, as through a BlueField's eswitch
#
# The build runs in a container of the host's release: UBI with the host's RHSM subscription on
# RHEL, or CentOS Stream's own image and repositories on CentOS Stream (as on a cloud, where RHEL
# comes through RHUI and its containers get no source RPMs). It takes a while, and is skipped
# when the installed binary was built from the same qemu-kvm and patches.
set -euo pipefail

HOST=${HOST:?the x86 hypervisor (ssh target)}
here="$(cd "$(dirname "$0")" && pwd)"
compat_patch=qemu-11.1-clang-unused-but-set-global.patch
patches=(igb-vpd.patch igb-no-vf-loopback.patch "$compat_patch")
work=/var/lib/dpusimaas-qemu
target=/usr/libexec/qemu-kvm-bf3sim

stamp=$(cd "$here" && cat "${patches[@]}" | sha256sum | cut -c1-16)
ssh "$HOST" "mkdir -p $work"
for p in "${patches[@]}"; do scp -q "$here/$p" "$HOST:$work/$p"; done

ssh "$HOST" "WORK=$work TARGET=$target STAMP=$stamp bash -s" <<'EOF'
set -euo pipefail
nvr=$(rpm -q --qf '%{VERSION}-%{RELEASE}' qemu-kvm)
# The dist tag (.el9_6) must match the installed qemu-kvm's: its modules only load into the same build.
dist=$(rpm -q --qf '%{RELEASE}' qemu-kvm | grep -o '\.el[0-9_]*')
image="registry.access.redhat.com/ubi$(rpm -E %rhel)/ubi:$(sed 's/.*release \([0-9.]*\).*/\1/' /etc/redhat-release)"
source_repo="rhel-$(rpm -E %rhel)-for-x86_64-appstream-source-rpms"
crb_repo="codeready-builder-for-rhel-$(rpm -E %rhel)-x86_64-rpms"
compat_patch=''
if . /etc/os-release && [ "$ID" = centos ]; then
    image="quay.io/centos/centos:stream$(rpm -E %rhel)"
    source_repo=appstream-source
    crb_repo=crb
    case "$nvr" in
        11.1.0-4.el10) compat_patch=qemu-11.1-clang-unused-but-set-global.patch ;;
    esac
fi
want="qemu-kvm-$nvr $STAMP"
if [ -x "$TARGET" ] && [ "$(cat "$TARGET.built-from" 2>/dev/null)" = "$want" ]; then
    echo "$TARGET is already built from $want"
    exit 0
fi
cache=$WORK/cache
if [ -r "$cache/BUILT_FROM" ] && [ "$(<"$cache/BUILT_FROM")" = "$want" ] &&
   (cd "$cache" && sha256sum --status -c SHA256SUMS); then
    install -m 0755 "$cache/qemu-kvm-bf3sim" "$TARGET"
    chcon -t qemu_exec_t "$TARGET"
    if capabilities=$("$TARGET" -device igb,help) &&
       grep -Fq x-vpd-serial <<<"$capabilities" && grep -Fq x-vf-loopback <<<"$capabilities"; then
        echo "$want" > "$TARGET.built-from"
        echo "Installed cached $TARGET from $want"
        exit 0
    fi
    echo "Cached binary failed runtime validation; building on this host" >&2
    rm -f "$TARGET" "$TARGET.built-from"
fi
echo "Building qemu-kvm-$nvr with the igb patches in $image (this takes a while)"
# Don't oversubscribe a small builder or run out of processes and threads on a large one.
jobs=$(nproc)
(( jobs <= 32 )) || jobs=32
podman run --rm --pids-limit=-1 --cgroups=disabled -v "$WORK:/work:Z" "$image" bash -euc "
    dnf -q -y install rpm-build dnf-plugins-core >/dev/null
    cd /work
    [ -f qemu-kvm-$nvr.src.rpm ] || dnf -q download --source --enablerepo=$source_repo qemu-kvm-$nvr
    rpm -i qemu-kvm-$nvr.src.rpm
    dnf -q -y builddep --enablerepo=$crb_repo ~/rpmbuild/SPECS/qemu-kvm.spec >/dev/null
    cp igb-vpd.patch igb-no-vf-loopback.patch ~/rpmbuild/SOURCES/
    last=\$(grep -n '^Patch[0-9]*:' ~/rpmbuild/SPECS/qemu-kvm.spec | tail -1 | cut -d: -f1)
    sed -i \"\${last}a Patch9999: igb-vpd.patch\nPatch10000: igb-no-vf-loopback.patch\" ~/rpmbuild/SPECS/qemu-kvm.spec
    if [ -n '$compat_patch' ]; then
        cp '$compat_patch' ~/rpmbuild/SOURCES/
        sed -i \"\$((last + 2))a Patch10001: $compat_patch\" ~/rpmbuild/SPECS/qemu-kvm.spec
    fi
    rpmbuild -bc --define 'dist $dist' --define '_smp_mflags -j$jobs' ~/rpmbuild/SPECS/qemu-kvm.spec > /work/build.log 2>&1 || {
        grep -n -m 12 -E 'error:|^FAILED:' /work/build.log || true
        tail -20 /work/build.log
        exit 1
    }
    cp ~/rpmbuild/BUILD/qemu-*/qemu_kvm_build/qemu-system-x86_64 /work/qemu-kvm-bf3sim
"
install -m 0755 "$WORK/qemu-kvm-bf3sim" "$TARGET"
chcon -t qemu_exec_t "$TARGET"
echo "$want" > "$TARGET.built-from"
"$TARGET" -device igb,help | grep -E 'x-vpd-serial|x-vf-loopback' >/dev/null
echo "Installed $TARGET (qemu-kvm-$nvr with the igb patches)"
EOF
