#!/bin/bash
set -euo pipefail

BASE_DIR="$(cd "$(dirname "$0")" && pwd)"
DIST="$BASE_DIR/dist"
WORK="$BASE_DIR/.build"
ALPINE_SERIES="3.21"; ALPINE_VER="3.21.7"; TS_VER="1.78.1"
ARCH="aarch64"; CDN="https://dl-cdn.alpinelinux.org/alpine/v${ALPINE_SERIES}/releases/${ARCH}"
mkdir -p "$DIST" "$WORK/rootfs" "$DIST/tenants/ws1/share"

fetch() { # fetch <url> <out> : SHA-256 ファイルが隣接する場合は検証する
  curl -fsSL "$1" -o "$2"
  if curl -fsSL "$1.sha256" -o "$2.sha256" 2>/dev/null; then
    # .sha256 の中身は元のファイル名を指すため、保存名とは一致しない。
    # ハッシュ値同士を直接比較する（Actions run 47318679615 で踏んだ不具合の修正）
    expected=$(awk '{print $1}' "$2.sha256")
    actual=$(shasum -a 256 "$2" | awk '{print $1}')
    [ "$expected" = "$actual" ] || { echo "sha256 mismatch: $2"; return 1; }
  fi
}

# 1. AVF ランナー: ビルドと ad-hoc 署名（entitlement 必須）
swiftc -O "$BASE_DIR/runner/main.swift" -o "$DIST/avf-runner"
codesign --force --entitlements "$BASE_DIR/runner/vm.entitlements" -s - "$DIST/avf-runner"
cp "$BASE_DIR/runner/runner.sb" "$DIST/runner.sb"

# 2. guest-agent: linux/arm64 へクロスコンパイル
(cd "$BASE_DIR/guest-agent" && go mod tidy && \
  CGO_ENABLED=0 GOOS=linux GOARCH=arm64 go build -ldflags="-s -w" \
  -o "$WORK/rootfs/usr/local/bin/guest-agent" .)

# 3. カーネルとモジュール: netboot tarball から取り出す（v1 の誤りを修正）
fetch "$CDN/alpine-netboot-${ALPINE_VER}-${ARCH}.tar.gz" "$WORK/netboot.tar.gz"
tar -xzf "$WORK/netboot.tar.gz" -C "$WORK"
cp "$WORK/boot/vmlinuz-virt" "$DIST/vmlinux"
# Alpine の aarch64 カーネルは EFI zboot（gzip 圧縮ペイロード）形式であり、
# VZLinuxBootLoader は受け付けない（2026-12-04 Mac 実機で VZErrorDomain Code=1 を確認）。
# 非圧縮の arm64 Image を取り出して dist/vmlinux とする（CI の guest-build と同じ処理）
if command -v python3 >/dev/null 2>&1; then
  python3 - "$DIST/vmlinux" <<'PYEOF' || echo "WARN: kernel decompress failed"
import sys, zlib
path = sys.argv[1]
data = open(path, "rb").read()
i = data.find(b"\x1f\x8b")
while i >= 0:
    try:
        d = zlib.decompressobj(31)
        out = d.decompress(data[i:])
    except zlib.error:
        i = data.find(b"\x1f\x8b", i + 1)
        continue
    if out[:2] == b"MZ" and out[0x38:0x3C] == b"ARM\x64":
        open(path, "wb").write(out)
        print(f"zboot payload at offset {i}: decompressed to {len(out)} bytes")
        break
    i = data.find(b"\x1f\x8b", i + 1)
PYEOF
fi
# カーネル設定の事前検査: 実構造は boot/config-<kver>-virt
# （tarball 内に netboot-<ver>/ フォルダは無い。Actions run 47318926937 で確認）
grep -E 'CONFIG_VIRTIO_FS=|CONFIG_VIRTIO_VSOCKETS=' "$WORK"/boot/config-*-virt || \
  echo "WARN: kernel config not found in boot/config-*-virt"

# 4. rootfs: minirootfs ＋ netboot 由来のモジュール ＋ Tailscale
fetch "$CDN/alpine-minirootfs-${ALPINE_VER}-${ARCH}.tar.gz" "$WORK/minirootfs.tar.gz"
tar -xzf "$WORK/minirootfs.tar.gz" -C "$WORK/rootfs"
mkdir -p "$WORK/nb-init" && (cd "$WORK/nb-init" && gzip -dc "$WORK/boot/initramfs-virt" | cpio -idm --quiet) 2>/dev/null || true
mkdir -p "$WORK/rootfs/lib/modules"
[ -d "$WORK/nb-init/lib/modules" ] && cp -a "$WORK/nb-init/lib/modules/." "$WORK/rootfs/lib/modules/"
# modloop-virt (squashfs) 側も必ずマージする。initramfs-virt は部分集合で、
# f2fs.ko は modloop 側にしか無い（Actions F2FS 検証 2026-12-04 で確認）。
# initramfs だけだとゲストで /persist (F2FS) がマウントできない。
if command -v unsquashfs >/dev/null 2>&1; then
  unsquashfs -d "$WORK/modloop" "$WORK/boot/modloop-virt" >/dev/null 2>&1 || true
  if [ -d "$WORK/modloop/lib/modules" ]; then cp -a "$WORK/modloop/lib/modules/." "$WORK/rootfs/lib/modules/"; fi
  if [ -d "$WORK/modloop/modules" ]; then cp -a "$WORK/modloop/modules/." "$WORK/rootfs/lib/modules/"; fi
fi
curl -fsSL "https://pkgs.tailscale.com/stable/tailscale_${TS_VER}_arm64.tgz" | tar -xz -C "$WORK"
cp "$WORK/tailscale_${TS_VER}_arm64/tailscale" "$WORK/tailscale_${TS_VER}_arm64/tailscaled" \
   "$WORK/rootfs/usr/local/bin/"
# nftables を rootfs へ同梱する（minirootfs には nft が無く、出口制御が適用できない。
# 2026-12-04 実機で確認）。aarch64 の .apk は gzip stream の連結で、最後の stream が
# data tar であるため、それだけを展開して入れる（CI の guest-build と同じ方式）
if command -v python3 >/dev/null 2>&1; then
  ROOTFS="$WORK/rootfs" python3 - <<'PYEOF' || echo "WARN: nftables install failed"
import io, os, tarfile, urllib.request, zlib
base = "https://dl-cdn.alpinelinux.org/alpine/v3.21/main/aarch64/"
def streams(data):
    out = []
    while data:
        d = zlib.decompressobj(31)
        out.append(d.decompress(data))
        data = d.unused_data
    return out
# APKINDEX.tar.gz 自体も連結 gzip で、最初の stream は署名のみ。
# APKINDEX を含む stream を探す
index = None
for chunk in streams(urllib.request.urlopen(base + "APKINDEX.tar.gz").read()):
    try:
        tf = tarfile.open(fileobj=io.BytesIO(chunk))
    except tarfile.TarError:
        continue
    if "APKINDEX" in tf.getnames():
        index = tf.extractfile("APKINDEX").read().decode()
        break
assert index is not None, "APKINDEX not found in any stream"
pkgs, cur = {}, {}
for line in index.splitlines():
    if not line.strip():
        if cur.get("P"): pkgs[cur["P"]] = cur
        cur = {}
        continue
    k, _, v = line.partition(":"); cur[k] = v
for name in ["nftables", "libmnl", "libnftnl", "gmp", "jansson", "readline", "libncursesw"]:
    fn = f"{name}-{pkgs[name]['V']}.apk"
    data = urllib.request.urlopen(base + fn).read()
    tarfile.open(fileobj=io.BytesIO(streams(data)[-1])).extractall(os.environ["ROOTFS"])
    print("installed into rootfs:", fn)
PYEOF
fi
cp "$BASE_DIR/guest/init" "$WORK/rootfs/init"; chmod +x "$WORK/rootfs/init" "$WORK/rootfs/usr/local/bin/"*

# 5. initrd 生成と tenant 初期化
(cd "$WORK/rootfs" && find . | cpio -o -H newc 2>/dev/null | gzip -9 > "$DIST/initrd.img")
if [ ! -f "$DIST/tenants/ws1/disk.img" ]; then
  dd if=/dev/zero of="$DIST/tenants/ws1/disk.img" bs=1m count=8192
  # F2FS 化は mkfs.f2fs がある Linux ホストで行う（§6.4 の /init はマウントのみで、
  # 未フォーマットの場合は音を立てて失敗する。Mac には mkfs.f2fs が無いため
  # ビルドホストを分けるか、Linux 側で事前に作った disk.img を持ち込む）
  if command -v mkfs.f2fs >/dev/null 2>&1; then
    mkfs.f2fs -f -l MICROVM_WS1 -O extra_attr,inode_checksum,sb_checksum,compression "$DIST/tenants/ws1/disk.img"
  else
    echo "WARN: mkfs.f2fs not found; disk.img is unformatted (see §6.4)"
  fi
  head -c 32 /dev/urandom | base64 > "$DIST/tenants/ws1/agent.token"; chmod 600 "$DIST/tenants/ws1/agent.token"
  # 初回ブートストラップ用に同じ token を共有側へ置く（/init が取り込み後に消す。§6.4）
  mkdir -p "$DIST/tenants/ws1/share/.bootstrap"
  cp "$DIST/tenants/ws1/agent.token" "$DIST/tenants/ws1/share/.bootstrap/agent.token"
fi
echo "Done: $DIST"
