#!/usr/bin/env bash
# -*- mode: sh; indent-tabs-mode: nil; sh-basic-offset: 2; -*-
# vim: et sts=2 sw=2
#
# The actual imaging work: partitioning, formatting, rootfs copy, boot config.

[[ -n ${__LIB_STEPS_SH:-} ]] && return 0
__LIB_STEPS_SH=1

# shellcheck source=lib/log.sh
source "${LIBDIR:?LIBDIR must be set}/log.sh"
# shellcheck source=lib/disk.sh
source "${LIBDIR}/disk.sh"

# If these directories exist they hold a newer BIOS / controller payload than
# the base image, and the vendored tool is used in preference to the system one.
VENDORED_BIOS_UPDATE="${VENDORED_BIOS_UPDATE:-/home/deck/jupiter-bios}"
VENDORED_CONTROLLER_UPDATE="${VENDORED_CONTROLLER_UPDATE:-/home/deck/jupiter-controller-fw}"

# Replace the device rootfs (btrfs). Source must be frozen before calling.
#   $1 source device  $2 target device
imageroot() {
  local srcroot="$1" newroot="$2"
  # Copy, then randomise the target UUID. Careful: duplicate btrfs ids are a
  # real problem, which is why btrfstune runs before anything mounts this.
  cmd dd if="$srcroot" of="$newroot" bs=128M status=progress oflag=sync
  cmd btrfstune -f -u "$newroot"
  cmd btrfs check "$newroot"
}

# Unmount and remove chroot directories that steamos-chroot left behind on the
# target disk. Only /tmp/tmp.* directories with a mount from $DISK are touched.
#   $1 whole-disk device path
clear_chroot_leftovers() {
  local disk="$1" entry mnt root
  local -A roots=()
  while IFS= read -r entry; do
    [[ -n $entry ]] || continue
    mnt="${entry#* }"
    if [[ $mnt =~ ^(/tmp/tmp\.[^/]+) ]]; then
      roots["${BASH_REMATCH[1]}"]=1
    fi
  done < <(disk_in_use "$disk")
  for root in "${!roots[@]}"; do
    einfo "clearing leftover chroot mounts under $root"
    umount -R "$root" 2>/dev/null || umount -R -l "$root" || ewarn "umount $root failed"
    rmdir "$root" 2>/dev/null || ewarn "could not remove $root"
  done
  return 0
}

# Run a command inside the target partition set with steamos-chroot.
#
# steamos-chroot tears down from an EXIT trap under `set -e`, and its final
# `rmdir` is not guarded. If a mount under its temp dir is still busy, it exits
# 1 even though the command inside succeeded: issue #12, upstream
# ValveSoftware/SteamOS#2927. To tell the two apart, the command reports its
# own exit status on fd 3, which chroot(1) passes through. If the command
# succeeded and only the teardown failed, clear what was left and carry on.
# With no status on fd 3, the failure stands as before.
#   $1 partset name (A or B), then the command to run
chroot_cmd() {
  local partset="$1"; shift
  local -a chroot=(steamos-chroot --no-overlay --disk "$DISK" --partset "$partset" --)
  if [[ -n ${DRY_RUN:-} ]]; then
    cmd "${chroot[@]}" "$@"
    return 0
  fi
  # shellcheck disable=SC2034  # read by the ERR trap in bin/steamos-install
  LAST_CMD="${chroot[*]@Q} ${*@Q}"
  showcmd "${chroot[@]}" "$@"
  local status rc=0 inner=""
  status="$(mktemp)"
  # shellcheck disable=SC2016  # $@ and $rc expand inside the chroot's sh
  "${chroot[@]}" sh -c '"$@"; rc=$?; echo "$rc" >&3; exit "$rc"' sh "$@" 3>"$status" || rc=$?
  inner="$(head -n1 "$status" 2>/dev/null || true)"
  rm -f "$status"
  [[ $rc -eq 0 ]] && return 0
  if [[ $inner == 0 ]]; then
    ewarn "the command succeeded, but steamos-chroot's cleanup failed (exit $rc); clearing what it left and continuing"
    clear_chroot_leftovers "$DISK"
    return 0
  fi
  return "$rc"
}

# Set up boot configuration in the target partition set.
#   $1 partset name (A or B)
finalize_part() {
  local partset="$1"
  estat "Finalizing install part $partset"
  chroot_cmd "$partset" mkdir -p /efi/SteamOS
  chroot_cmd "$partset" mkdir -p /esp/SteamOS/conf
  chroot_cmd "$partset" steamos-partsets /efi/SteamOS/partsets
  chroot_cmd "$partset" steamos-bootconf create --image "$partset" \
      --conf-dir /esp/SteamOS/conf --efi-dir /efi --set title "$partset"
  chroot_cmd "$partset" grub-mkimage
  chroot_cmd "$partset" update-grub
}

# Stage a BIOS update for next reboot. OOBE images do not auto-update on boot.
#
# NOTE: this is deliberately inert. Valve's original calls jupiter-biosupdate
# here; this fork targets machines that are frequently NOT Steam Decks, where
# flashing Deck firmware would be actively harmful. Set FORCEBIOS=1 to opt in.
stage_bios_update() {
  estat "Staging a BIOS update for next boot if necessary"
  local biostool=/usr/bin/jupiter-biosupdate
  if [[ -d $VENDORED_BIOS_UPDATE ]]; then
    biostool="$VENDORED_BIOS_UPDATE/jupiter-biosupdate"
    export JUPITER_BIOS_DIR="$VENDORED_BIOS_UPDATE"
  fi

  if [[ -z ${FORCEBIOS:-} ]]; then
    einfo "Skipping BIOS update (set FORCEBIOS=1 to enable; only safe on real Steam Deck hardware)"
    return 0
  fi
  cmd "$biostool"
}

# Update controller firmware. Same reasoning as the BIOS update above.
stage_controller_update() {
  estat "Updating controller firmware if necessary"
  local controller_tool=/usr/bin/jupiter-controller-update
  if [[ -d $VENDORED_CONTROLLER_UPDATE ]]; then
    controller_tool="$VENDORED_CONTROLLER_UPDATE/jupiter-controller-update"
    export JUPITER_CONTROLLER_UPDATE_FIRMWARE_DIR="$VENDORED_CONTROLLER_UPDATE"
  fi

  if [[ -z ${FORCECONTROLLER:-} ]]; then
    einfo "Skipping controller firmware update (set FORCECONTROLLER=1 to enable)"
    return 0
  fi
  cmd env JUPITER_CONTROLLER_UPDATE_IN_OOBE=1 "$controller_tool"
}

# Reinstall a fresh SteamOS copy. Driven by the writeX flags set by the caller.
repair_steps() {
  # Nothing below can get exclusive access to a disk whose partitions the
  # desktop has auto-mounted, so clear that up front rather than letting sfdisk
  # or mkfs fail with a message that never mentions mounting (issues #9, #10).
  release_disk "$DISK"

  if [[ ${writePartitionTable:-0} = 1 ]]; then
    estat "Write known partition table"
    if [[ -n ${DRY_RUN:-} ]]; then
      showcmd_unquoted "sfdisk $DISK <<< (partition table)"
      partition_table >&2
    else
      # Deliberately NOT a pipeline. If sfdisk fails, the writer feeding it gets
      # SIGPIPE, and the ERR trap then reports *the writer* - "exit 1 in
      # partition_table" - while the real cause (say sfdisk exiting 126) is
      # thrown away. Staging the table in a file keeps the failure attributable,
      # and routing sfdisk through cmd() means the error names it.
      local table
      table="$(mktemp)"
      partition_table > "$table"
      # --wipe always clears stale filesystem/RAID signatures that would
      # otherwise make sfdisk stop and ask an interactive question.
      cmd sfdisk --wipe always --wipe-partitions always "$DISK" < "$table"
      rm -f "$table"
    fi
    # The kernel does not publish the new partition nodes synchronously.
    settle_disk "$DISK" 8

  elif [[ ${writeOS:-0} = 1 || ${writeHome:-0} = 1 ]]; then
    # Verify partition settings before a partial repair. After writing the
    # table we know we are fine, and the partitions are unlabelled anyway.
    verifypart "$(diskpart "$FS_ESP")"   vfat esp
    verifypart "$(diskpart "$FS_EFI_A")" vfat efi-A
    verifypart "$(diskpart "$FS_EFI_B")" vfat efi-B
    verifypart "$(diskpart "$FS_VAR_A")" ext4 var-A
    verifypart "$(diskpart "$FS_VAR_B")" ext4 var-B
    verifypart "$(diskpart "$FS_HOME")"  ext4 home
  fi

  # Clear the var partition (user data). Also needed when reinstalling the OS:
  # a fresh system partition has overlay problems otherwise.
  if [[ ${writeOS:-0} = 1 || ${writeHome:-0} = 1 ]]; then
    estat "Creating var partitions"
    fmt_ext4 var "$(diskpart "$FS_VAR_A")"
    fmt_ext4 var "$(diskpart "$FS_VAR_B")"
  fi

  if [[ ${writeHome:-0} = 1 ]]; then
    estat "Creating home partition..."
    cmd mkfs.ext4 -F -O casefold -T huge -L home "$(diskpart "$FS_HOME")"
    estat "Removing the reserved blocks on the home partition..."
    cmd tune2fs -m 0 "$(diskpart "$FS_HOME")"
  fi

  [[ ${writeOS:-0} = 1 ]] || return 0

  stage_bios_update
  stage_controller_update

  # Find the rootfs we are running from - that is what gets copied across.
  local rootdevice
  rootdevice="$(findmnt -n -o source / || true)"
  if [[ -z $rootdevice || ! -e $rootdevice ]]; then
    die "Could not find the USB installer root -- USB hub issue? (findmnt returned '${rootdevice:-<empty>}')"
  fi

  estat "Creating boot partitions"
  fmt_fat32 esp "$(diskpart "$FS_ESP")"
  fmt_fat32 efi "$(diskpart "$FS_EFI_A")"
  fmt_fat32 efi "$(diskpart "$FS_EFI_B")"

  estat "Freezing rootfs"
  # Invoked indirectly via the onexit trap array in the entrypoint, so static
  # analysis cannot see the call. Different shellcheck versions flag this as
  # SC2329 (never invoked) or SC2317 (unreachable); disable both.
  # shellcheck disable=SC2329,SC2317
  unfreeze() { fsfreeze -u / 2>/dev/null || true; }
  onexit+=(unfreeze)
  cmd fsfreeze -f /

  estat "Imaging OS partition A"
  imageroot "$rootdevice" "$(diskpart "$FS_ROOT_A")"

  estat "Imaging OS partition B"
  imageroot "$rootdevice" "$(diskpart "$FS_ROOT_B")"

  # The desktop may have auto-mounted the ESP/EFI partitions formatted above.
  # A mount there keeps steamos-chroot's teardown busy (issue #12).
  release_disk "$DISK"

  estat "Finalizing boot configurations"
  finalize_part A
  finalize_part B

  estat "Finalizing EFI system partition"
  chroot_cmd A steamcl-install --flags restricted --force-extra-removable
}

# Drop into the primary OS partset.
chroot_primary() {
  local partset
  partset="$(steamos-chroot --no-overlay --disk "$DISK" --partset A -- steamos-bootconf selected-image)"
  estat "Dropping into a chroot on the $partset partition set."
  estat "You can make any needed changes here, and exit when done."
  cmd steamos-chroot --disk "$DISK" --partset "$partset"
}
