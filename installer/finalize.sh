#!/usr/bin/env bash
# Runs in Alpine only, AFTER interactive/unattended authorization, write and readback.
set -Eeuo pipefail
finalize_stage='Checking finalization prerequisites'
finalize_error_reported=0
report_stage() {
    echo "$finalize_stage"
    if [[ -n ${UBUNTU_CUSTOMIZER_STAGE_FILE:-} ]]; then
        printf '%s\n' "$finalize_stage" > "$UBUNTU_CUSTOMIZER_STAGE_FILE"
    fi
}
record_error() {
    local status=$1 line=$2 command=$3
    # BASH_COMMAND includes the entire here-document for chroot checks. Printing
    # its body buries the real tool error and fills the report's recent output.
    if [[ $command == *$'\n'* ]]; then
        command="${command%%$'\n'*} [script body omitted]"
    fi
    finalize_error_reported=1
    printf 'Finalization failed: %s (line %s, exit %s): %s\n' "$finalize_stage" "$line" "$status" "$command" >&2
    if [[ -n ${UBUNTU_CUSTOMIZER_ERROR_FILE:-} ]]; then
        printf 'line %s, exit %s: %s\n' "$line" "$status" "$command" >> "$UBUNTU_CUSTOMIZER_ERROR_FILE" || true
    fi
}
finalize_error() {
    local status=$1 line=$2 command=$3
    record_error "$status" "$line" "$command"
    exit "$status"
}
finalize_exit() {
    local status=$1 line=$2 command=$3
    if ((status != 0 && finalize_error_reported == 0)); then
        record_error "$status" "$line" "$command"
    fi
    if [[ ${cleanup_ready:-0} == 1 ]]; then
        cleanup || true
    fi
    exit "$status"
}
trap 'finalize_error "$?" "$LINENO" "$BASH_COMMAND"' ERR
trap 'finalize_exit "$?" "$LINENO" "$BASH_COMMAND"' EXIT
report_stage
[[ ${UBUNTU_CUSTOMIZER_WRITE_VERIFIED:-} == 1 && -f /etc/alpine-release && -s /media/installer/UBUNTU_CUSTOMIZER_MEDIA ]] || {
    echo 'Finalization is only available after the Live installer verifies its disk write.' >&2
    exit 1
}
disk=${1:?target disk}
build_id=${2:?build id}
target_user=${3:-ubuntu}
target_distro=${4:-ubuntu}
target_version=${5:-24.04}
[[ $target_user =~ ^[a-z][a-z0-9_-]{0,30}$ && $target_user != root && $target_user != daemon && $target_user != nobody ]]
case "$target_distro:$target_version" in
    ubuntu:24.04|debian:13) ;;
    *) echo 'Unsupported target system' >&2; exit 1 ;;
esac
[[ -b $disk && $disk =~ ^/dev/[a-zA-Z0-9/_-]+$ ]]
[[ $build_id =~ ^[a-zA-Z0-9][a-zA-Z0-9_.-]*$ ]]
target=/mnt/ubuntu-target
mkdir -p "$target"
mounted=()
cleanup() {
    local failed=0 item
    for ((item=${#mounted[@]}-1; item>=0; item--)); do
        umount --recursive "${mounted[item]}" || failed=1
    done
    return "$failed"
}
cleanup_ready=1
finalize_stage='Repairing GPT and randomizing partition GUIDs'
report_stage
sgdisk --move-second-header --randomize-guids "$disk"
finalize_stage='Expanding root partition to target disk size'
report_stage
parted --script "$disk" resizepart 3 100%
finalize_stage='Refreshing kernel partition table'
report_stage
partprobe "$disk"
finalize_stage='Locating root and EFI partition devices'
report_stage
# PARTN can be empty in Alpine/mdev without a populated udev database.
# Read kernel partition numbers and verify device major/minor identities.
partition_devices=$(python3 /usr/local/lib/ubuntu-customizer/partition_devices.py --create-missing "$disk")
mapfile -t partitions <<< "$partition_devices"
root=${partitions[0]:-}
esp=${partitions[1]:-}
if [[ ! -b $root || ! -b $esp ]]; then
    printf 'Missing or invalid partition devices: root=%q EFI=%q\n' "$root" "$esp" >&2
    lsblk --paths --output NAME,TYPE,SIZE,PARTN "$disk" >&2 || true
    finalize_error 1 "$LINENO" 'Verify root and EFI partition device nodes'
fi
printf 'Verified target partitions: root=%s EFI=%s\n' "$root" "$esp"
finalize_stage='Checking and expanding ext4 filesystem'
report_stage
check_status=0
e2fsck -f -p "$root" || check_status=$?
if ((check_status > 1)); then
    printf 'Root filesystem check failed: %s (e2fsck exit %s)\n' "$root" "$check_status" >&2
    finalize_error "$check_status" "$LINENO" "e2fsck -f -p $root"
fi
resize2fs "$root"
finalize_stage='Generating filesystem identifiers and mounting installed system'
report_stage
tune2fs -U random "$root"
fat_id=$(od -An -N4 -tx4 /dev/urandom | tr -d ' \n')
fatlabel --volume-id "$esp" "$fat_id"
# UUIDs have just changed. Probe the devices directly rather than relying on
# blkid/udev caches populated before tune2fs and fatlabel.
root_uuid=$(blkid -p -s UUID -o value "$root")
esp_uuid=$(blkid -p -s UUID -o value "$esp")
if [[ ! $root_uuid =~ ^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$ || ! $esp_uuid =~ ^[0-9a-fA-F]{4}-[0-9a-fA-F]{4}$ ]]; then
    finalize_error 1 "$LINENO" 'Validate freshly generated ext4 and FAT UUIDs'
fi
mount "$root" "$target"
mounted+=("$target")
mount "$esp" "$target/boot/efi"
mounted+=("$target/boot/efi")
# Read data only; never source an os-release file as root in the Live system.
grep -Fx -e "ID=\"$target_distro\"" -e "ID=$target_distro" "$target/etc/os-release"
grep -Fx -e "VERSION_ID=\"$target_version\"" -e "VERSION_ID=$target_version" "$target/etc/os-release"
for path in dev sys; do
    mount --rbind "/$path" "$target/$path"
    mounted+=("$target/$path")
    mount --make-rslave "$target/$path"
done
mount -t proc proc "$target/proc"
mounted+=("$target/proc")
mount -t tmpfs tmpfs "$target/run"
mounted+=("$target/run")
finalize_stage='Configuring installed system identity and SSH'
report_stage
printf 'UUID=%s / ext4 defaults 0 1\nUUID=%s /boot/efi vfat umask=0077 0 2\n/swapfile none swap sw 0 0\n' "$root_uuid" "$esp_uuid" > "$target/etc/fstab"
machine_id=$(tr -d '-' < /proc/sys/kernel/random/uuid)
printf '%s\n' "$machine_id" > "$target/etc/machine-id"
hostname=$target_distro-${machine_id:0:8}
printf '%s\n' "$hostname" > "$target/etc/hostname"
printf '127.0.0.1 localhost\n127.0.1.1 %s\n::1 localhost ip6-localhost ip6-loopback\n' "$hostname" > "$target/etc/hosts"
install -d -m 0755 "$target/var/lib/systemd"
dd if=/dev/urandom of="$target/var/lib/systemd/random-seed" bs=512 count=1 status=none
chmod 600 "$target/var/lib/systemd/random-seed"
[[ $(chroot "$target" id -u "$target_user") == 1000 && $(chroot "$target" id -g "$target_user") == 1000 ]]
[[ $(chroot "$target" passwd -S root | awk '{print $2}') == L ]]
chroot "$target" ssh-keygen -A
chroot "$target" mkswap /swapfile
mkdir -p "$target/run/sshd"
chroot "$target" /usr/sbin/sshd -t
finalize_stage='Generating initramfs and installing BIOS / UEFI bootloaders'
report_stage
# mdev may not create /dev/disk at all. This directory is on the Live system;
# the adapter overlays it temporarily and never writes permanent device links.
mkdir -p "$target/dev/disk"
chroot "$target" /bin/bash -se -- "$disk" "$root_uuid" < /usr/local/lib/ubuntu-customizer/bootloader.sh
finalize_stage='Checking root and EFI filesystem detection using installed system tools'
report_stage
# Alpine and the installed system can ship different libblkid versions and
# detect different signatures. Test with the target's own probe before claiming
# success; a successful ext4 mount alone does not prove UUID discovery works.
chroot "$target" /bin/bash -se -- "$root" "$root_uuid" "$esp" "$esp_uuid" <<'FILESYSTEM_CHECK'
set -euo pipefail
root_probe=$(blkid -p -o export "$1") || {
    probe_status=$?
    printf 'Installed system cannot unambiguously identify the root filesystem; possible conflicting signatures. Device=%s; blkid exit=%s. Installation is incomplete.\n' "$1" "$probe_status" >&2
    printf 'Root probe output: %s\n' "${root_probe:-<empty>}" >&2
    ls -l -- "$1" >&2 || true
    echo 'Installed system read-only root signature inventory:' >&2
    wipefs --no-act -- "$1" >&2 || true
    exit 1
}
if ! grep -qx 'TYPE=ext4' <<< "$root_probe" || ! grep -Fxq "UUID=$2" <<< "$root_probe"; then
    echo 'Installed root filesystem type or UUID does not match the installed configuration.' >&2
    printf 'Expected root: device=%s TYPE=ext4 UUID=%s\nActual probe:\n%s\n' "$1" "$2" "$root_probe" >&2
    exit 1
fi
esp_probe=$(blkid -p -o export "$3") || {
    probe_status=$?
    printf 'Installed system cannot unambiguously identify the EFI filesystem. Device=%s; blkid exit=%s. Installation is incomplete.\n' "$3" "$probe_status" >&2
    printf 'EFI probe output: %s\n' "${esp_probe:-<empty>}" >&2
    ls -l -- "$3" >&2 || true
    echo 'Installed system read-only EFI signature inventory:' >&2
    wipefs --no-act -- "$3" >&2 || true
    exit 1
}
if ! grep -qx 'TYPE=vfat' <<< "$esp_probe" || ! grep -Fxq "UUID=$4" <<< "$esp_probe"; then
    echo 'Installed EFI filesystem type or UUID does not match the installed configuration.' >&2
    printf 'Expected EFI: device=%s TYPE=vfat UUID=%s\nActual probe:\n%s\n' "$3" "$4" "$esp_probe" >&2
    exit 1
fi
FILESYSTEM_CHECK
finalize_stage='Recording installation and unmounting target filesystems'
report_stage
printf 'build_id=%s\ninstalled_at=%s\n' "$build_id" "$(date -u +%FT%TZ)" > "$target/var/lib/ubuntu-customizer/installation"
sync
cleanup
mounted=()
trap - EXIT
sync
