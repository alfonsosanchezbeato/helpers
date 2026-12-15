#!/bin/sh -exu

# Runs an arm64 image with UEFI (secure boot vars) and a software TPM.
#
# To install dependencies:
# Debian/Ubuntu: sudo apt install qemu-system-arm qemu-efi-aarch64 swtpm swtpm-tools
# MacOS:         brew install qemu swtpm
#
# The TPM is provided by a swtpm process started by this script. TPM state is
# persisted in ./tpm2-00.permall (delete it to reset the TPM). When there is no
# state, or when installing from an ISO (see ISO_PATH below), the state is
# (re)created with swtpm_setup and only the PCR banks in TPM_PCR_BANKS (sha256
# by default). Without swtpm_setup, swtpm activates all four banks, and the
# four digests per event make the boot overflow the 64 KiB TCG event log of
# AAVMF before the kernel is measured. PCR4/PCR5 then no longer match the
# log, which breaks TPM-backed FDE (snapd reports no-suitable-pcr-bank).
#
# UEFI variables are read/written from ./AAVMF_VARS.ms.fd by default (copy it
# from /usr/share/AAVMF/ on Debian/Ubuntu). Override with UEFI_VARS=<file>. It
# must have the same size as the firmware code file (64 MiB usually).
#
# The UEFI firmware code is searched for in the usual system locations. Override
# with UEFI_CODE=<file>, e.g. to use the AAVMF_CODE.fd that matches the vars
# file when the system one does not (as happens on MacOS with Homebrew).
#
# MacOS: Homebrew has no UEFI vars with Microsoft keys, so take both firmware
# files from the Ubuntu qemu-efi-aarch64 package. Pick a version from
# https://archive.ubuntu.com/ubuntu/pool/main/e/edk2/ and run (needs zstd, as
# bsdtar cannot decompress the data.tar.zst member):
#   brew install zstd
#   deb=qemu-efi-aarch64_<version>_all.deb
#   curl -LO https://archive.ubuntu.com/ubuntu/pool/main/e/edk2/"$deb"
#   mkdir aavmf && tar -xf "$deb" -C aavmf data.tar.zst
#   zstd -dc aavmf/data.tar.zst | tar -xf - -C aavmf ./usr/share/AAVMF
#   cp -L aavmf/usr/share/AAVMF/AAVMF_CODE.fd \
#       aavmf/usr/share/AAVMF/AAVMF_VARS.ms.fd .
#   rm -rf aavmf "$deb"
#   UEFI_CODE=AAVMF_CODE.fd ./run-tpm-arm64.sh <image>
#
# To install from an ISO, as run-iso-arm64.sh does, set ISO_PATH=<iso>. Then
# <image_file> is (re)created as an empty disk of DISK_SIZE (75G by default)
# and the ISO is attached as a CD-ROM. Note that this wipes <image_file> and
# resets the TPM.
#
# The ISO boots after the disk by default. For TPM-backed FDE installs, set
# ISO_BOOT_FIRST=1 so the ISO boots first: otherwise the firmware tries the
# empty disk before the ISO, and the measured "Returning from EFI
# Application" event makes snapd reject PCR4 (tpm-pcr-unusable). The VM then
# boots the ISO again after the install, so power it off when the installer
# finishes (e.g. with the offwhendone kernel parameter) and boot the installed
# system by running this script again without ISO_PATH.
#
# MacOS: the Ubuntu 2026.05 AAVMF firmware hangs under HVF after "Start boot
# option" (the vCPU sits in WFI forever), so use the default TCG accelerator
# with it, or the Homebrew firmware (which has no Secure Boot keys) with HVF.

if [ $# -lt 1 ]; then
    printf "Usage: %s <image_file> <more_qemu_options>\n" "$(basename "$0")"
    exit 1
fi
image=$1
shift

# See run-arm64.sh for details on these defaults.
: "${QEMU_ACCEL:=tcg,thread=multi}"
# QEMU_CPU: use max or cortex-a57 on x86
: "${QEMU_CPU:=max}"
: "${QEMU_SMP:=2}"
: "${QEMU_MEM:=4096}"
: "${QEMU_PORT:=8022}"
: "${UEFI_VARS:=AAVMF_VARS.ms.fd}"
: "${ISO_PATH:=}"
: "${DISK_SIZE:=75G}"
: "${TPM_PCR_BANKS:=sha256}"
: "${ISO_BOOT_FIRST:=0}"
disk_bootindex=1

if [ -n "$ISO_PATH" ] && [ ! -f "$ISO_PATH" ]; then
    printf "ISO file not found (%s)\n" "$ISO_PATH" >&2
    exit 1
fi

if [ ! -f "$UEFI_VARS" ]; then
    printf "Please copy around UEFI vars file (%s)\n" "$UEFI_VARS" >&2
    exit 1
fi

if ! command -v swtpm >/dev/null 2>&1; then
    printf "swtpm not found, please install it\n" >&2
    exit 1
fi

if [ ! -f tpm2-00.permall ] || [ -n "$ISO_PATH" ]; then
    if ! command -v swtpm_setup >/dev/null 2>&1; then
        printf "swtpm_setup not found, please install it (swtpm-tools)\n" >&2
        exit 1
    fi
    # We restrict the bank types to avoid overfilling the 64KiB TPM event log.
    # This buffer's size is determined by UEFI (EDK2's MdeModulePkg.dec) so we
    # would need to recompile EDK to change it. The size issue appears if the
    # grub configuration file is big and the ran lines are all measured.
    swtpm_setup --tpm2 --tpmstate "$PWD" --pcr-banks "$TPM_PCR_BANKS" \
        --overwrite
fi

# RHEL-family QEMU packages use /usr/libexec/qemu-kvm for the native system
# emulator. Keep the upstream binary name for cross-architecture emulation.
if [ -z "${QEMU_BIN:-}" ]; then
    QEMU_BIN=qemu-system-aarch64
    if [ -f /etc/redhat-release ] && [ "$(uname -m)" = aarch64 ] && \
            [ -x /usr/libexec/qemu-kvm ]; then
        QEMU_BIN=/usr/libexec/qemu-kvm
    fi
fi

# Locate the aarch64 UEFI firmware. Search the well-known Linux AAVMF/edk2
# locations first, then the data dirs QEMU itself reports via "-L help" (this
# covers Homebrew/macOS regardless of the installed version). Only pflash
# images are valid here, as the vars are loaded in a second pflash unit.
firmware=${UEFI_CODE:-}
fw_names="AAVMF_CODE.fd QEMU_EFI-pflash.raw edk2-aarch64-code.fd"
fw_dirs="/usr/share/AAVMF /usr/share/qemu-efi-aarch64 /usr/share/edk2/aarch64 /usr/share/qemu"
fw_dirs="$fw_dirs $("$QEMU_BIN" -L help 2>/dev/null || true)"

for d in $fw_dirs; do
    [ -z "$firmware" ] || break
    [ -d "$d" ] || continue
    for n in $fw_names; do
        if [ -f "$d/$n" ]; then
            firmware=$d/$n
            break 2
        fi
    done
done

if [ -n "${UEFI_CODE:-}" ] && [ ! -f "$UEFI_CODE" ]; then
    printf "UEFI code file not found (%s)\n" "$UEFI_CODE" >&2
    exit 1
fi
if [ -z "$firmware" ]; then
    printf "Could not locate aarch64 UEFI pflash firmware\n" >&2
    exit 1
fi

if [ -n "$ISO_PATH" ]; then
    rm -f "$image"
    truncate -s "$DISK_SIZE" "$image"
    # Not using -cdrom: the disk has a bootindex, and with a boot order set
    # the firmware only connects the devices listed in it, so the ISO also
    # needs a bootindex. By default it comes after the disk, so that the
    # installed system boots after the installer reboots.
    if [ "$ISO_BOOT_FIRST" = 1 ]; then
        iso_bootindex=1
        disk_bootindex=2
    else
        iso_bootindex=2
    fi
    set -- -drive file="$ISO_PATH",if=none,format=raw,media=cdrom,readonly=on,id=cd0 \
        -device virtio-blk-pci,drive=cd0,bootindex="$iso_bootindex" "$@"
fi

# With HVF, the 1 KiB PPI RAM region of tpm-tis-device cannot be mapped with
# the 16 KiB host pages of Apple Silicon and QEMU aborts with HV_BAD_ARGUMENT,
# so disable the TPM Physical Presence Interface in that case.
tpm_dev_opts=tpmdev=tpm0
case "$QEMU_ACCEL" in
    hvf*) tpm_dev_opts=$tpm_dev_opts,ppi=off ;;
esac

# Socket in a short path in /tmp to keep within unix socket path length
# limits. TPM state is stored directly in the current directory.
sock_dir=$(mktemp -d /tmp/swtpm.XXXXXX)
tpm_sock=$sock_dir/swtpm-sock
swtpm_pid=

finish() {
    if [ -n "$swtpm_pid" ]; then
        kill "$swtpm_pid" 2>/dev/null || true
        wait "$swtpm_pid" 2>/dev/null || true
    fi
    rm -rf "$sock_dir"
}
trap finish EXIT

swtpm socket --tpm2 --tpmstate dir="$PWD" \
      --ctrl type=unixio,path="$tpm_sock" --terminate &
swtpm_pid=$!
i=0
while [ ! -S "$tpm_sock" ]; do
    i=$((i + 1))
    if [ "$i" -gt 50 ] || ! kill -0 "$swtpm_pid" 2>/dev/null; then
        printf "swtpm failed to start\n" >&2
        exit 1
    fi
    sleep 0.1
done

# Re: random numbers, see https://bugzilla.redhat.com/show_bug.cgi?id=1579518
# -device virtio-tablet to prevent mouse drift if using vnc
"$QEMU_BIN" -machine virt -accel "$QEMU_ACCEL" -cpu "$QEMU_CPU" \
                        -smp "$QEMU_SMP" -m "$QEMU_MEM" \
                        -drive file="$firmware",if=pflash,format=raw,unit=0,readonly=on \
                        -drive file="$UEFI_VARS",if=pflash,format=raw,unit=1 \
                        -netdev user,id=net0,hostfwd=tcp::"$QEMU_PORT"-:22 \
                        -device virtio-net-pci,netdev=net0 \
                        -drive file="$image",if=none,format=raw,id=disk1 \
                        -device virtio-blk-pci,drive=disk1,bootindex="$disk_bootindex",serial=DISK000A \
                        -chardev socket,id=chrtpm,path="$tpm_sock" \
                        -tpmdev emulator,id=tpm0,chardev=chrtpm \
                        -device tpm-tis-device,"$tpm_dev_opts" \
                        -object rng-random,filename=/dev/urandom,id=rng0 \
                        -device virtio-rng-pci,rng=rng0,id=rng-device0 \
                        -device virtio-gpu-pci \
                        -device qemu-xhci,id=xhci \
                        -device usb-kbd,bus=xhci.0 \
                        -device virtio-tablet \
                        -serial mon:stdio "$@"
