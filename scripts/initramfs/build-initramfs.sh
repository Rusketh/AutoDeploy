#!/usr/bin/env bash
# scripts/initramfs/build-initramfs.sh
#
# Build a minimal initramfs that boots straight into autodeploy-boot.
#
# This script is what AutoDeploy's CI (.github/workflows/build-bootimage.yml)
# runs to produce the prebuilt `autodeploy-initrd` release asset, so most
# operators NEVER run it themselves -- they just fetch the prebuilt
# kernel + initrd (scripts/fetch-ipxe.sh / the installer do this). Run it
# by hand only if you want to customise the image.
#
# Requirements on the build host:
#   - bash, cpio, gzip
#   - Go toolchain (to compile the Boot Client)
#   - a Linux kernel whose MODULES are installed under
#     /lib/modules/<version>/ (so the image can drive the target's NIC
#     and disk). Defaults to the running kernel; override with
#     KERNEL_VERSION=<ver>.
#   - the tools the Boot Client shells out to at runtime:
#         busybox (sh + core utilities)
#         modprobe / depmod (kmod)        -- load NIC/disk drivers
#         sgdisk (gptfdisk)        -- partition the target disk
#         mkfs.fat (dosfstools)    -- format the FAT32 boot partition
#         efibootmgr               -- register the boot partition w/ firmware
#         unzip                    -- expand driver packages onto the media
# AutoDeploy deploys by staging a bootable copy of the install media onto
# a single FAT32 partition (boot-the-media); the oversized install.wim is
# split into .swm parts server-side, so no NTFS/wimlib is needed here.
#   The script copies whichever it can find from the build host; missing
#   tools are reported.
#
# Output: build/initrd.img (compressed cpio) and a list of what was
# bundled. Pair it with the matching kernel image (the CI workflow ships
# /boot/vmlinuz-<version> as `autodeploy-kernel`).
#
# Env:
#   KERNEL_VERSION   kernel modules to bundle (default: $(uname -r))
#   OUT_DIR          where to write initrd.img (default: <repo>/build)
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
BUILD="${OUT_DIR:-$ROOT/build}"
ROOTFS="$BUILD/initramfs-root"
OUT="$BUILD/initrd.img"
KVER="${KERNEL_VERSION:-$(uname -r)}"
MODSRC="/lib/modules/$KVER"

rm -rf "$ROOTFS"
mkdir -p "$BUILD"
mkdir -p "$ROOTFS"/{bin,sbin,etc,proc,sys,dev,run,tmp,mnt,usr/bin,usr/sbin,lib,lib64}

# Build the Boot Client static binary.
make -C "$ROOT/boot-client" build
install -m 0755 "$ROOT/boot-client/bin/autodeploy-boot" "$ROOTFS/sbin/autodeploy-boot"

# Pull in a tiny set of host tools so the imaging plan can run. We copy
# the binary and any dynamically-linked libraries it needs.
copy_with_libs() {
    local bin="$1"
    if [ ! -x "$bin" ]; then return 1; fi
    install -D -m 0755 "$bin" "$ROOTFS$bin"
    if command -v ldd >/dev/null 2>&1; then
        ldd "$bin" 2>/dev/null | awk '{print $3}' | grep -E '^/' | while read -r lib; do
            install -D -m 0755 "$lib" "$ROOTFS$lib"
        done
        # Loaders.
        for loader in /lib64/ld-linux-x86-64.so.2 /lib/ld-linux.so.2 \
                      /lib/ld-linux-aarch64.so.1; do
            [ -e "$loader" ] && install -D -m 0755 "$loader" "$ROOTFS$loader"
        done
    fi
    return 0
}

missing=()
# Copy tools from KNOWN, explicit paths. This deliberately mirrors the
# long-proven layout: busybox + core applets under /bin, kmod
# (modprobe/depmod/insmod) and the imaging tools under /sbin. An earlier
# attempt to "resolve by name" pushed these into /usr/bin|/usr/sbin on a
# usr-merged build host, which broke the /bin/busybox applet links (kernel
# panic, no /bin/sh) and the kmod module-load path (Invalid ELF magic --
# the wrong loader ran). Explicit paths avoid all of that.
#
# busybox first -- it backstops any named tool the host provides only as a
# busybox applet.
for tool in /bin/busybox \
            /bin/sh /bin/mkdir /bin/mount /bin/umount /bin/cp /bin/sleep /bin/cat \
            /sbin/modprobe /sbin/depmod /sbin/insmod \
            /sbin/ip /sbin/udhcpc \
            /sbin/sgdisk /sbin/mkfs.fat /sbin/reboot \
            /usr/bin/unzip; do
    if ! copy_with_libs "$tool" 2>/dev/null; then
        missing+=("$tool")
    fi
done

# efibootmgr registers the staged boot partition with the firmware. Its
# location varies a lot -- /usr/sbin on older Debian, /usr/bin on
# sbin-merged systems (incl. recent GitHub runners), sometimes /sbin. Find
# it via PATH (command -v), with explicit dirs as a fallback. (command -v
# is safe here -- unlike busybox, efibootmgr is a single standalone binary,
# so there's no /bin/busybox-placement concern.)
EFIBOOTMGR="$(command -v efibootmgr 2>/dev/null || true)"
if [ -z "$EFIBOOTMGR" ]; then
    for d in /usr/sbin /sbin /usr/bin /bin /usr/local/sbin /usr/local/bin; do
        [ -x "$d/efibootmgr" ] && { EFIBOOTMGR="$d/efibootmgr"; break; }
    done
fi
if [ -z "$EFIBOOTMGR" ] || ! copy_with_libs "$EFIBOOTMGR" 2>/dev/null; then
    missing+=("efibootmgr")
fi

# glibc gconv (character-set conversion) modules. iconv dlopen()s these at
# runtime, so ldd never lists them and copy_with_libs above can't pull them in.
# mkfs.fat iconv-converts the FAT volume label ("-n ADBOOT") from codepage 850;
# without the modules iconv_open fails with "cannot initialize conversion from
# codepage 850 to ANSI_X3.4" and the format step dies. Copy the whole gconv
# directory (the .so modules plus the gconv-modules config and cache) to the
# same absolute path so glibc's built-in module search finds it -- no
# GCONV_PATH needed. The modules link only against libc, already bundled.
gconv_marker="$(find /usr/lib /lib \( -name gconv-modules -o -name gconv-modules.cache \) -type f 2>/dev/null | head -1)"
gconv_dir=""
[ -n "$gconv_marker" ] && gconv_dir="$(dirname "$gconv_marker")"
if [ -z "$gconv_dir" ]; then
    for cand in "/usr/lib/$(uname -m)-linux-gnu/gconv" /usr/lib/gconv "/lib/$(uname -m)-linux-gnu/gconv"; do
        [ -d "$cand" ] && { gconv_dir="$cand"; break; }
    done
fi
if [ -n "$gconv_dir" ] && [ -d "$gconv_dir" ]; then
    mkdir -p "$ROOTFS$gconv_dir"
    cp -a "$gconv_dir/." "$ROOTFS$gconv_dir/"
else
    echo "WARNING: glibc gconv modules not found on the build host; mkfs.fat" >&2
    echo "         FAT-label conversion will fail in the initramfs (iconv)." >&2
fi

# ethtool lets init disable NIC hardware offloads on USB Ethernet adapters
# (the Realtek r8152 / RTL8153 large-transfer stall workaround). Optional: a
# missing ethtool just means USB-NIC offloads stay on, so warn rather than
# fail the build. Resolved like efibootmgr (a single standalone binary).
ETHTOOL="$(command -v ethtool 2>/dev/null || true)"
if [ -z "$ETHTOOL" ]; then
    for d in /usr/sbin /sbin /usr/bin /bin /usr/local/sbin; do
        [ -x "$d/ethtool" ] && { ETHTOOL="$d/ethtool"; break; }
    done
fi
if [ -n "$ETHTOOL" ]; then
    copy_with_libs "$ETHTOOL" 2>/dev/null || echo "  WARN: could not bundle ethtool" >&2
else
    echo "  WARN: ethtool not on build host; USB-NIC offload workaround disabled" >&2
fi

# Safety net: if busybox somehow landed outside /bin (e.g. a host that
# only ships it under /usr/bin), put it at /bin/busybox so the applet
# symlinks below (and /bin/sh) resolve.
if [ ! -e "$ROOTFS/bin/busybox" ]; then
    for cand in usr/bin/busybox sbin/busybox usr/sbin/busybox; do
        if [ -e "$ROOTFS/$cand" ]; then
            install -D -m 0755 "$ROOTFS/$cand" "$ROOTFS/bin/busybox"
            break
        fi
    done
fi

# If busybox is present, symlink the core applets we rely on so the init
# script works even when the host didn't ship standalone binaries. ip and
# udhcpc are busybox applets on most build hosts; the symlinks make them
# available even when no standalone binary was found above.
if [ -x "$ROOTFS/bin/busybox" ]; then
    for applet in sh mkdir mount umount cp sleep cat ls grep basename sync \
                  unzip modprobe depmod insmod reboot setsid cttyhack readlink \
                  ip ifconfig route udhcpc; do
        [ -e "$ROOTFS/bin/$applet" ] || ln -sf busybox "$ROOTFS/bin/$applet"
    done
fi

# Hard requirement: /init starts with #!/bin/sh, so /bin/sh MUST exist or
# the kernel panics at boot with "Failed to execute /init (error -2) ...
# No working init found". Guarantee it, and fail the BUILD loudly if we
# somehow can't -- a build error is far cheaper than a panic on the rig.
[ -e "$ROOTFS/bin/sh" ] || ln -sf busybox "$ROOTFS/bin/sh"
if [ ! -e "$ROOTFS/bin/sh" ]; then
    echo "FATAL: /bin/sh is missing from the initramfs; /init would not exec." >&2
    echo "       busybox was not bundled at $ROOTFS/bin/busybox." >&2
    exit 1
fi

# A working module loader is as critical as the imaging tools. The init
# script loads every NIC / disk / eMMC driver with `modprobe`; if no usable
# modprobe is bundled, that loop is a SILENT no-op (errors go to /dev/null)
# and the image only ever sees drivers built into the kernel. The tell-tale
# on the rig is a fallback shell where `modprobe` is "not found" and
# /sys/block shows only loop devices -- no disk, so the deploy reports "no
# usable target disk found". (Networking can still work if the NIC's driver
# is built in, which masks the problem until imaging.)
#
# The explicit-path copy above grabs /sbin/modprobe on usr-merged hosts;
# fall back to finding kmod anywhere if it didn't, then guarantee a loader
# (real kmod, or a busybox with the modprobe applet) or FAIL THE BUILD.
if [ ! -x "$ROOTFS/sbin/modprobe" ] && [ ! -x "$ROOTFS/usr/sbin/modprobe" ] && [ ! -x "$ROOTFS/usr/bin/modprobe" ]; then
    MODPROBE="$(command -v modprobe 2>/dev/null || true)"
    if [ -z "$MODPROBE" ]; then
        for d in /sbin /usr/sbin /bin /usr/bin /usr/local/sbin; do
            [ -x "$d/modprobe" ] && { MODPROBE="$d/modprobe"; break; }
        done
    fi
    if [ -n "$MODPROBE" ]; then
        copy_with_libs "$MODPROBE" 2>/dev/null || true
        # kmod is one multi-call binary; depmod/insmod sit beside modprobe.
        for friend in depmod insmod; do
            fp="$(dirname "$MODPROBE")/$friend"
            [ -x "$fp" ] && copy_with_libs "$fp" 2>/dev/null || true
        done
    fi
fi
# Final guarantee: a real kmod modprobe (a regular file, not the busybox
# applet symlink), OR a busybox that actually carries the modprobe applet.
modprobe_ok=""
for d in sbin usr/sbin bin usr/bin; do
    if [ -f "$ROOTFS/$d/modprobe" ] && [ ! -L "$ROOTFS/$d/modprobe" ]; then
        modprobe_ok=1
        break
    fi
done
if [ -z "$modprobe_ok" ] && [ -x "$ROOTFS/bin/busybox" ]; then
    "$ROOTFS/bin/busybox" modprobe 2>&1 | grep -qi 'applet not found' || modprobe_ok=1
fi
if [ -z "$modprobe_ok" ]; then
    echo "FATAL: no working module loader (modprobe) was bundled." >&2
    echo "       The init script could not load NIC / disk / eMMC drivers, so the" >&2
    echo "       image would see no usable disk on real hardware (only loop devices)." >&2
    echo "       Install kmod on the build host:  apt-get install -y kmod" >&2
    exit 1
fi

# Critical imaging tools. Without these a deploy cannot partition (sgdisk),
# format (mkfs.fat) or make the disk bootable (efibootmgr) -- it would run
# all the way to the end and then die on the rig. Fail the BUILD instead,
# loudly, if any wasn't bundled (e.g. the build host lacked the package).
for need in sgdisk mkfs.fat efibootmgr; do
    found=""
    for d in bin sbin usr/bin usr/sbin; do
        [ -x "$ROOTFS/$d/$need" ] && { found=1; break; }
    done
    if [ -z "$found" ]; then
        echo "FATAL: required tool '$need' was not bundled into the initramfs." >&2
        echo "       Install it on the build host: apt-get install -y gdisk dosfstools efibootmgr" >&2
        exit 1
    fi
done

# busybox udhcpc needs a "default.script" to apply the lease it gets
# (set the IP, routes, DNS). Without it udhcpc obtains a lease but never
# configures the interface. This is the minimal script from busybox's
# examples, trimmed to what the Boot Client needs (address + gateway +
# resolv.conf).
install -d -m 0755 "$ROOTFS/usr/share/udhcpc"
cat > "$ROOTFS/usr/share/udhcpc/default.script" <<'DHCPSCRIPT'
#!/bin/sh
# busybox udhcpc callback. $1 is the phase: deconfig | bound | renew.
RESOLV=/etc/resolv.conf
case "$1" in
    deconfig)
        ip addr flush dev "$interface" 2>/dev/null
        ip link set "$interface" up 2>/dev/null
        ;;
    bound|renew)
        ip addr add "$ip/${mask:-24}" dev "$interface" 2>/dev/null || \
            ifconfig "$interface" "$ip" netmask "${subnet:-255.255.255.0}" 2>/dev/null
        if [ -n "$router" ]; then
            ip route del default 2>/dev/null
            ip route add default via "$router" dev "$interface" 2>/dev/null || \
                route add default gw "$router" 2>/dev/null
        fi
        : > "$RESOLV"
        [ -n "$domain" ] && echo "search $domain" >> "$RESOLV"
        for d in $dns; do echo "nameserver $d" >> "$RESOLV"; done
        ;;
esac
exit 0
DHCPSCRIPT
chmod 0755 "$ROOTFS/usr/share/udhcpc/default.script"

# Bundle kernel modules so the image can actually see the target's NIC
# and disks. The driver has to be loaded before we can DHCP the NIC --
# that's what init does below; this section just ships the modules.
#
# NOTE (UEFI Secure Boot): a Secure-Boot kernel runs in lockdown and loads
# only SIGNED modules. Build against a distro kernel whose modules are
# signed by a key it trusts (e.g. Ubuntu's linux-generic -> Canonical-
# signed) so they load on Secure Boot machines; out-of-tree / locally
# built modules are refused under Secure Boot.
#
# We copy the whole modules tree (minus the build/source dev symlinks)
# and re-run depmod against the staged root so modprobe can resolve
# dependencies at boot. Copying everything trades initrd size for "it
# just works on whatever hardware shows up" -- the dominant concern for
# a bare-metal imaging tool.
if [ -d "$MODSRC" ]; then
    echo "== Bundling kernel modules for $KVER =="
    mkdir -p "$ROOTFS/lib/modules"
    cp -a "$MODSRC" "$ROOTFS/lib/modules/$KVER"
    # Drop the dev symlinks -- they point at kernel headers we don't ship.
    rm -f "$ROOTFS/lib/modules/$KVER/build" "$ROOTFS/lib/modules/$KVER/source"
    if command -v depmod >/dev/null 2>&1; then
        depmod -b "$ROOTFS" "$KVER" 2>/dev/null || \
            echo "  WARN: depmod failed; modprobe dependency resolution may be limited" >&2
    fi
else
    echo "  WARN: no modules found at $MODSRC -- the image will only work" >&2
    echo "        if the kernel has the target NIC/disk drivers built in." >&2
    echo "        Set KERNEL_VERSION to a kernel whose modules are installed." >&2
fi

# Minimal init: mount the virtual filesystems, load the drivers needed to
# reach the network and the disks, then hand off to autodeploy-boot.
cat > "$ROOTFS/init" <<'INIT'
#!/bin/sh
export PATH=/sbin:/usr/sbin:/bin:/usr/bin
mount -t proc proc /proc 2>/dev/null
mount -t sysfs sysfs /sys 2>/dev/null
mount -t devtmpfs devtmpfs /dev 2>/dev/null
# efivarfs lets efibootmgr register the staged boot partition with the
# firmware. Absent/failing on legacy-BIOS hosts -- harmless there.
mount -t efivarfs efivarfs /sys/firmware/efi/efivars 2>/dev/null

echo
echo "=== AutoDeploy Boot Client (initramfs) ==="

# Load the drivers the Boot Client needs to see the NIC, disks, and the
# keyboard. modprobe silently ignores modules that are absent or already
# built in, so this same list is safe across hypervisors and bare metal.
#
# The NIC set covers PCI(e) cards AND USB Ethernet adapters (laptop
# dongles and docks). A Dell USB-C / USB 3.0 to Gigabit adapter, for
# example, is a Realtek RTL8153 driven by r8152 -- NOT r8169, which is the
# PCI part. Without a USB-Ethernet driver such a machine chainloads iPXE
# fine (the firmware drives the NIC) but has no netdev once Linux takes
# over, so the DHCP loop below finds nothing and the menu never loads.
#
# The disk set includes `vmd`: on modern Intel machines (and most Dell
# machines shipped with "RAID On") the NVMe drive sits behind the Intel
# Volume Management Device. Without the vmd driver loaded FIRST, the nvme
# driver sees nothing, no /dev/nvme* appears, and the Boot Client reports
# "no usable target disk found". vmd must precede nvme so the controller is
# up before nvme probes.
#
# VMware (ESXi / Workstation) guests need their own paravirtual drivers:
# vmxnet3 for the default VMXNET3 adapter and vmw_pvscsi / mptsas / mptspi
# for the PVSCSI, LSI Logic SAS and LSI Logic Parallel disk controllers.
# Without them an ESXi VM chainloads iPXE fine (the firmware drives the
# NIC) but Linux sees no netdev ("network is unreachable") and no disk
# (/sys/block holds only loop* and sr0).
#
# It also includes the MMC/SDHCI set: many small/education machines (e.g.
# the Dell Latitude 3190, an Intel Gemini Lake device) boot from soldered
# eMMC, which appears as /dev/mmcblk0 -- but ONLY if the SDHCI host
# controller driver is loaded. sdhci-acpi drives the eMMC on these Intel
# SoCs; without it /sys/block is empty and the deploy reports "no usable
# target disk found", exactly like the VMD case.
#
# Resolve the module loader to an ABSOLUTE command once. A bare-name PATH
# lookup of "modprobe" has bitten us (a fallback shell showing "modprobe not
# found" while /sys/block held only loop devices -- modules never loaded, so
# only kernel-built-in drivers worked: NIC up via a built-in driver, but no
# disk). An absolute path sidesteps any PATH gap, and a loud warning makes a
# driverless boot obvious instead of a silent no-op.
MODPROBE=""
for cand in /sbin/modprobe /usr/sbin/modprobe /bin/modprobe /usr/bin/modprobe; do
    [ -x "$cand" ] && { MODPROBE="$cand"; break; }
done
if [ -z "$MODPROBE" ] && [ -x /bin/busybox ]; then
    /bin/busybox modprobe 2>&1 | grep -qi 'applet not found' || MODPROBE="/bin/busybox modprobe"
fi
if [ -z "$MODPROBE" ]; then
    echo "WARNING: no modprobe in this boot image -- only built-in drivers will load."
    echo "         Imaging will likely fail with 'no usable target disk found'."
    echo "         Rebuild the boot image (the build host was missing kmod)."
fi
load_mod() { [ -n "$MODPROBE" ] && $MODPROBE "$1" 2>/dev/null; }
for m in \
    hv_vmbus hv_netvsc hv_storvsc \
    vmxnet3 vmw_pvscsi mptbase mptscsih mptspi mptsas \
    virtio virtio_pci virtio_net virtio_blk virtio_scsi \
    e1000 e1000e igb igc ixgbe i40e tg3 r8169 atlantic \
    bnx2 bnx2x bnxt_en mlx4_en mlx5_core \
    usbnet mii r8152 ax88179_178a asix cdc_ether cdc_ncm cdc_subset r8153_ecm \
    ahci libahci ata_piix vmd nvme nvme_core \
    mmc_core mmc_block sdhci sdhci_pci sdhci_acpi cqhci \
    sd_mod sr_mod usb_storage xhci_pci ehci_pci \
    vfat nls_cp437 nls_iso8859_1 ntfs3 fuse \
    hyperv_keyboard hid_hyperv \
    serio i8042 atkbd libps2 \
    usbhid hid hid_generic uhci_hcd ohci_hcd xhci_hcd ehci_hcd \
    evdev vmmouse usbmouse \
    efifb simpledrm vesafb \
    vmwgfx hyperv_fb bochs_drm cirrus qxl virtio_gpu; do
    load_mod "$m"
done

# Synthetic NICs (Hyper-V, virtio) can take a moment to enumerate after
# the driver loads; give them a beat before we look for an interface.
sleep 2

# Bring up networking. The Boot Client speaks HTTP to the server but does
# NOT configure the interface itself, so init must DHCP a lease first --
# otherwise every server call fails and the menu never appears.
echo "Bringing up network..."
mkdir -p /etc/udhcpc

# USB NICs (dongles / docks) can take several seconds to enumerate after
# their driver loads -- the netdev simply isn't present yet. Wait briefly
# for a non-loopback interface to appear before trying to configure one.
for wait in 1 2 3 4 5 6 7 8; do
    found=0
    for dev in /sys/class/net/*; do
        [ -e "$dev" ] || continue
        [ "${dev##*/}" = "lo" ] && continue
        found=1
    done
    [ "$found" = "1" ] && break
    sleep 1
done

# USB NIC driver binding + diagnostics. The adapter already pulled the kernel
# and initrd over iPXE/firmware to get us here, so the hardware, cable and
# link handle large transfers fine -- a stall now is the LINUX side. Two
# things to get right before we lean on it:
#   1. Bind the proper VENDOR driver. A Realtek RTL8153 (idVendor 0bda) driven
#      by a generic CDC driver (cdc_ether / cdc_ncm / r8153_ecm) rather than
#      r8152 passes small packets but stalls sustained transfers -- exactly the
#      "menu works, payload download hangs" symptom. If one landed on a CDC
#      driver, move it to r8152.
#   2. Print what each USB NIC is actually running -- driver, USB link speed
#      (480 = USB 2.0, 5000 = USB 3.0), MTU, carrier -- so a stall is
#      diagnosable from the console instead of guessed at.
rebound=0
for dev in /sys/class/net/*; do
    [ -e "$dev" ] || continue
    ifc=${dev##*/}
    [ "$ifc" = "lo" ] && continue
    devpath="$(readlink -f "$dev/device" 2>/dev/null)"
    case "$devpath" in *usb*) : ;; *) continue ;; esac
    drv="$(readlink -f "$dev/device/driver" 2>/dev/null)"; drv=${drv##*/}
    intf=${devpath##*/}     # USB interface, e.g. 1-1:1.0
    usbdev=${devpath%/*}    # USB device dir, e.g. .../1-1 (holds idVendor)
    vid="$(cat "$usbdev/idVendor" 2>/dev/null)"
    # USB link speed (Mbps) from the nearest 'speed' file up the chain.
    spd=""; p="$devpath"
    while [ -n "$p" ]; do
        case "$p" in *usb*) : ;; *) break ;; esac
        [ -f "$p/speed" ] && { spd="$(cat "$p/speed" 2>/dev/null)"; break; }
        p="${p%/*}"
    done
    echo "  USB NIC $ifc: driver=${drv:-none} vendor=${vid:-?} usb_speed=${spd:-?}Mbps mtu=$(cat "$dev/mtu" 2>/dev/null) carrier=$(cat "$dev/carrier" 2>/dev/null)"
    # Realtek (0bda) on a generic CDC driver -> rebind to the r8152 vendor
    # driver. Gated on the Realtek vendor id so an ASIX/other genuinely-CDC
    # adapter is never disturbed. Best-effort: if r8152 can't claim it the
    # link is no worse off than it was.
    if [ "$vid" = "0bda" ] && [ -d /sys/bus/usb/drivers/r8152 ]; then
        case "$drv" in
            cdc_ether|cdc_ncm|cdc_subset|r8153_ecm)
                echo "    $ifc: Realtek on $drv -> rebinding to r8152 (vendor driver)"
                echo -n "$intf" > "/sys/bus/usb/drivers/$drv/unbind" 2>/dev/null
                echo -n "$intf" > /sys/bus/usb/drivers/r8152/bind 2>/dev/null
                rebound=1
                ;;
        esac
    fi
done
# A rebind tears the old netdev down and brings a new one up; give it a moment
# to enumerate before the offload/autosuspend and DHCP loops below re-scan.
[ "$rebound" = "1" ] && sleep 2

# USB Ethernet adapters (notably Realtek r8152 / RTL8153) can stall large
# transfers two ways on some kernels: with hardware offloads enabled (small
# packets pass but a multi-MB/GB download hangs partway), and when the device
# autosuspends during a lull in the copy and the link never wakes. Both leave
# imaging looping on "Network interrupted - retrying". Turn offloads off on
# USB NICs only (PCIe NICs keep theirs for throughput) and pin the USB device
# (and its parents) awake. Best-effort; the offload step needs ethtool and is
# skipped silently when it or the device link is absent. usbcore.autosuspend=-1
# on the kernel cmdline is the primary autosuspend fix; this is the per-device
# fallback for a host booting a cached boot.ipxe that predates that cmdline.
for dev in /sys/class/net/*; do
    [ -e "$dev" ] || continue
    ifc=${dev##*/}
    [ "$ifc" = "lo" ] && continue
    devpath="$(readlink -f "$dev/device" 2>/dev/null)"
    case "$devpath" in
        *usb*)
            if ethtool -K "$ifc" tso off gso off gro off tx off rx off sg off 2>/dev/null; then
                echo "  USB NIC $ifc: disabled hardware offloads (r8152 stall workaround)"
            fi
            # Walk from the netdev's device up its USB parent chain, writing
            # "on" to each power/control to disable runtime autosuspend. Uses
            # ${p%/*} (POSIX) to climb, so no dirname applet is needed; stops
            # once the path leaves USB or empties.
            p="$devpath"
            while [ -n "$p" ]; do
                case "$p" in *usb*) : ;; *) break ;; esac
                [ -e "$p/power/control" ] && echo on > "$p/power/control" 2>/dev/null
                p="${p%/*}"
            done
            ;;
    esac
done

# DHCP on the first non-loopback link that comes up. -n: give up if no
# lease (don't background-retry forever); we then loop over interfaces.
GOTNET=0
for try in 1 2 3 4 5; do
    for dev in /sys/class/net/*; do
        [ -e "$dev" ] || continue
        ifc=${dev##*/}
        [ "$ifc" = "lo" ] && continue
        # Bring the link up inside the loop, not just once up front, so an
        # interface that enumerated late (USB again) still gets set up.
        ip link set "$ifc" up 2>/dev/null
        # Wait for carrier before DHCP. A link that just came up -- a USB
        # NIC re-initialising, or a switch port still converging spanning
        # tree -- silently drops DISCOVERs until it forwards. This is the
        # classic "firmware DHCP worked but ours times out" race. Links
        # already up (Hyper-V/virtio) read carrier=1 at once and skip it.
        for c in 1 2 3 4 5; do
            [ "$(cat "/sys/class/net/$ifc/carrier" 2>/dev/null)" = "1" ] && break
            sleep 1
        done
        udhcpc -i "$ifc" -n -q -t 5 -T 3 \
            -s /usr/share/udhcpc/default.script >/dev/null 2>&1 && GOTNET=1
        # An interface with an IPv4 address is good enough to proceed.
        ip addr show "$ifc" 2>/dev/null | grep -q 'inet ' && GOTNET=1
    done
    [ "$GOTNET" = "1" ] && break
    echo "  no lease yet (attempt $try/5); retrying..."
    sleep 2
done
if [ "$GOTNET" != "1" ]; then
    echo "  WARNING: no DHCP lease obtained; the Boot Client will likely"
    echo "  fail to reach the server. Check the VM is on a bridged/external"
    echo "  switch that can reach AutoDeploy."
fi
echo "Network state:"
ip -4 addr show 2>/dev/null | grep -E 'inet |^[0-9]+:' || true

# Kernel command line carries autodeploy.server=... and autodeploy.uuid=...
# from the iPXE script; convert to flags.
SERVER=""
for arg in $(cat /proc/cmdline); do
    case "$arg" in
        autodeploy.server=*) SERVER="${arg#autodeploy.server=}" ;;
    esac
done

echo "Server: ${SERVER:-<unset>}"
# Hide the console from the user so the graphical UI owns the display:
# silence kernel log messages to the screen and blank the blinking text
# cursor. The GUI repaints the whole framebuffer; these stop kernel
# messages / the cursor bleeding through before it starts. All best-effort.
echo 0 > /proc/sys/kernel/printk 2>/dev/null || true
printf '\033[2J\033[H\033[?25l' > /dev/console 2>/dev/null || true
/sbin/autodeploy-boot --server "${SERVER:-}" menu

# If the Boot Client returns (error, or operator quit), don't panic as
# PID 1 -- drop to a shell so the screen stays up and is debuggable.
# Restore the cursor + kernel messages for the fallback shell.
printf '\033[?25h' > /dev/console 2>/dev/null || true
echo 7 > /proc/sys/kernel/printk 2>/dev/null || true
echo
echo "autodeploy-boot exited; dropping to a shell."
# Give the fallback shell a controlling terminal so it's actually usable:
# without one busybox prints "can't access tty: job control turned off"
# and you can't type. setsid+cttyhack claim the console as the ctty; if
# this build's busybox lacks those applets the call just returns and we
# fall back to a plain (non-job-control) shell, exactly as before.
setsid cttyhack /bin/sh 2>/dev/null
exec /bin/sh
INIT
chmod 0755 "$ROOTFS/init"

# CPU baseline guard. The image boots on whatever x86-64 hardware shows up,
# so every bundled program and library must run on a baseline x86-64 CPU. A
# build host whose libraries target a higher level (Ubuntu 26.04 builds glibc
# for x86-64-v3 / AVX2) produces an image whose /init dies with SIGILL --
# "Attempted to kill init! exitcode=0x00000004" -- on any CPU without AVX2.
# Fail the BUILD instead of shipping that. Kernel modules are skipped (they
# are not userspace ELF executables).
if command -v readelf >/dev/null 2>&1; then
    isa_bad=""
    while IFS= read -r -d '' f; do
        [ "$(head -c4 "$f" 2>/dev/null)" = "$(printf '\177ELF')" ] || continue
        lv="$(readelf -n "$f" 2>/dev/null | grep -i 'ISA needed' | grep -oE 'x86-64-v[234]' | sort -u | tr '\n' ' ' || true)"
        [ -n "$lv" ] && isa_bad="$isa_bad
  ${f#"$ROOTFS"/}: needs $lv"
    done < <(find "$ROOTFS" -type f -not -path "$ROOTFS/lib/modules/*" -print0)
    if [ -n "$isa_bad" ]; then
        echo "FATAL: bundled binaries need a newer CPU than baseline x86-64:$isa_bad" >&2
        echo "       The image would crash at boot (SIGILL) on CPUs without these" >&2
        echo "       features. Build on a host with baseline libraries (e.g. Ubuntu 24.04)." >&2
        exit 1
    fi
else
    echo "  WARN: readelf not found; skipped the CPU baseline check" >&2
fi

# Pack.
cd "$ROOTFS"
find . -print0 | cpio --null --create --format=newc 2>/dev/null | gzip -9 > "$OUT"

echo
echo "Built $OUT ($(du -h "$OUT" | cut -f1))"
if [ ${#missing[@]} -gt 0 ]; then
    echo "WARNING: missing tools (host may not have them):"
    for m in "${missing[@]}"; do echo "  - $m"; done
fi
echo
echo "Next steps:"
echo "  1. Place $OUT and the matching vmlinuz at AUTODEPLOY_DATA_DIR/ipxe/"
echo "     as autodeploy-initrd and autodeploy-kernel respectively."
echo "     (Most operators skip this -- fetch-ipxe.sh / the installer pull"
echo "     the prebuilt kernel + initrd from the GitHub release.)"
echo "  2. Point your DHCP server's bootfile at one of the iPXE binaries;"
echo "     the server serves autoexec.ipxe and chains to /ipxe/boot.ipxe."
