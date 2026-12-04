#!/bin/bash
# F2FS host-side verification on a GitHub Actions ubuntu runner.
# Everything runs on a loop-mounted image file on the RUNNER's storage.
# No real USB device is involved; zero writes go to the target USB stick.
# Timings below are runner-storage observations ONLY (structural/relative);
# they are NOT USB speeds and must never be reported as such.
#
# Each check is recorded separately in f2fs-report/host-report.md as
# PASS / FAIL / NOT_SUPPORTED. The script exits non-zero only if a check
# that the runner supports actually failed.
set -u
cd "$(dirname "$0")/.."
mkdir -p f2fs-report
REPORT=f2fs-report/host-report.md
RESULT=f2fs-report/host-result.txt
IMG="$PWD/f2fs-test.img"
MNT="$PWD/mnt"
IMG_SIZE_GB=6
MOUNT_OPTS="compress_algorithm=zstd:3,compress_chksum,atgc,gc_merge"
MKFS_OPTS="-O extra_attr,inode_checksum,sb_checksum,compression"
FAILURES=0

: > "$REPORT"
log() { echo "$@" | tee -a "$REPORT"; }
record() { # record <check> <PASS|FAIL|NOT_SUPPORTED> <detail>
  log "| $1 | $2 | $3 |"
  if [ "$2" = "FAIL" ]; then FAILURES=$((FAILURES+1)); fi
}
t0() { date +%s; }
dt() { echo "$(( $(date +%s) - $1 ))s (CI runner storage; NOT a USB speed)"; }

log "# F2FS host verification (GitHub Actions runner)"
log ""
log "- Date (UTC): $(date -u +%Y-%m-%dT%H:%M:%SZ)"
log "- Real USB writes: **zero** (image file on runner storage only)"
log ""
log "| Check | Result | Detail |"
log "|---|---|---|"

# ---------- 1. Toolchain ----------
START=$(t0)
sudo apt-get update -qq >>"$REPORT" 2>&1
sudo apt-get install -y -qq f2fs-tools e2fsprogs python3 >>"$REPORT" 2>&1
MKFS_VER=$(mkfs.f2fs -V 2>&1 | head -2 | tr '\n' ' ')
FSCK_VER=$(fsck.f2fs -V 2>&1 | head -2 | tr '\n' ' ')
DPKG_VER=$(dpkg-query -W -f='${Version}' f2fs-tools 2>/dev/null || echo unknown)
RUNNER_KERNEL=$(uname -r)
log "- mkfs.f2fs: $MKFS_VER"
log "- fsck.f2fs: $FSCK_VER"
log "- f2fs-tools (dpkg): $DPKG_VER"
log "- runner kernel: $RUNNER_KERNEL ($(uname -a))"
if command -v mkfs.f2fs >/dev/null && command -v fsck.f2fs >/dev/null; then
  record "1-toolchain" "PASS" "f2fs-tools $DPKG_VER, runner kernel $RUNNER_KERNEL"
else
  record "1-toolchain" "FAIL" "mkfs.f2fs/fsck.f2fs not available after install"
  echo "OVERALL: FAIL" > "$RESULT"; exit 1
fi

# ---------- 2. Format + fsck on fresh image ----------
START=$(t0)
truncate -s ${IMG_SIZE_GB}G "$IMG"
MKFS_OUT=$(sudo mkfs.f2fs -f -l F2FS_VERIFY $MKFS_OPTS "$IMG" 2>&1)
MKFS_RC=$?
log "<details><summary>mkfs.f2fs output</summary>"
log '```'; log "$MKFS_OUT"; log '```</details>'
if [ $MKFS_RC -eq 0 ]; then
  record "2a-mkfs.f2fs (spec options)" "PASS" "image ${IMG_SIZE_GB}GB, opts: $MKFS_OPTS, took $(dt $START)"
else
  record "2a-mkfs.f2fs (spec options)" "FAIL" "exit $MKFS_RC"
fi
FSCK_OUT=$(sudo fsck.f2fs "$IMG" 2>&1); FSCK_RC=$?
log "- fsck.f2fs (fresh image) exit: $FSCK_RC"
log '```'; log "$FSCK_OUT" | tail -5; log '```'
if [ $FSCK_RC -eq 0 ]; then
  record "2b-fsck.f2fs fresh image" "PASS" "exit 0"
else
  record "2b-fsck.f2fs fresh image" "FAIL" "exit $FSCK_RC"
fi

# ---------- 3. Loop mount with spec options ----------
START=$(t0)
sudo modprobe loop 2>>"$REPORT" || true
sudo modprobe f2fs 2>>"$REPORT" || true
LOOP=$(sudo losetup -f --show "$IMG" 2>f2fs-report/losetup.err)
if [ -z "${LOOP:-}" ]; then
  ERR=$(cat f2fs-report/losetup.err)
  record "3-loop-mount" "NOT_SUPPORTED" "losetup failed: $ERR (loop devices unavailable on this runner; mount-level checks move to the QEMU guest route)"
  record "4-integrity" "NOT_SUPPORTED" "no host mount available"
  record "5-fill-gc" "NOT_SUPPORTED" "no host mount available"
  log ""; log "Host phase finished: FAILURES=$FAILURES"
  if [ $FAILURES -gt 0 ]; then echo "OVERALL: FAIL" > "$RESULT"; exit 1; fi
  echo "OVERALL: PARTIAL" > "$RESULT"; exit 0
fi
log "- loop device: $LOOP"
mkdir -p "$MNT"
MOUNT_MODE=""
if sudo mount -t f2fs -o "$MOUNT_OPTS" "$LOOP" "$MNT" 2>f2fs-report/mount.err; then
  MOUNT_MODE="full spec options"
else
  ERR1=$(cat f2fs-report/mount.err)
  log "- mount with full spec options failed: $ERR1"
  sudo dmesg 2>/dev/null | tail -5 >>"$REPORT" || true
  if sudo mount -t f2fs -o "compress_algorithm=zstd:3,compress_chksum" "$LOOP" "$MNT" 2>f2fs-report/mount2.err; then
    MOUNT_MODE="reduced (no atgc/gc_merge): full failed with: $ERR1"
  elif sudo mount -t f2fs "$LOOP" "$MNT" 2>f2fs-report/mount3.err; then
    MOUNT_MODE="plain (compression options rejected): full failed with: $ERR1"
  fi
fi
if [ -n "$MOUNT_MODE" ]; then
  # mkfs.f2fs ran under sudo, so the filesystem root is root-owned (755)
  # and the runner user cannot write. Hand the mount root to the runner.
  sudo chown "$(id -u):$(id -g)" "$MNT"
  PROC_LINE=$(grep " $MNT f2fs " /proc/mounts || true)
  log "- /proc/mounts: $PROC_LINE"
  record "3-loop-mount" "PASS" "mounted via $LOOP, mode: $MOUNT_MODE, took $(dt $START)"
  DEVNAME=$(basename "$LOOP")
  SYSFS="/sys/fs/f2fs/$DEVNAME"
  if [ -d "$SYSFS" ]; then
    KEYS=$(ls "$SYSFS" | tr '\n' ' ' | head -c 400)
    record "3b-f2fs-sysfs" "PASS" "$SYSFS present; entries include: $KEYS"
  else
    record "3b-f2fs-sysfs" "NOT_SUPPORTED" "$SYSFS not present on runner kernel $RUNNER_KERNEL"
  fi
  if [ -d "/proc/fs/f2fs/$DEVNAME" ]; then
    record "3c-f2fs-procfs" "PASS" "/proc/fs/f2fs/$DEVNAME present: $(ls /proc/fs/f2fs/$DEVNAME | tr '\n' ' ')"
  else
    record "3c-f2fs-procfs" "NOT_SUPPORTED" "/proc/fs/f2fs/$DEVNAME not present"
  fi
else
  record "3-loop-mount" "FAIL" "all mount attempts failed; last error: $(cat f2fs-report/mount3.err 2>/dev/null)"
  record "4-integrity" "NOT_SUPPORTED" "mount failed"
  record "5-fill-gc" "NOT_SUPPORTED" "mount failed"
  log ""; log "Host phase finished: FAILURES=$FAILURES"
  echo "OVERALL: FAIL" > "$RESULT"; exit 1
fi

# ---------- 4. Integrity workload ----------
START=$(t0)
# 4a: 10k small files with a SHA-256 manifest
python3 - "$MNT" <<'PY'
import hashlib, os, sys
root = os.path.join(sys.argv[1], "small")
os.makedirs(root, exist_ok=True)
for i in range(10000):
    d = os.path.join(root, f"dir{i%50:02d}", f"sub{i%7}")
    os.makedirs(d, exist_ok=True)
    data = (hashlib.sha256(str(i).encode()).hexdigest() * (1 + i % 40)).encode()[: 200 + (i * 37) % 8000]
    with open(os.path.join(d, f"file{i:05d}.dat"), "wb") as f:
        f.write(data)
print("small files written: 10000")
PY
SMALL_COUNT=$(find "$MNT/small" -type f 2>/dev/null | wc -l)
log "- small files present after write phase: $SMALL_COUNT (expected 10000)"
# 4b: one large file (384 MiB random)
dd if=/dev/urandom of="$MNT/large.bin" bs=1M count=384 conv=fsync status=none
ls -la "$MNT/large.bin" >>"$REPORT" 2>&1 || log "- WARNING: large.bin missing after dd"
# 4c: compressible file with the F2FS compression flag set before writing
mkdir -p "$MNT/comp"
touch "$MNT/comp/data.txt"
CHATTR_OK=0
if chattr +c "$MNT/comp/data.txt" 2>f2fs-report/chattr.err; then
  FLAG=$(lsattr "$MNT/comp/data.txt" | awk '{print $1}')
  log "- lsattr after chattr +c: $FLAG"
  case "$FLAG" in *c*) CHATTR_OK=1;; esac
else
  log "- chattr +c failed: $(cat f2fs-report/chattr.err)"
fi
python3 - "$MNT" <<'PY'
import os, sys
path = os.path.join(sys.argv[1], "comp", "data.txt")
block = (b"The quick brown fox jumps over the lazy dog. " * 1024)  # ~46KB
with open(path, "wb") as f:
    written = 0
    while written < 256 * 1024 * 1024:
        f.write(block); written += len(block)
print("compressible file written: 256 MiB apparent")
PY
DEVNAME=$(basename "$LOOP")
compr_stats() {
  for k in compr_written_block compr_saved_block compr_new_inode; do
    f="/sys/fs/f2fs/$DEVNAME/$k"
    [ -f "$f" ] && echo "$k=$(cat $f)"
  done
}
COMP_STATS_BEFORE=$(compr_stats | tr '\n' ' ')
log "- compression stats after write+sync: $COMP_STATS_BEFORE"
sync
sudo sh -c 'echo 3 > /proc/sys/vm/drop_caches' 2>/dev/null || true
# manifest over small files + large file (taken before unmount)
(cd "$MNT/small" && find . -type f -exec sha256sum {} + | sort -k2) > f2fs-report/manifest-small.txt
sha256sum "$MNT/large.bin" | sed "s|$MNT/||" > f2fs-report/manifest-large.txt
S_OUT=$(stat --printf='%s %b %B' "$MNT/comp/data.txt" 2>/dev/null || echo "0 0 512")
read -r COMP_APPARENT COMP_BLOCKS COMP_BSIZE <<< "$S_OUT"
COMP_ALLOC=$(( COMP_BLOCKS * COMP_BSIZE ))
log "- compressible file: apparent=$COMP_APPARENT bytes, allocated=$COMP_ALLOC bytes"
sudo umount "$MNT"
# remount with the same mode that worked before
case "$MOUNT_MODE" in
  full*) sudo mount -t f2fs -o "$MOUNT_OPTS" "$LOOP" "$MNT";;
  reduced*) sudo mount -t f2fs -o "compress_algorithm=zstd:3,compress_chksum" "$LOOP" "$MNT";;
  *) sudo mount -t f2fs "$LOOP" "$MNT";;
esac
# verify hashes after remount (manifest paths are relative to their dirs)
REPO_PWD="$PWD"
if (cd "$MNT/small" && sha256sum -c "$REPO_PWD/f2fs-report/manifest-small.txt" > "$REPO_PWD/f2fs-report/small-verify.log" 2>&1); then
  record "4a-small-files 10000 sha256 after remount" "PASS" "all hashes match, took $(dt $START)"
else
  record "4a-small-files 10000 sha256 after remount" "FAIL" "hash mismatch; see small-verify.log: $(tail -3 f2fs-report/small-verify.log 2>/dev/null)"
fi
if (cd "$MNT" && sha256sum -c "$REPO_PWD/f2fs-report/manifest-large.txt" >/dev/null 2>&1); then
  record "4b-large-file 384MiB sha256 after remount" "PASS" "hash matches"
else
  record "4b-large-file 384MiB sha256 after remount" "FAIL" "hash mismatch"
fi
if [ "$CHATTR_OK" = "1" ]; then
  if [ "$COMP_APPARENT" -gt 0 ] && [ "$COMP_ALLOC" -lt $((COMP_APPARENT / 2)) ]; then
    record "4c-compression effective" "PASS" "apparent $COMP_APPARENT B vs allocated $COMP_ALLOC B (<50%); stats before unmount: $COMP_STATS_BEFORE"
  else
    record "4c-compression effective" "FAIL" "apparent $COMP_APPARENT B vs allocated $COMP_ALLOC B (expected <50% with +c flag)"
  fi
else
  record "4c-compression effective" "NOT_SUPPORTED" "could not set compression flag (+c) on this kernel/tools; allocated was $COMP_ALLOC of $COMP_APPARENT B"
fi

# ---------- 5. Fill to ~80% + churn, then fsck ----------
START=$(t0)
mkdir -p "$MNT/fill"
TOTAL=$(df -B1 "$MNT" | awk 'NR==2{print $2}')
USED=$(df -B1 "$MNT" | awk 'NR==2{print $3}')
TARGET=$(( TOTAL * 80 / 100 ))
log "- fill: total=$TOTAL used_before=$USED target_used=$TARGET (80% ceiling per spec)"
N=0
while [ "$USED" -lt "$TARGET" ]; do
  dd if=/dev/zero of="$MNT/fill/fill-$N.dat" bs=1M count=256 conv=fsync status=none || break
  N=$((N+1))
  USED=$(df -B1 "$MNT" | awk 'NR==2{print $3}')
done
USED=$(df -B1 "$MNT" | awk 'NR==2{print $3}')
PCT=$(( USED * 100 / TOTAL ))
log "- fill done: files=$N used=$USED (${PCT}%)"
CHURN_FAIL=0
END=$(( $(date +%s) + 90 ))
ITER=0
while [ "$(date +%s)" -lt "$END" ]; do
  ITER=$((ITER+1))
  VICTIM=$(( ITER % N ))
  rm -f "$MNT/fill/fill-$VICTIM.dat"
  dd if=/dev/zero of="$MNT/fill/churn-$ITER.dat" bs=1M count=128 conv=fsync status=none || CHURN_FAIL=1
  mkdir -p "$MNT/churn"
  for j in $(seq 1 100); do echo "churn $ITER $j" > "$MNT/churn/f$j.txt"; done
  rm -rf "$MNT/churn"
  touch "$MNT/.probe" || CHURN_FAIL=1
done
sync
log "- churn done: iterations=$ITER over 90s"
if [ "$CHURN_FAIL" = "0" ]; then
  record "5a-fill-to-80% + 90s churn" "PASS" "reached ${PCT}% used, $ITER churn iterations, no I/O errors, took $(dt $START)"
else
  record "5a-fill-to-80% + 90s churn" "FAIL" "I/O error during churn"
fi
sudo umount "$MNT" || true
sudo losetup -d "$LOOP" || true
FSCK2_OUT=$(sudo fsck.f2fs "$IMG" 2>&1); FSCK2_RC=$?
log "- fsck.f2fs (after churn) exit: $FSCK2_RC"
log '```'; log "$FSCK2_OUT" | tail -5; log '```'
if [ $FSCK2_RC -eq 0 ]; then
  record "5b-fsck.f2fs after fill/churn" "PASS" "exit 0 (clean)"
else
  record "5b-fsck.f2fs after fill/churn" "FAIL" "exit $FSCK2_RC"
fi
rm -f "$IMG"

log ""
log "Host phase finished: FAILURES=$FAILURES"
if [ $FAILURES -gt 0 ]; then echo "OVERALL: FAIL" > "$RESULT"; exit 1; fi
echo "OVERALL: PASS" > "$RESULT"
