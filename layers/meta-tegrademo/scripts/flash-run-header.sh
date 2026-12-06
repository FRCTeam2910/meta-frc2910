#!/bin/bash
# Flashes @IMAGE@ onto a Jetson (@MACHINE@).
#
# Put the Jetson in recovery mode and connect it over USB, then run:
#   sudo bash ./@RUNNAME@ [--nocheck] [--keep] [initrd-flash options]
#
#   --nocheck  Don't check the unpacked files.  Checking reads the whole root
#              filesystem image, which takes minutes on a slow disk.
#   --keep     Keep the unpacked package in a directory next to this file.
#              Later runs of this same file use it again, without unpacking
#              or checking.
# Other options are passed to initrd-flash, e.g. --erase-nvme.
#
# To unpack the package without flashing, e.g. to read the root filesystem
# image (demo-image-base.xfs), run:
#   bash ./@RUNNAME@ --extract DIR [--nocheck]
# DIR must not exist yet.  This doesn't need root or a Jetson.
#
# The flash package is appended to this script.  It is unpacked into a
# directory next to this file, checked, flashed and deleted again; the logs
# are kept in a flash-logs-* directory next to this file.

[ -n "$BASH_VERSION" ] || exec bash "$0" "$@"

set -euo pipefail

PAYLOAD_SIZE=@PAYLOAD_SIZE@
# Space the unpacked package takes, not counting the holes in sparse files.
DATA_SIZE=@DATA_SIZE@
# Names this build's contents: a kept directory is only used again by the
# build it came from.
CONTENT_ID=@CONTENT_ID@

die() {
    echo >&2
    echo "ERROR: $*" >&2
    exit 1
}

# Prints the product ID of each NVIDIA device in recovery mode.
recovery_devices() {
    local d
    for d in /sys/bus/usb/devices/*; do
        [ "$(cat "$d/idVendor" 2>/dev/null)" = 0955 ] || continue
        case "$(cat "$d/idProduct" 2>/dev/null)" in
            7[0-9a-f]23) cat "$d/idProduct" ;;
        esac
    done
}

check_tools() {
    local missing=() tool
    for tool in zstd:zstd tar:tar sha256sum:coreutils python3:python3 \
                udisksctl:udisks2 partprobe:parted sgdisk:gdisk \
                blockdev:util-linux udevadm:udev; do
        command -v "${tool%%:*}" >/dev/null || missing+=("${tool#*:}")
    done
    python3 -c 'import yaml' 2>/dev/null || missing+=(python3-yaml)
    if [ ${#missing[@]} -gt 0 ]; then
        die "Missing tools.  Install them with:
  sudo apt install ${missing[*]}"
    fi
}

# The package holds the root filesystem as a sparse file, so the directory it
# is unpacked into has to support them.  exFAT and NTFS (e.g. a USB stick)
# don't, and tmpfs would hold it all in memory.  --extract only warns: it is
# for build machines, whose network filesystems may not keep holes but have
# the space to write them out.
check_space() {
    local dir fstype avail
    dir=$(dirname "$work")
    fstype=$(stat -f -c %T "$work")
    case "$fstype" in
        tmpfs|ramfs)
            die "$dir is in memory ($fstype).  $move_hint" ;;
    esac
    truncate -s 64M "$work/.sparse-test"
    if [ "$(stat -c %b "$work/.sparse-test")" -gt 1024 ]; then
        rm "$work/.sparse-test"
        if [ -z "$extract" ]; then
            die "$dir is on a filesystem without sparse files ($fstype).  $move_hint"
        fi
        echo "WARNING: $dir doesn't keep sparse files' holes ($fstype), so the root filesystem image takes its full size." >&2
        return 0
    fi
    rm "$work/.sparse-test"
    avail=$(df -B1 --output=avail "$work" | tail -n 1)
    if [ "$avail" -lt $((DATA_SIZE + (1 << 30))) ]; then
        die "Not enough space in $dir: unpacking needs $(((DATA_SIZE >> 30) + 1)) GiB and $((avail >> 30)) GiB is free."
    fi
}

# The package starts straight after this script's last line, so if the file
# is short, that line isn't where the package should start.
check_complete() {
    local size
    size=$(stat -c %s "$self")
    if [ "$size" -le "$PAYLOAD_SIZE" ] ||
       [ "$(head -c $((size - PAYLOAD_SIZE)) "$self" | tail -n 1)" != 'exit $?' ]; then
        die "$(basename "$self") is incomplete ($size bytes).  Download it again."
    fi
}

# Moves initrd-flash's logs out of the package, so a kept package doesn't
# collect them.
save_logs() {
    local f
    [ -d "$work" ] || return 0
    for f in "$work"/log.initrd-flash.* "$work"/device-logs-*; do
        [ -e "$f" ] && mv "$f" "$logdir/"
    done
    if [ -n "${SUDO_UID:-}" ]; then
        chown -R "$SUDO_UID:${SUDO_GID:-$SUDO_UID}" "$logdir"
    fi
}

cleanup() {
    save_logs || true
    if [ -z "$keep" ]; then
        rm -rf "$work"
    fi
}

# Unpacks the package into $work and, unless --nocheck, checks it.  .flash-run
# in $work records how far that got, for --keep to find next time.
unpack() {
    echo "unpacking $CONTENT_ID" > "$work/.flash-run"
    echo "== Unpacking into $work =="
    # The release page lists the sha256 of this file.  It isn't checked here:
    # zstd's checksum catches a corrupt download while unpacking, and the
    # unpacked files are checked below.
    if ! tail -c "$PAYLOAD_SIZE" "$self" | zstd -dc | tar -x --no-same-owner -C "$work"; then
        die "Unpacking failed; $(basename "$self") may be corrupt.  Download it again."
    fi
    echo "unchecked $CONTENT_ID" > "$work/.flash-run"
}

check() {
    echo "== Checking the unpacked files =="
    cat > "$work/.SHA256SUMS" <<'EOF'
@SHA256SUMS@
EOF
    if ! (cd "$work" && sha256sum --quiet -c .SHA256SUMS); then
        die "The unpacked files don't match.  Check the disk in $(dirname "$work")."
    fi
    echo "checked $CONTENT_ID" > "$work/.flash-run"
}

# Unpacks the package into $extract and, unless --nocheck, checks it, without
# flashing.  $extract is deleted again if that fails.
extract_package() {
    local missing=() tool
    for tool in zstd tar sha256sum; do
        command -v "$tool" >/dev/null || missing+=("$tool")
    done
    if [ ${#missing[@]} -gt 0 ]; then
        die "Missing tools: ${missing[*]}"
    fi
    check_complete
    if [ -e "$extract" ]; then
        die "$extract already exists.  Extract into a new directory."
    fi

    set -x
    work=$extract
    mkdir -p "$work"
    trap 'rm -rf "$work"' EXIT
    check_space
    unpack
    [ -n "$nocheck" ] || check
    rm "$work/.flash-run"
    trap - EXIT
    { set +x; } 2>/dev/null
    echo "Extracted @IMAGE@ into $work"
}

main() {
    self=$(readlink -f "$0")
    here=$(dirname "$self")

    local nocheck="" flash_args=()
    keep=""
    extract=""
    while [ $# -gt 0 ]; do
        case "$1" in
            --nocheck|--no-check) nocheck=1 ;;
            --keep) keep=1 ;;
            --extract)
                [ $# -ge 2 ] || die "--extract needs a directory to unpack into."
                extract=$2
                shift ;;
            --extract=*) extract=${1#--extract=} ;;
            *) flash_args+=("$1") ;;
        esac
        shift
    done

    if [ -n "$extract" ]; then
        if [ -n "$keep" ] || [ ${#flash_args[@]} -gt 0 ]; then
            die "--extract only takes --nocheck."
        fi
        move_hint="Extract somewhere else, e.g. under your home directory."
        extract_package
        return 0
    fi
    move_hint="Move $(basename "$self") to your home directory and run it from there."

    if [ "$(id -u)" -ne 0 ]; then
        die "Flashing needs root.  Run it with:
  sudo bash $0"
    fi

    logdir=$(mktemp -d -p "$here" "flash-logs-$(date +%Y%m%d-%H%M%S)-XXXX")
    chmod 755 "$logdir"
    exec > >(tee -a "$logdir/flash.log") 2>&1
    echo "Flashing @IMAGE@; logging to $logdir"
    set -x

    check_tools
    check_complete

    # A package kept by --keep is in <this file without .run>.unpacked, and
    # is only kept from then on: a later run without --keep doesn't delete it.
    local kept="${self%.run}.unpacked" state=""
    if [ -d "$kept" ]; then
        if [ ! -f "$kept/.flash-run" ]; then
            die "$kept is in the way, and wasn't made by this script.  Move it away."
        fi
        state=$(cat "$kept/.flash-run")
        keep=1
    fi
    if [ -n "$keep" ]; then
        work=$kept
    else
        work=$(mktemp -d -p "$here" .flash-XXXXXX)
    fi
    # Ctrl-C also kills tee, and writing to it then would kill this script
    # before it cleans up, so stop tracing and ignore SIGPIPE first.
    trap '{ set +x; } 2>/dev/null; trap "" PIPE; cleanup' EXIT
    trap 'exit 130' INT
    trap 'exit 143' TERM HUP

    case "$state" in
        "checked $CONTENT_ID")
            echo "== Using $work, unpacked and checked before ==" ;;
        "unchecked $CONTENT_ID")
            echo "== Using $work, unpacked before =="
            [ -n "$nocheck" ] || check ;;
        *)
            # Not unpacked yet, or from another build, or interrupted.
            rm -rf "$work"
            mkdir "$work"
            check_space
            unpack
            [ -n "$nocheck" ] || check ;;
    esac

    if [ -z "$(recovery_devices)" ]; then
        set +x
        echo
        echo "Waiting for the Jetson in recovery mode.  Hold RECOVERY while powering"
        echo "it on, with its USB-C port connected to this computer."
        while [ -z "$(recovery_devices)" ]; do
            sleep 1
        done
        set -x
    fi
    echo "Found 0955:$(recovery_devices | head -n 1) in recovery mode"

    echo "== Flashing =="
    local rc=0
    (cd "$work" && ./initrd-flash "${flash_args[@]}") || rc=$?
    set +x
    echo
    if [ "$rc" -ne 0 ]; then
        die "Flashing failed (exit status $rc).  Logs are in $logdir"
    fi
    echo "Flashing finished.  Logs are in $logdir"
    if [ -n "$keep" ]; then
        echo "The unpacked package is kept in $work"
    fi
}

main "$@"
exit $?
