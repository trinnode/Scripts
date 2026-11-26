#!/usr/bin/env bash
# check-drive.sh — prove whether a block device can really store data at its
# advertised capacity, by writing a marker at several capacity points and
# reading it back with a forced (fdatasync) physical write.
#
# DESTRUCTIVE: overwrites 8 bytes at 6 (+ up to 10 refinement) offsets.
# Run on a brand-new / empty drive BEFORE putting any data on it.
#
# Usage:  sudo bash check-drive.sh /dev/sdX
#         sudo bash check-drive.sh /dev/disk/by-id/...   (symlinks resolved)
#         bash check-drive.sh --help
#
# Exit codes: 0 = all sampled capacity points OK, 1 = usage/runtime error,
#             2 = capacity failure detected (fake/damaged region).

set -u

PATTERN="REALCAP1"
PATLEN=${#PATTERN}
# Compare via hex: a raw command substitution cannot hold NUL bytes.
EXPECTED_HEX=$(printf '%s' "$PATTERN" | od -An -tx1 | tr -d '[:space:]')
DEV_IN="${1:-}"

usage() {
  cat <<'EOF'
Usage: sudo bash check-drive.sh DEVICE

  DEVICE   a block device, e.g. /dev/sdb or /dev/disk/by-id/usb-...

What it does:
  1. Refuses to run unless root, on an existing block device, and unmounted.
  2. Prints device identity, USB bridge and SMART availability.
  3. Writes "REALCAP1" with conv=fdatasync at 1,25,50,75,90,99% of the
     device and reads each back. fdatasync prevents a cached-write false pass.
  4. On failure, binary-searches to estimate the real usable capacity.
  5. Prints a verdict and the next full test to run (f3write/f3read).

WARNING: this overwrites a few bytes at several offsets. Use an EMPTY drive.
EOF
}

if [ "$DEV_IN" = "-h" ] || [ "$DEV_IN" = "--help" ]; then
  usage
  exit 0
fi

if [ -z "$DEV_IN" ]; then
  echo "ERROR: no device given." >&2
  usage >&2
  exit 1
fi
if [ "$(id -u)" -ne 0 ]; then
  echo "ERROR: must run as root (sudo)." >&2
  exit 1
fi

# Resolve symlinks (e.g. /dev/disk/by-id/...) before every test.
DEV=$(readlink -f "$DEV_IN" 2>/dev/null || true)
if [ -z "$DEV" ] || [ ! -b "$DEV" ]; then
  echo "ERROR: '$DEV_IN' does not resolve to a block device." >&2
  exit 1
fi

# Refuse any device that is mounted, including via a partition or a symlink alias.
MOUNTED=$(lsblk -no MOUNTPOINT "$DEV" 2>/dev/null | grep -v '^[[:space:]]*$' || true)
if [ -n "$MOUNTED" ]; then
  echo "ERROR: $DEV (or a partition of it) is mounted at: $MOUNTED" >&2
  echo "Unmount it first. Refusing to write." >&2
  exit 1
fi

if ! SIZE=$(blockdev --getsize64 "$DEV" 2>/dev/null); then
  echo "ERROR: cannot read size of $DEV." >&2
  exit 1
fi
SECTORS=$((SIZE / 512))
if [ "$SIZE" -lt 1048576 ]; then
  echo "ERROR: device is too small ($SIZE bytes) to test meaningfully." >&2
  exit 1
fi

# Check/write a marker at a percentage. Echoes "ok" or "bad".
probe() {
  local pct="$1" sector rb
  sector=$((SIZE * pct / 100 / 512))
  if [ "$sector" -ge "$SECTORS" ]; then
    sector=$((SECTORS - 1))
  fi
  if [ "$sector" -lt 0 ]; then
    sector=0
  fi
  if ! printf '%s' "$PATTERN" | dd of="$DEV" bs=512 seek="$sector" count=1 \
        conv=fdatasync status=none 2>/dev/null; then
    echo "bad"
    return
  fi
  rb_hex=$(dd if="$DEV" bs=512 skip="$sector" count=1 status=none 2>/dev/null \
           | head -c "$PATLEN" | od -An -tx1 | tr -d '[:space:]')
  if [ "$rb_hex" = "$EXPECTED_HEX" ]; then
    echo "ok"
  else
    echo "bad"
  fi
}

echo "==============================================================="
echo " DRIVE CAPACITY SMOKE TEST"
echo "==============================================================="
echo "Device      : $DEV_IN  (resolved: $DEV)"
echo "Reported    : $SIZE bytes  ($(awk -v b="$SIZE" 'BEGIN{printf "%.2f GiB / %.2f GB", b/1073741824, b/1000000000}'))"
echo "Sectors     : $SECTORS  (512 B each)"
echo
echo "-- device identity ---------------------------------------------"
lsblk -d -o NAME,SIZE,MODEL,VENDOR,TRAN "$DEV" 2>/dev/null || true
TRAN=$(lsblk -d -no TRAN "$DEV" 2>/dev/null | head -1 || true)
if [ "$TRAN" = "usb" ]; then
  USB=$(lsusb 2>/dev/null | grep -v 'root hub' | tail -3 | tr '\n' ';' || true)
  echo "USB devices : ${USB:-not detected} (informational)"
  SMART=$(timeout 8 smartctl -i -d sat "$DEV" 2>/dev/null | grep -iE 'SMART support is|Vendor:|Model Number|Product:' | tr '\n' ';' || true)
  echo "SMART       : ${SMART:-unavailable (common with cheap USB bridges)}"
else
  echo "Bus         : ${TRAN:-unknown} (not a USB device; USB/SMART checks skipped)"
fi
echo
echo "-- capacity probes ----------------------------------------------"
echo "Marker '$PATTERN', written with conv=fdatasync (forces physical write)."
echo " pct    sector        result"
echo " ---    ------        ------"

LAST_OK=0
FAIL_PCT=""
OK_COUNT=0
for PCT in 1 25 50 75 90 99; do
  R=$(probe "$PCT")
  SECTOR=$((SIZE * PCT / 100 / 512))
  [ "$SECTOR" -ge "$SECTORS" ] && SECTOR=$((SECTORS - 1))
  if [ "$R" = "ok" ]; then
    printf ' %3s%%  %-12s OK\n' "$PCT" "$SECTOR"
    LAST_OK=$PCT
    OK_COUNT=$((OK_COUNT + 1))
  else
    printf ' %3s%%  %-12s FAIL  (read-back did not match marker)\n' "$PCT" "$SECTOR"
    FAIL_PCT=$PCT
  fi
done

echo
echo "-- analysis ------------------------------------------------------"
if [ -z "$FAIL_PCT" ]; then
  echo "All sampled capacity points stored and returned the marker correctly."
  echo "This is a good sign, but sampling cannot prove every sector is real."
  echo "FULL TEST (authoritative, fills the drive with random data):"
  echo "  sudo apt install f3"
  echo "  f3write /media/<mountpoint> && f3read /media/<mountpoint>"
  echo "VERDICT: PASS (sampled). Do the f3 full test before trusting it."
  exit 0
fi

if [ "$OK_COUNT" -eq 0 ]; then
  echo "NO capacity point accepted a write at all. This is not a capacity"
  echo "shortfall — the device is likely read-only, write-protected, or the"
  echo "write commands are failing (check 'dmesg' for I/O errors)."
  echo "VERDICT: INCONCLUSIVE — cannot assess capacity on a non-writable device."
  exit 2
fi

echo "A write at ${FAIL_PCT}% of the advertised capacity did not persist."
echo "That region is either fake (no physical flash) or damaged."
echo "Refining the boundary with a binary search ..."
LO=$LAST_OK
HI=$FAIL_PCT
for _ in $(seq 1 10); do
  MID=$(((LO + HI) / 2))
  [ "$MID" -le "$LO" ] && break
  if [ "$(probe "$MID")" = "ok" ]; then
    LO=$MID
  else
    HI=$MID
  fi
done
REAL=$((SIZE * LO / 100))
echo "Estimated real usable capacity: ~${LO}% = $(awk -v b="$REAL" 'BEGIN{printf "%.2f GiB / %.2f GB", b/1073741824, b/1000000000}')"
echo "Advertised capacity           : $(awk -v b="$SIZE" 'BEGIN{printf "%.2f GiB", b/1073741824}')"
echo "VERDICT: FAIL — do not trust this drive beyond ~${LO}% of its advertised size."
echo "Return it if the shortfall is not explicitly stated by the seller."
exit 2
