#!/bin/bash
# F2FS guest-side verification: boot the Alpine vmlinux + a test initrd
# (same kernel and module set as the production initrd, with
# ci/guest-test-init as /init) in QEMU (aarch64, TCG software emulation)
# with an F2FS image attached as virtio-blk. Verify from the serial
# console that the guest loads f2fs, mounts /persist as f2fs, and that a
# file written in boot 1 survives boot 2.
# Everything runs on runner storage; zero writes to any real USB device.
set -u
cd "$(dirname "$0")/.."
mkdir -p f2fs-report .build-guest
REPORT=f2fs-report/guest-report.md
RESULT=f2fs-report/guest-result.txt
ALPINE_SERIES="3.21"; ALPINE_VER="3.21.7"; ARCH="aarch64"
CDN="https://dl-cdn.alpinelinux.org/alpine/v${ALPINE_SERIES}/releases/${ARCH}"
FAIL=0
: > "$REPORT"
log() { echo "$@" | tee -a "$REPORT"; }

log "# F2FS guest verification (QEMU aarch64, TCG)"
log ""
log "- Date (UTC): $(date -u +%Y-%m-%dT%H:%M:%SZ)"
log "- Real USB writes: **zero** (image files on runner storage only)"
log ""

sudo apt-get update -qq >>"$REPORT" 2>&1
sudo apt-get install -y -qq qemu-system-arm cpio gzip squashfs-tools f2fs-tools curl >>"$REPORT" 2>&1
qemu-system-aarch64 --version | head -1 | tee -a "$REPORT"

fetch() {
  curl -fsSL "$1" -o "$2"
  if curl -fsSL "$1.sha256" -o "$2.sha256" 2>/dev/null; then
    expected=$(awk '{print $1}' "$2.sha256"); actual=$(sha256sum "$2" | awk '{print $1}')
    [ "$expected" = "$actual" ] || { log "sha256 mismatch: $2"; exit 1; }
  fi
}
fetch "$CDN/alpine-netboot-${ALPINE_VER}-${ARCH}.tar.gz" ".build-guest/netboot.tar.gz"
fetch "$CDN/alpine-minirootfs-${ALPINE_VER}-${ARCH}.tar.gz" ".build-guest/minirootfs.tar.gz"

mkdir -p .build-guest/netboot .build-guest/rootfs .build-guest/nb-init
tar -xzf .build-guest/netboot.tar.gz -C .build-guest/netboot
cp .build-guest/netboot/boot/vmlinuz-virt .build-guest/vmlinux
file .build-guest/vmlinux | tee -a "$REPORT"
tar -xzf .build-guest/minirootfs.tar.gz -C .build-guest/rootfs
(cd .build-guest/nb-init && gzip -dc ../netboot/boot/initramfs-virt | cpio -idm --quiet) 2>/dev/null || true
mkdir -p .build-guest/rootfs/lib/modules
if [ -d .build-guest/nb-init/lib/modules ]; then
  cp -a .build-guest/nb-init/lib/modules/. .build-guest/rootfs/lib/modules/
  log "modules source: initramfs-virt"
fi
# initramfs-virt carries only a subset; the full module set (including
# f2fs.ko) lives in modloop-virt (run 47331256720: modprobe f2fs failed
# with initramfs modules only). Merge modloop modules as well.
unsquashfs -d .build-guest/modloop .build-guest/netboot/boot/modloop-virt >/dev/null 2>&1 || true
find .build-guest/modloop -maxdepth 3 -type d 2>/dev/null | head -20 >>"$REPORT"
if [ -d .build-guest/modloop/lib/modules ]; then
  cp -a .build-guest/modloop/lib/modules/. .build-guest/rootfs/lib/modules/; log "modules merged: modloop-virt:/lib/modules"
fi
if [ -d .build-guest/modloop/modules ]; then
  cp -a .build-guest/modloop/modules/. .build-guest/rootfs/lib/modules/; log "modules merged: modloop-virt:/modules"
fi
ls .build-guest/rootfs/lib/modules 2>/dev/null | tee -a "$REPORT" || log "WARNING: no modules copied"
F2FS_KO=$(find .build-guest/rootfs/lib/modules -name 'f2fs.ko*' 2>/dev/null | head -1)
if [ -n "$F2FS_KO" ]; then
  log "f2fs module in initrd: $F2FS_KO"
else
  log "ERROR: no f2fs.ko found in any module source (initramfs-virt, modloop-virt)"
  log "| guest-f2fs-module | FAIL | f2fs.ko absent from Alpine module sources |"
  echo "OVERALL: FAIL" > "$RESULT"; exit 1
fi
cp ci/guest-test-init .build-guest/rootfs/init
chmod +x .build-guest/rootfs/init
(cd .build-guest/rootfs && find . | cpio -o -H newc 2>/dev/null | gzip -9 > ../test-initrd.img)
ls -la .build-guest/vmlinux .build-guest/test-initrd.img | tee -a "$REPORT"

# F2FS guest disk (2GB), formatted with exactly the spec options
truncate -s 2G .build-guest/disk.img
mkfs.f2fs -f -l F2FS_GUEST -O extra_attr,inode_checksum,sb_checksum,compression .build-guest/disk.img >>"$REPORT" 2>&1 \
  || { log "mkfs.f2fs for guest disk FAILED"; echo "OVERALL: FAIL" > "$RESULT"; exit 1; }

boot_guest() { # boot_guest <logfile>
  timeout 300 qemu-system-aarch64 \
    -machine virt -cpu cortex-a72 -m 1024 -smp 2 \
    -kernel .build-guest/vmlinux -initrd .build-guest/test-initrd.img \
    -append "console=ttyAMA0 rdinit=/init" \
    -drive file=.build-guest/disk.img,format=raw,if=virtio \
    -nographic -monitor none > "$1" 2>&1
  return 0 # timeout/kill is acceptable if markers were printed
}

log ""; log "## Boot 1 (write probe file)"
boot_guest f2fs-report/guest-boot1.log
tail -40 f2fs-report/guest-boot1.log >>"$REPORT"
if grep -q "F2FS_GUEST_BOOT" f2fs-report/guest-boot1.log; then
  log "| guest-boot-1 | PASS | guest kernel booted under QEMU/TCG |"
else
  log "| guest-boot-1 | FAIL | kernel did not reach test init; see guest-boot1.log |"
  FAIL=1
fi
if grep -q "F2FS_IN_PROC_MOUNTS yes" f2fs-report/guest-boot1.log; then
  MODE=$(grep "F2FS_MOUNT_MODE" f2fs-report/guest-boot1.log | head -1)
  log "| guest-f2fs-mount | PASS | /persist mounted as f2fs ($MODE) |"
else
  log "| guest-f2fs-mount | FAIL | no f2fs mount marker in boot 1 console log |"
  FAIL=1
fi
if grep -q "GUEST_WRITE_DONE" f2fs-report/guest-boot1.log; then
  log "| guest-write-probe | PASS | $(grep GUEST_WRITE_DONE f2fs-report/guest-boot1.log | head -1) |"
else
  log "| guest-write-probe | FAIL | probe file was not written in boot 1 |"
  FAIL=1
fi

log ""; log "## Boot 2 (persistence check)"
boot_guest f2fs-report/guest-boot2.log
tail -40 f2fs-report/guest-boot2.log >>"$REPORT"
if grep -q "GUEST_PERSIST_OK" f2fs-report/guest-boot2.log; then
  log "| guest-persistence-across-reboot | PASS | probe file present with expected content in boot 2 ($(grep GUEST_FILE_SHA256 f2fs-report/guest-boot2.log | head -1)) |"
else
  log "| guest-persistence-across-reboot | FAIL | GUEST_PERSIST_OK marker missing in boot 2 log |"
  FAIL=1
fi

log ""; log "Guest phase finished: FAIL=$FAIL"
if [ $FAIL -gt 0 ]; then echo "OVERALL: FAIL" > "$RESULT"; exit 1; fi
echo "OVERALL: PASS" > "$RESULT"
