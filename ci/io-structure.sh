#!/bin/bash
# M2 IO-structure verification (CI only): boots the Alpine kernel in QEMU
# (aarch64, TCG) with two virtio-blk disks -- F2FS (spec options) and ext4 --
# runs an identical small-file workload on both (ci/io-test-init), and
# compares block-layer statistics deltas (/sys/block/<dev>/stat) to derive
# the effective IO size per filesystem. Also verifies the vsock control
# protocol against the production guest-agent via a host AF_VSOCK client
# (ci/vsock-client.py) through QEMU's vhost-vsock device.
# Everything runs on runner storage; zero writes to any real USB device.
# QEMU/TCG timings are structural observations only, NOT media speeds.
set -u
cd "$(dirname "$0")/.."
mkdir -p io-report .build-io
REPORT=io-report/io-report.md
RESULT=io-report/io-result.txt
ALPINE_SERIES="3.21"; ALPINE_VER="3.21.7"; ARCH="aarch64"
CDN="https://dl-cdn.alpinelinux.org/alpine/v${ALPINE_SERIES}/releases/${ARCH}"
FAIL=0
: > "$REPORT"
log() { echo "$@" | tee -a "$REPORT"; }

log "# IO structure verification (M2, QEMU aarch64, TCG)"
log ""
log "- Date (UTC): $(date -u +%Y-%m-%dT%H:%M:%SZ)"
log "- Real USB writes: **zero** (image files on runner storage only)"
log "- Timings under TCG are structural only, NOT USB speeds"
log ""

sudo apt-get update -qq >>"$REPORT" 2>&1
sudo apt-get install -y -qq qemu-system-arm cpio gzip squashfs-tools f2fs-tools e2fsprogs curl >>"$REPORT" 2>&1
qemu-system-aarch64 --version | head -1 | tee -a "$REPORT"
sudo modprobe vhost_vsock 2>>"$REPORT" || log "modprobe vhost_vsock failed (vsock leg may be NOT_SUPPORTED)"
ls -la /dev/vhost-vsock >>"$REPORT" 2>&1 || log "/dev/vhost-vsock absent"

fetch() {
  curl -fsSL "$1" -o "$2"
  if curl -fsSL "$1.sha256" -o "$2.sha256" 2>/dev/null; then
    expected=$(awk '{print $1}' "$2.sha256"); actual=$(sha256sum "$2" | awk '{print $1}')
    [ "$expected" = "$actual" ] || { log "sha256 mismatch: $2"; exit 1; }
  fi
}
fetch "$CDN/alpine-netboot-${ALPINE_VER}-${ARCH}.tar.gz" ".build-io/netboot.tar.gz"
fetch "$CDN/alpine-minirootfs-${ALPINE_VER}-${ARCH}.tar.gz" ".build-io/minirootfs.tar.gz"

mkdir -p .build-io/netboot .build-io/rootfs .build-io/nb-init
tar -xzf .build-io/netboot.tar.gz -C .build-io/netboot
cp .build-io/netboot/boot/vmlinuz-virt .build-io/vmlinux
tar -xzf .build-io/minirootfs.tar.gz -C .build-io/rootfs
(cd .build-io/nb-init && gzip -dc ../netboot/boot/initramfs-virt | cpio -idm --quiet) 2>/dev/null || true
mkdir -p .build-io/rootfs/lib/modules
[ -d .build-io/nb-init/lib/modules ] && cp -a .build-io/nb-init/lib/modules/. .build-io/rootfs/lib/modules/
unsquashfs -d .build-io/modloop .build-io/netboot/boot/modloop-virt >/dev/null 2>&1 || true
[ -d .build-io/modloop/lib/modules ] && cp -a .build-io/modloop/lib/modules/. .build-io/rootfs/lib/modules/
[ -d .build-io/modloop/modules ] && cp -a .build-io/modloop/modules/. .build-io/rootfs/lib/modules/
F2FS_KO=$(find .build-io/rootfs/lib/modules -name 'f2fs.ko*' | head -1)
[ -n "$F2FS_KO" ] && log "f2fs module in initrd: $F2FS_KO" || { log "ERROR: f2fs.ko missing"; echo "OVERALL: FAIL" > "$RESULT"; exit 1; }

# Production guest-agent (same binary the real machine runs), for the
# vsock protocol leg.
mkdir -p .build-io/rootfs/usr/local/bin
(cd guest-agent && go mod tidy >/dev/null 2>&1; \
  CGO_ENABLED=0 GOOS=linux GOARCH=arm64 go build -ldflags="-s -w" -o ../.build-io/rootfs/usr/local/bin/guest-agent .) \
  || { log "guest-agent build FAILED"; echo "OVERALL: FAIL" > "$RESULT"; exit 1; }
log "guest-agent built: $(file .build-io/rootfs/usr/local/bin/guest-agent)"

cp ci/io-test-init .build-io/rootfs/init
chmod +x .build-io/rootfs/init
(cd .build-io/rootfs && find . | cpio -o -H newc 2>/dev/null | gzip -9 > ../io-initrd.img)
ls -la .build-io/vmlinux .build-io/io-initrd.img | tee -a "$REPORT"

# Disks: F2FS with spec options + CI dummy token seeded via sload;
# ext4 as the contrast filesystem.
truncate -s 2G .build-io/disk-f2fs.img
mkfs.f2fs -f -l IO_TEST -O extra_attr,inode_checksum,sb_checksum,compression .build-io/disk-f2fs.img >>"$REPORT" 2>&1 \
  || { log "mkfs.f2fs FAILED"; echo "OVERALL: FAIL" > "$RESULT"; exit 1; }
mkdir -p .build-io/stage
printf 'io-test-token-0123456789' > .build-io/stage/agent.token
sload.f2fs -f .build-io/stage .build-io/disk-f2fs.img >>"$REPORT" 2>&1 \
  || { log "sload.f2fs FAILED"; echo "OVERALL: FAIL" > "$RESULT"; exit 1; }
truncate -s 2G .build-io/disk-ext4.img
mkfs.ext4 -q -F -L IO_TEST_EXT4 .build-io/disk-ext4.img >>"$REPORT" 2>&1 \
  || { log "mkfs.ext4 FAILED"; echo "OVERALL: FAIL" > "$RESULT"; exit 1; }

# Boot the guest; run the vsock client concurrently. QEMU needs sudo to
# open /dev/vhost-vsock (root:kvm 660 on the runner). If the vsock device
# still cannot be opened, retry without it so the IO workload leg is not
# lost with the vsock leg.
VSOCK_OK=1
boot_qemu() { # boot_qemu <with-vsock:0|1>
  if [ "$1" = "1" ]; then VSOCK_ARG="-device vhost-vsock-pci,guest-cid=3"; else VSOCK_ARG=""; fi
  sudo timeout 900 qemu-system-aarch64 \
    -machine virt -cpu cortex-a72 -m 1024 -smp 2 \
    -kernel .build-io/vmlinux -initrd .build-io/io-initrd.img \
    -append "console=ttyAMA0 rdinit=/init" \
    -drive file=.build-io/disk-f2fs.img,format=raw,if=virtio \
    -drive file=.build-io/disk-ext4.img,format=raw,if=virtio \
    $VSOCK_ARG \
    -nic none -nographic -monitor none >> io-report/guest-console.log 2>&1 &
  QEMU_PID=$!
}
: > io-report/guest-console.log
boot_qemu 1
sleep 8
if ! kill -0 $QEMU_PID 2>/dev/null && grep -q "vhost-vsock" io-report/guest-console.log; then
  log "QEMU could not open /dev/vhost-vsock; retrying without the vsock device (IO leg continues)"
  VSOCK_OK=0
  boot_qemu 0
  sleep 5
fi
CLIENT_RC=42
if [ "$VSOCK_OK" = "1" ]; then
  python3 ci/vsock-client.py > io-report/vsock-client.log 2>&1 &
  CLIENT_PID=$!
  wait $CLIENT_PID; CLIENT_RC=$?
else
  echo "VSOCK_SKIPPED no vhost-vsock device available to QEMU" > io-report/vsock-client.log
fi
wait $QEMU_PID
log "vsock client exit code: $CLIENT_RC"
tail -60 io-report/guest-console.log >>"$REPORT"

# --- vsock leg verdicts ---
if grep -q "VSOCK_HELLO_OK" io-report/vsock-client.log && grep -q "VSOCK_PING_OK" io-report/vsock-client.log; then
  log "| vsock-hello-ping | PASS | hello + ping over vhost-vsock (QEMU) |"
elif [ "$VSOCK_OK" = "0" ]; then
  log "| vsock-hello-ping | NOT_SUPPORTED | QEMU could not open /dev/vhost-vsock on this runner; vsock itself was verified on real AVF hardware in M3 |"
else
  log "| vsock-hello-ping | FAIL | client log: $(tail -3 io-report/vsock-client.log | tr '\n' ' ') |"
  FAIL=1
fi
if grep -q "VSOCK_EXEC_OK" io-report/vsock-client.log; then
  log "| vsock-exec-structured | PASS | exec returned exit_code/stdout/stderr separated (exit 3 probe) |"
elif grep -q "VSOCK_HELLO_OK" io-report/vsock-client.log; then
  log "| vsock-exec-structured | FAIL | hello ok but exec check failed |"
  FAIL=1
else
  log "| vsock-exec-structured | NOT_SUPPORTED | vsock leg unavailable (see above) |"
fi

# --- IO structure metrics from the guest's STAT markers ---
python3 - <<'PYEOF' >>"$REPORT"
import re
txt = open("io-report/guest-console.log").read()

def stats(label, phase):
    m = re.search(r"STAT_%s %s ([0-9 ]+)" % (phase, label), txt)
    if not m:
        return None
    f = [int(x) for x in m.group(1).split()]
    # /sys/block/<dev>/stat: f[0]=reads done, f[2]=sectors read,
    # f[4]=writes done, f[6]=sectors written
    return {"rios": f[0], "rsec": f[2], "wios": f[4], "wsec": f[6]}

def eff(before, after):
    if not before or not after:
        return None
    dr = after["rios"] - before["rios"]; dw = after["wios"] - before["wios"]
    dsr = (after["rsec"] - before["rsec"]) * 512; dsw = (after["wsec"] - before["wsec"]) * 512
    return {
        "read_reqs": dr, "write_reqs": dw,
        "read_bytes": dsr, "write_bytes": dsw,
        "eff_read_kib": (dsr / dr / 1024) if dr else None,
        "eff_write_kib": (dsw / dw / 1024) if dw else None,
    }

print("")
print("## Effective IO size by phase (block layer, guest /sys/block stat deltas)")
print("")
print("| fs | phase | read reqs | write reqs | read KiB | write KiB | eff. read size | eff. write size |")
print("|---|---|---|---|---|---|---|---|")
results = {}
for label in ("F2FS", "EXT4"):
    b = stats(label, "BEFORE_CREATE")
    a = stats(label, "AFTER_CREATE")
    s = stats(label, "AFTER_SCAN")
    c = stats(label, "AFTER_CHURN")
    create = eff(b, a); scan = eff(a, s); churn = eff(s, c)
    results[label] = (create, scan, churn)
    for name, e in (("create", create), ("scan", scan), ("churn", churn)):
        if e is None:
            print(f"| {label} | {name} | (markers missing) | | | | | |")
            continue
        er = f"{e['eff_read_kib']:.1f} KiB" if e["eff_read_kib"] is not None else "-"
        ew = f"{e['eff_write_kib']:.1f} KiB" if e["eff_write_kib"] is not None else "-"
        print(f"| {label} | {name} | {e['read_reqs']} | {e['write_reqs']} | "
              f"{e['read_bytes']//1024} | {e['write_bytes']//1024} | {er} | {ew} |")
print("")
fc = results.get("F2FS", (None,)*3)[0]; ec = results.get("EXT4", (None,)*3)[0]
if fc and ec and fc["eff_write_kib"] and ec["eff_write_kib"]:
    print(f"Create-phase effective write size: F2FS {fc['eff_write_kib']:.1f} KiB vs "
          f"ext4 {ec['eff_write_kib']:.1f} KiB (ratio {fc['eff_write_kib']/ec['eff_write_kib']:.2f}x) "
          f"for identical logical work (1200 files x 4 KiB).")
    print(f"Create-phase write requests: F2FS {fc['write_reqs']} vs ext4 {ec['write_reqs']}.")
PYEOF

if grep -q "PHASE_DONE F2FS" io-report/guest-console.log && grep -q "PHASE_DONE EXT4" io-report/guest-console.log; then
  log "| io-workload-both-fs | PASS | workload completed on F2FS and ext4 with STAT markers |"
else
  log "| io-workload-both-fs | FAIL | workload markers missing; see guest-console.log |"
  FAIL=1
fi
grep -h "F2FS_STAT" io-report/guest-console.log >>"$REPORT" || true

log ""
log "IO phase finished: FAIL=$FAIL"
if [ $FAIL -gt 0 ]; then echo "OVERALL: FAIL" > "$RESULT"; exit 1; fi
echo "OVERALL: PASS" > "$RESULT"
