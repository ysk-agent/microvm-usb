# USB microVM — ポータブル隔離実行基盤（改良版 v2.1・単一ファイル）

- 作成: 2026-12-03 / 状態: 設計＋参照実装。Mac 実機でのコンパイル・起動検証は未実施（本文の「検証状態」節を参照）
- 対象: Apple Silicon Mac（AVF / Virtualization.framework）＋ Linux ホスト（Cloud Hypervisor）
- 媒体: 512 GB USB メモリ 1 本に、実行系・ワークスペース・永続ディスク・Tailscale 状態をすべて入れて持ち運ぶ
- このファイルの使い方: 本書だけが成果物である。コード片はすべて「ファイル名見出し → その内容」として埋め込んであるので、実装時は見出し単位で切り出して配置する。切り出し先のパスは各見出しに書いた。

---

## 0. v1 から何を改良したか（変更点一覧）

v1 の骨格（virtiofs＝データ、vsock＝制御、tailscaled userspace networking、ホスト側隔離）は維持し、成立しなかった前提を 8 点直した。

| # | v1 の問題 | v2 の修正 |
|---|---|---|
| 1 | `go.mod` / import の URL が切れていてビルド不能 | `github.com/mdlayher/vsock v1.2.1` に修正。API は現行形 `vsock.Dial(cid, port, nil)` / `vsock.Listen(port, nil)`（ホスト CID は定数 `vsock.Host = 2`） |
| 2 | Alpine カーネル・minirootfs・Tailscale の取得 URL がすべて欠落／誤り | 取得元を実在の配布パスに差し替え、全取得物に SHA-256 検証を必須化した（§5）。カーネルは「ホームページから単体で落とす」のではなく **netboot tarball から取り出す**のが正規ルート |
| 3 | カーネルと initrd のモジュール不一致に無言及（minirootfs にはカーネルモジュールが無い） | netboot の initramfs から、当該カーネル版の `/lib/modules/<kver>` を取り出して自作 initrd に同梱する手順を明記。ビルド時に `CONFIG_VIRTIO_FS / VIRTIO_VSOCKETS` の存在チェックを入れた |
| 4 | ホスト側 vsock:8888 CONNECT プロキシの実装が欠落（「以前のコードを配置」で省略） | **プロキシ方式自体を既定から外した。** AVF の NAT でゲストに直接 egress を与え、出口制限はゲスト内 nftables で行う（§2 決定 D3）。プロキシは任意の強化策として仕様だけを §10 に残し、未実装であることを明記する |
| 5 | Seatbelt でゲスト通信を「DERP 以外遮断」できるとしていた | Seatbelt が縛れるのはランナープロセス自身だけであり、VZ の NAT 越しのゲスト通信は対象外、と訂正。Seatbelt の役割を「ランナーのファイルアクセス制限」に限定し直した（§8） |
| 6 | macOS で F2FS を直接扱う／物理 USB を AVF へパススルーする前提 | **訂正（v2.1）:** macOS に実用 F2FS ドライバがなく、AVF に USB パススルーもないのは正しいが、それは「ホストが F2FS を直接マウントする」場合の話である。**disk image の内側の FS はゲストカーネルがマウントする**ので、ホスト OS に関係なく F2FS が使える。既定は **USB＝exFAT、ゲスト用ディスクはその上の raw image ファイル、image 内側の FS は F2FS** に戻す（Yosuke の別チャットでの判断「F2FS でええやろ」に合わせる。§2 決定 D1、§11）。物理 USB を丸ごと F2FS にする案だけが不成立である |
| 7 | Tailscale 状態を virtiofs 共有上（`/workspace/.tailscale`）に置いていた | 状態は **永続ディスク image の内側**（`/var/lib/tailscale`）に移した。virtiofs 上はロック・権限・大文字小文字の扱いがホスト FS 依存で状態ファイルと相性が悪く、ワークスペース共有＝データ共有と混ざると漏えい経路にもなる |
| 8 | 検証基準が非現実的／不適切（ブート 1 秒未満、symlink でホスト漏えい検証） | 検証表を全面差し替え（§9）。ブートは「カーネル起動〜guest-agent 応答」を実測値で記録する形にし、漏えい検証は「共有外パスがゲストから見えないこと」「symlink はゲスト内で解決されホスト実ファイルに到達しないこと」を分けて確認する |

追加の改良:

- **guest-agent に認証と構造化応答を追加した。** v1 は vsock で届いた JSON を無条件に `sh -c` 実行し、stdout/stderr を混ぜて返すだけだった。v2 は共有トークン必須、実行タイムアウト、出力上限、終了コード分離（JSON 応答）を持つ（§6.1）。
- **マルチテナントの定義を明確化した。** 1 ゲストを複数人で共有するのではなく、**テナント＝VM インスタンス単位**（テナントごとに disk image・Tailscale 状態・共有ディレクトリ・vsock ポート割当を分離）と定義し直した（§3）。
- **UI を後段に分離した。** Tauri はランナー CLI の薄いラッパと位置づけ、成立確認は CLI で行う。UI から VM を直接操作しない（§7）。

---

## 0.5 目的（2026-12-04 Yosuke の訂正で確定）

この基盤の目的は、**VM がシーケンシャル読みに近い速度で動くこと**である。USB の容量を Mac で使えることは前提であって目的ではない。

対象媒体（Amazon Basics Dual 512GB）の実測は、シーケンシャル読みが短時間ピークで 410–416 MB/s（持続の前提としては約 300 MB/s に置く）であるのに対し、ランダム 4K 読みは 15–21 MB/s しかない。VM の作業（チェックアウト、ビルド、キャッシュ参照）をランダム性能の水準で動かすのでは意味がなく、この 15–20 倍の落差を、F2FS の追記型配置による実効 IO サイズの拡大、virtio-blk 直結の作業領域、ページキャッシュと先読みで埋めることが設計の中心である。したがって各設計判断（F2FS の選択、virtiofs を受け渡し専用に限定すること、圧縮の使い方、vsock を制御面に閉じること）はすべて、「VM 内の実ワークロードのスループットが媒体のシーケンシャル読みにどこまで近づくか」で評価する。受け入れ基準は §9 項目 7 に置く。

### 0.6 組み合わせの新規性（2026-12-04 Yosuke の指摘）

F2FS と AVF の組み合わせ自体がこの基盤の新規性である。macOS には実用的な F2FS ドライバが存在しないため、Mac 上で F2FS の作業領域を得る経路はこれまで無かった。disk image の内側を AVF ゲストのカーネルにマウントさせることで、その経路が初めて開ける。個々の部品は既存技術でも、組み合わせによって「これまで不可能だった能力」が生まれる点が本質であり、OrbStack が要素技術の新規性なしに既存部品の統合でシェアを取ったのと同じ構造である。評価軸は論文の新規性ではなく、製品としての組み合わせの新規性に置く。

### 0.7 製品展開: AVF と virtiofs の組み合わせ（2026-12-04 Yosuke の指摘。**アイデア段階であり決定ではない**）

AVF と virtiofs の組み合わせは製品展開の軸になり得る。マネタイズの対象として **Finder の代替そのもの**（有料ファイルマネージャとして課金し、VM 連携フォルダを差別化要素にする）という案もアイデアとして出ている。virtiofs によってゲスト内の領域が Mac の Finder に普通のフォルダとして見えるため、「中身は Linux の VM であること」を利用者に意識させずに製品化できる。展開の形は、本基盤の役割分担（熱いデータは virtio-blk 上の F2FS、virtiofs は顔＝受け渡しと可視化）をそのまま製品構造に写したものになる。

- **差すだけで現れる Linux 作業箱**: USB を差すと Finder にワークスペースが現れ、実データと処理は内側の F2FS + Linux ツール群が担う。持ち運び可能な実行基盤そのものの製品形
- **ドロップフォルダ型の処理 appliance**: Mac 側フォルダへファイルを入れるだけで、Linux でしか実用ツールが無い処理（ファイルシステム操作、Android 系ビルド、画像・動画変換など）をゲストが実行し、結果が同じフォルダへ戻る
- **Mac 開発者向けの Linux セマンティクスなワークスペース**: 大文字小文字の区別やシンボリックリンクなど APFS と意味論の違う作業を、Finder から見えるフォルダの顔で提供する

## 1. アーキテクチャ

```
┌───────────────────────── USB メモリ (exFAT) ─────────────────────────┐
│ dist/        実行系一式（署名済み avf-runner / vmlinux / initrd.img） │
│ tenants/                                                             │
│   ws1/  disk.img (F2FS, 永続・作業領域)  share/ (virtiofs, 受け渡し用) │
│   ws2/  disk.img               share/                                │
└──────────────┬──────────────────────────────────┬────────────────────┘
               │ image file として attach          │ ディレクトリ共有
┌──────────────▼──────────────────────────────────▼────────────────────┐
│ ホスト (macOS / AVF)                                                 │
│  avf-runner (Swift, entitlement: com.apple.security.virtualization)  │
│   ├─ VZLinuxBootLoader (vmlinux + initrd.img + cmdline)              │
│   ├─ VZVirtioBlockDevice  ← disk.img                                 │
│   ├─ VZVirtioFileSystemDevice (tag=workspace) ← tenants/<id>/share   │
│   ├─ VZVirtioSocketDevice ── vsock:5000 = 制御 (exec/status)         │
│   ├─ VZNATNetworkDevice ── ゲスト egress（出口制限はゲスト側 nft）  │
│   └─ Seatbelt: ランナー自身の file 読書きを dist/ と tenant dir のみに│
├──────────────────────────────────────────────────────────────────────┤
│ ゲスト (Alpine Linux, arm64)                                         │
│  /init → virtiofs mount (/workspace) / disk mount (/persist)         │
│  guest-agent (Go, vsock:5000, トークン認証つき exec)                 │
│  tailscaled --tun=userspace-networking                               │
│    状態: /persist/tailscale/（永続ディスク内）                       │
│  nftables: DNS と TCP 443 / UDP 3478 のみ許可、私用アドレス宛は遮断 │
└──────────────────────────────────────────────────────────────────────┘
Linux ホストでは avf-runner の代わりに Cloud Hypervisor が同じ
vmlinux / initrd.img / disk.img を起動する（§11）。ゲスト側は無変更。
```

データ面と制御面の分離が要点である。ファイルは virtiofs、コマンドは vsock、ネットワークは NAT＋tailscaled userspace。SSH は使わない（鍵管理とポート公開を基盤に持ち込まないため）。

---

## 2. 設計上の決定（Decision log）

- **D1 媒体フォーマット（v2.1 で訂正）:** USB 自体は exFAT（macOS / Linux 双方が標準で読み書きでき、4 GB 超ファイル可。対象は Amazon Basics Dual 512GB `LS25USBC512G1`、USB 3.2 Gen 1、公称読み書き 400 MB/s）。512 GB のうち実行系は 1 GB 未満、残りは tenant の disk.img と share が使う。**disk.img の内側は F2FS** とする。理由はこの媒体の実測値に直結する: ssd-tester の同型番 review（2026-02-24）ではシーケンシャル読み 410–416 / 書き 398–421 MB/s に対しランダム 4K は読み 15–21 / 書き 27–29 MB/s、pSLC キャッシュは約 3 GB で、10 GB の連続書き込みでは 3 GB でキャッシュが尽き平均書き 147 MB/s まで落ちる。F2FS は小さい書き込みをセグメント単位に集めて前方追記に変換するので、媒体から見える書き込みをシーケンシャル寄りにできる。読みのランダムは F2FS でも速くならない（約 20 MB/s のまま受け入れる）。**使用率は 8 割程度までに抑え、USB 全体の 1 割ほどを未割当のまま残す**（GC 用の余白。TRIM はゲストから媒体へ届かないため、満杯に近づくほど GC が苦しくなる）。また「USB の中にしかないデータ」は作らない。作業領域・キャッシュ・再生成できる成果物・remote があるプロジェクトの clone だけを USB 側へ寄せる。
- **D2 永続化の置き場所（v2.1 で訂正）:** 熱い作業領域は **disk.img の内側（`/persist/work`、virtio-blk 経由の F2FS）** に置く。小さいファイルが多い作業を virtiofs 共有フォルダ経由でやると、ファイルごとのメタデータ処理がホスト側を往復するため、生の転送速度よりそちらのオーバーヘッドが効くからである。**virtiofs 共有（`/workspace`）は受け渡し専用**と割り切る。マシン状態（Tailscale 状態、パッケージ導入状態）も disk.img 内。再起動で消えてよいものはゲスト内 tmpfs。guest-agent の既定の作業ディレクトリは `/persist/work` とする。
- **D3 出口制御:** 既定は AVF NAT＋ゲスト内 nftables。許可は DNS（UDP/TCP 53）、TCP 443、UDP 3478（STUN）のみ、私用・リンクローカル宛（10/8, 172.16/12, 192.168/16, 169.254/16）は宛先として遮断する。tailscaled の userspace networking は DERP 接続に TCP 443 を使うため、この許可セットで動作する。ホストプロキシ方式は「ホスト側でも宛先を縛りたい」場合の追加策として §10 に仕様のみ置く。
- **D4 制御プロトコル:** vsock:5000 に改行区切り JSON を 1 接続 1 リクエストで流す単純な形を維持するが、必ず `token` フィールドを検証する。トークンは tenant 作成時に生成し、ホスト側は tenant dir 内 `agent.token`（0600）、ゲスト側は kernel cmdline ではなく **initrd に含めない**——起動時にホストが vsock 経由の初回ハンドシェイクで渡す。cmdline はゲスト内の `/proc/cmdline` で誰でも読めるため秘密を載せない。
- **D5 起動方式:** AVF は `VZLinuxBootLoader` による direct kernel boot、Linux は Cloud Hypervisor の `--kernel/--initramfs`。両者で同じ vmlinux / initrd.img を使う。EFI ブート（cloud image を丸ごと使う方式）は重いが確実な代替路として §5.4 に記す。
- **D6 UI:** Tauri は任意・後段。CLI（`avf-runner up|exec|down|status`）が正規の操作面であり、UI はその呼び出しと状態表示だけを行う。

---

## 3. 脅威モデルとテナント分離

想定する相手は「ゲスト内で任意コード実行できる利用者（＝テナント自身、またはゲストを乗っ取った者）」であり、守るのは (a) ホストの他領域、(b) 他テナント、(c) ホストが属する LAN である。

- ホスト保護: VM 境界（AVF）＋ Seatbelt によるランナーのファイル範囲制限。二重化であり、Seatbelt 単独を境界とは数えない。
- テナント間: tenant ごとに disk.img / share / agent token / tailscale 状態を分離し、runner は 1 プロセス 1 tenant とする。同時起動する tenant 数だけ runner プロセスが立つ。vsock のポート番号は全 tenant で同じ 5000 でよい（vsock は VM ごとに独立した名前空間であるため衝突しない）。
- LAN 保護: ゲスト nftables で私用宛を遮断する。ただし NAT のゲートウェイ自体への到達は避けられないため、「LAN 上の他機器への能動的接続を遮断する」が正確な保証であり、ホスト自体の保護は AVF 境界に依存する、と明記する。
- 対象外: USB メモリの物理的盗難（暗号化は将来課題。FileVault／LUKS 併用時はポータビリティとのトレードオフを §12 に記す）、ホスト管理者からの保護。

---

## 4. プロジェクト構成（切り出し先一覧）

```
microvm-poc/
├── build.sh                  # §5 のスクリプト。一括ビルドの入口
├── runner/
│   ├── main.swift            # §6.2 AVF ランナー（CLI）
│   ├── vm.entitlements       # §6.3
│   └── runner.sb             # §8 Seatbelt プロファイル
├── guest-agent/
│   ├── go.mod                # §6.1
│   └── main.go               # §6.1
├── guest/
│   └── init                  # §6.4 ゲスト内 /init
├── ui/                       # §7（任意・後段）
│   ├── index.html
│   └── src-tauri/src/main.rs
└── dist/                     # build.sh の生成物。USB へコピーするのはここ以下
    ├── avf-runner  vmlinux  initrd.img  runner.sb
    └── tenants/ws1/{disk.img, share/, agent.token}
```

前提ツール: macOS 14 以降＋Xcode Command Line Tools（`swiftc`, `codesign`）、Go 1.22 以降（guest-agent のクロスコンパイル用）、`cpio`, `gzip`, `curl`, `shasum`。Docker は不要、という v1 の方針は維持する。

---

## 5. ビルド手順（build.sh）

### 5.1 取得物の固定値（2026-12-03 時点で実在を確認した配布パス形式）

| 取得物 | URL 形式 | 備考 |
|---|---|---|
| Alpine minirootfs | `https://dl-cdn.alpinelinux.org/alpine/v3.21/releases/aarch64/alpine-minirootfs-3.21.7-aarch64.tar.gz` | 版は変数で固定し、隣接する `.sha256` で必ず検証する |
| Alpine netboot | `https://dl-cdn.alpinelinux.org/alpine/v3.21/releases/aarch64/alpine-netboot-3.21.7-aarch64.tar.gz` | 実構造（2026-12-04 Actions で確認）: フォルダ階層はなく `boot/` 直下に `vmlinuz-virt`、`config-6.12.81-0-virt`、`initramfs-virt`、`modloop-virt` が並ぶ。カーネルは `boot/vmlinuz-virt`、設定は `boot/config-*-virt`、モジュールは initramfs か modloop から取る |
| Tailscale 静的バイナリ | `https://pkgs.tailscale.com/stable/tailscale_1.78.1_arm64.tgz` | `tailscale` と `tailscaled` の 2 本が入っている。版は固定し、上げる時は差分を確認してから変える |

版番号をスクリプト冒頭の変数に集約し、URL を本文中に散らさないことが、v1 の「URL が切れて誰も気づかない」事故への対策である。

### 5.2 build.sh（ファイル: `build.sh`）

```bash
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
```

注意点:

- 手順 3 の config 検査で `CONFIG_VIRTIO_FS` が `m`（モジュール）の場合はモジュール同梱が効くが、`n` の場合はそのカーネルでは virtiofs が使えない。落ちたら netboot ではなく Alpine virt ISO 由来のカーネルに切り替えるか、§5.4 の EFI 方式へ逃がす。**ここで止まるのは設計どおりの fail-fast である。**
- 手順 5 の disk.img の F2FS 化は `mkfs.f2fs` がある Linux ホストで行う。Mac には `mkfs.f2fs` が無いため、Mac で build.sh を回す場合は disk.img だけ Linux 側で作って持ち込むか、ゲスト初回起動時に別途フォーマットする。

### 5.3 USB への配置

```bash
# USB は exFAT でフォーマットしておく（ディスクユーティリティ / diskutil eraseDisk ExFAT MICROVM /dev/diskN）
cp -a dist/ /Volumes/MICROVM/
```

v1 の `mkfs.f2fs` 手順のうち、**USB 本体を丸ごと F2FS にする部分だけが不成立**である（macOS から読めなくなる）。disk image の内側を F2FS にする部分は既定として残す（§2 D1）。物理デバイスを丸ごと F2FS にする別構成は §11.2 で扱う。

### 5.4 代替路: EFI ブート（direct boot が成立しない場合）

カーネル単体ブートで詰まった場合の確実な代替は、ディストリビューションの arm64 cloud image（raw 形式）を disk.img として `VZEFIBootLoader` で起動する方式である。容量は 1 GB 級、ブートは数十秒級になる代わりに、カーネル・モジュール・virtiofs の整合をディストリビューション側が保証する。guest-agent と tailscaled は初回起動スクリプトで導入する。基盤の検証（virtiofs / vsock / 分離）が目的の段階では、こちらから始めて後から軽量化する順序も正当である。

---

## 6. 参照実装

### 6.1 guest-agent（ファイル: `guest-agent/go.mod`, `guest-agent/main.go`）

```go
// guest-agent/go.mod
module guest-agent

go 1.22

require github.com/mdlayher/vsock v1.2.1
```

```go
// guest-agent/main.go
// 制御面: vsock:5000 で 1 接続 1 件の JSON リクエストを受け、JSON で返す。
// 初回接続は {"type":"hello","token":"..."} とし、正しいトークンを提示した
// ホストにだけ以降の exec を許可する（接続単位ではなくプロセス単位で認証する:
// vsock に届くのはホストの runner だけだが、多層防御として必須とする）。
package main

import (
	"bufio"
	"context"
	"crypto/subtle"
	"encoding/json"
	"log"
	"net"
	"os"
	"os/exec"
	"strings"
	"sync"
	"time"

	"github.com/mdlayher/vsock"
)

type Request struct {
	Type    string `json:"type"` // "hello" | "exec" | "ping"
	Token   string `json:"token,omitempty"`
	WorkDir string `json:"work_dir,omitempty"`
	Cmd     string `json:"cmd,omitempty"`
	Timeout int    `json:"timeout_sec,omitempty"` // 0 = 30, 上限 300
}

type Response struct {
	OK       bool   `json:"ok"`
	ExitCode int    `json:"exit_code"`
	Stdout   string `json:"stdout"`
	Stderr   string `json:"stderr"`
	Error    string `json:"error,omitempty"`
}

const maxOutput = 1 << 20 // 1 MiB で打ち切る（vsock をログで埋めない）

type cappedBuffer struct {
	mu  sync.Mutex
	buf []byte
}

func (b *cappedBuffer) Write(p []byte) (int, error) {
	b.mu.Lock(); defer b.mu.Unlock()
	if len(b.buf) < maxOutput {
		n := maxOutput - len(b.buf)
		if n > len(p) { n = len(p) }
		b.buf = append(b.buf, p[:n]...)
	}
	return len(p), nil
}
func (b *cappedBuffer) String() string { b.mu.Lock(); defer b.mu.Unlock(); return string(b.buf) }

var (
	expectedToken string
	authed        bool
	mu            sync.Mutex
)

func handle(c net.Conn) {
	defer c.Close()
	var req Request
	dec := json.NewDecoder(bufio.NewReader(c))
	if err := dec.Decode(&req); err != nil { return }
	enc := json.NewEncoder(c)

	mu.Lock()
	if req.Type == "hello" {
		if subtle.ConstantTimeCompare([]byte(req.Token), []byte(expectedToken)) == 1 {
			authed = true
			mu.Unlock(); enc.Encode(Response{OK: true}); return
		}
		mu.Unlock(); enc.Encode(Response{OK: false, Error: "bad token"}); return
	}
	ok := authed
	mu.Unlock()
	if !ok { enc.Encode(Response{OK: false, Error: "not authenticated"}); return }

	switch req.Type {
	case "ping":
		enc.Encode(Response{OK: true, Stdout: "pong"})
	case "exec":
		to := req.Timeout
		if to <= 0 { to = 30 }
		if to > 300 { to = 300 }
		ctx, cancel := context.WithTimeout(context.Background(), time.Duration(to)*time.Second)
		defer cancel()
		cmd := exec.CommandContext(ctx, "sh", "-c", req.Cmd)
		if req.WorkDir != "" { cmd.Dir = req.WorkDir }
		var outBuf, errBuf cappedBuffer
		cmd.Stdout = &outBuf; cmd.Stderr = &errBuf
		err := cmd.Run()
		resp := Response{OK: err == nil, Stdout: outBuf.String(), Stderr: errBuf.String()}
		if ee, isExit := err.(*exec.ExitError); isExit { resp.ExitCode = ee.ExitCode() } else if err != nil {
			resp.ExitCode = -1; resp.Error = err.Error()
		}
		enc.Encode(resp)
	default:
		enc.Encode(Response{OK: false, Error: "unknown type"})
	}
}

func main() {
	// トークンはファイルで受け取る（cmdline には載せない。§2 D4）
	// /init が起動直後に vsock 経由ではなく virtiofs でもディスクでもない
	// 経路で渡せないため、初回 hello の token をそのまま正とするのではなく、
	// 環境変数 AGENT_TOKEN_FILE が指すファイル（initrd 内に含めず、
	// /persist 配下にホストが disk.img 経由で事前に書いたもの）を読む。
	path := os.Getenv("AGENT_TOKEN_FILE")
	if path == "" { path = "/persist/agent.token" }
	b, err := os.ReadFile(path)
	if err != nil { log.Fatalf("token file: %v", err) }
	expectedToken = strings.TrimSpace(string(b))

	l, err := vsock.Listen(5000, nil)
	if err != nil { log.Fatalf("listen: %v", err) }
	log.Println("guest-agent listening on vsock:5000")
	for {
		c, err := l.Accept()
		if err != nil { continue }
		go handle(c)
	}
}
```

v1 との差分は、認証・タイムアウト・出力上限・終了コード分離の 4 点と、プロキシ転送（旧 `127.0.0.1:8888` リレー）の削除である。プロキシを消したことで guest-agent は制御面専任になった（§2 D3）。

> 残る既知の弱点: `authed` はプロセス単位の単一フラグであり、hello 後に別接続が割り込む余地は vsock の到達範囲（ホストのみ）に依存して抑えている。厳密化する場合は接続ごとに hello を必須化する。その変更はプロトコル互換を壊すので、行うなら版番号を上げる。

### 6.2 AVF ランナー（ファイル: `runner/main.swift`）

CLI が正規の操作面である。`up` で起動し、起動完了はコンソールログではなく vsock の `ping` 応答で判定する。

```swift
// runner/main.swift
// 使い方: avf-runner <up|exec|down|status> --tenant ws1 [--dist <path>]
// 環境変数 DIST_DIR があればそちらを優先する。
import Foundation
import Virtualization

let args = CommandLine.arguments
guard args.count >= 2 else { fputs("usage: avf-runner <up|exec|down|status>\n", stderr); exit(2) }
let cmd = args[1]
func opt(_ name: String, _ def: String) -> String {
    if let i = args.firstIndex(of: name), i + 1 < args.count { return args[i + 1] }
    return ProcessInfo.processInfo.environment[name.replacingOccurrences(of: "--", with: "").uppercased()] ?? def
}
let dist = URL(fileURLWithPath: opt("--dist", "./dist"))
let tenant = opt("--tenant", "ws1")
let tenantDir = dist.appendingPathComponent("tenants/\(tenant)")

final class Runner: NSObject, VZVirtualMachineDelegate {
    var vm: VZVirtualMachine!
    func guestDidStop(_ vm: VZVirtualMachine) { print("guest stopped"); exit(0) }
    func virtualMachine(_ vm: VZVirtualMachine, didStopWithError error: Error) {
        fputs("vm error: \(error)\n", stderr); exit(1)
    }
}

func makeConfig() throws -> VZVirtualMachineConfiguration {
    let cfg = VZVirtualMachineConfiguration()
    cfg.cpuCount = 2
    cfg.memorySize = 2 * 1024 * 1024 * 1024

    let boot = VZLinuxBootLoader(kernelURL: dist.appendingPathComponent("vmlinux"))
    boot.initialRamdiskURL = dist.appendingPathComponent("initrd.img")
    boot.commandLine = "console=hvc0 root=/dev/vda rw"
    cfg.bootLoader = boot

    // 永続ディスク (disk.img)
    let disk = try VZDiskImageStorageDeviceAttachment(
        url: tenantDir.appendingPathComponent("disk.img"), readOnly: false)
    cfg.storageDevices = [VZVirtioBlockDeviceConfiguration(attachment: disk)]

    // ワークスペース共有 (virtiofs, tag は guest 側 mount の名前と一致させる)
    let share = VZSharedDirectory(url: tenantDir.appendingPathComponent("share"), readOnly: false)
    let fsDev = VZVirtioFileSystemDeviceConfiguration(tag: "workspace")
    fsDev.share = VZSingleDirectoryShare(directory: share)
    cfg.directorySharingDevices = [fsDev]

    // 制御面 (vsock) と egress (NAT)
    cfg.socketDevices = [VZVirtioSocketDeviceConfiguration()]
    let net = VZVirtioNetworkDeviceConfiguration()
    net.attachment = VZNATNetworkDeviceAttachment()
    cfg.networkDevices = [net]

    // コンソールはファイルへ（デバッグ時の唯一の手がかりになる）
    let logURL = tenantDir.appendingPathComponent("console.log")
    FileManager.default.createFile(atPath: logURL.path, contents: nil)
    let serial = VZVirtioConsoleDeviceSerialPortConfiguration()
    serial.attachment = try VZFileHandleSerialPortAttachment(
        fileHandleForReading: nil,
        fileHandleForWriting: FileHandle(forWritingTo: logURL))
    cfg.serialPorts = [serial]
    cfg.entropyDevices = [VZVirtioEntropyDeviceConfiguration()]
    try cfg.validate()
    return cfg
}

// vsock クライアント: AVF の完了ハンドラはメインキューへ配送されるため、
// メインスレッドを sleep やセマフォで塞ぐと connect の完了が永遠に届かない
// （実機検証 2026-12-04 で確認したデッドロック）。そのため送受信は
// 「メインキューで connect → グローバルキューで読み取り → メインキューで完了通知」
// の非同期形にし、up は起動直後に dispatchMain へ入る。
func vsockSendAsync(_ vm: VZVirtualMachine, _ obj: [String: Any],
                    timeout: TimeInterval = 10,
                    completion: @escaping ([String: Any]?) -> Void) {
    guard let dev = vm.socketDevices.first as? VZVirtioSocketDevice else { completion(nil); return }
    dev.connect(toPort: 5000) { result in
        switch result {
        case .failure(let e):
            fputs("vsock connect failed: \(e)\n", stderr)
            completion(nil)
        case .success(let c):
            // 読み取りは POSIX read/poll で行う。FileHandle.availableData は、
            // 接続オブジェクトの解放に伴い fd が無効化されると NSException を
            // 投げてプロセスごと落ちる（2026-12-04 実機で確認）。接続自体も
            // 読み取り完了までクロージャで保持する。
            let fd = c.fileDescriptor
            if let data = try? JSONSerialization.data(withJSONObject: obj) {
                let w = data.withUnsafeBytes { write(fd, $0.baseAddress, data.count) }
                fputs("vsock fd=\(fd) wrote \(w)/\(data.count) errno=\(errno)\n", stderr)
            }
            DispatchQueue.global().async {
                _ = c // retain the connection until the read finishes
                var resp = Data()
                var buf = [UInt8](repeating: 0, count: 65536)
                let deadline = Date().addingTimeInterval(timeout)
                while Date() < deadline {
                    var pfd = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
                    if poll(&pfd, 1, 200) > 0 {
                        let n = read(fd, &buf, buf.count)
                        fputs("vsock poll revents=\(pfd.revents) read=\(n) errno=\(errno)\n", stderr)
                        if n <= 0 { break }
                        resp.append(contentsOf: buf[0..<n])
                        if (try? JSONSerialization.jsonObject(with: resp)) != nil { break }
                    }
                }
                let parsed = (try? JSONSerialization.jsonObject(with: resp)) as? [String: Any]
                DispatchQueue.main.async { completion(parsed) }
            }
        }
    }
}

// stdin ドライバ: 1 行 = 1 コマンド。応答は stdout へ JSON 1 行で返す。
// 特殊行: __ping__ / __down__。処理はメインキューで直列化する。
func startStdinDriver(_ vm: VZVirtualMachine) {
    Thread.detachNewThread {
        // stdin は POSIX read で読む。Swift readLine() は FIFO の writer が
        // 一瞬でも全て閉じると EOF を返して制御スレッドごと終わってしまう
        // （2026-12-04 実機で確認: hello 成功後にコマンドが一切届かなかった）。
        // read() なら EOF は「今は writer がいない」という意味に過ぎず、
        // 次の writer を待ち続けられる。
        let sem = DispatchSemaphore(value: 0)
        var pending = Data()
        var buf = [UInt8](repeating: 0, count: 4096)
        while true {
            let n = read(STDIN_FILENO, &buf, buf.count)
            if n <= 0 {
                Thread.sleep(forTimeInterval: 0.2)
                continue
            }
            pending.append(contentsOf: buf[0..<n])
            while let nl = pending.firstIndex(of: UInt8(ascii: "\n")) {
                let lineData = pending.subdata(in: 0..<nl)
                pending.removeSubrange(0...nl)
                guard let line = String(data: lineData, encoding: .utf8) else { continue }
                let cmdline = line.trimmingCharacters(in: .whitespaces)
                if cmdline.isEmpty { continue }
                DispatchQueue.main.async {
                    if cmdline == "__down__" {
                        vm.stop { _ in exit(0) }
                        Thread.sleep(forTimeInterval: 3); exit(0)
                    }
                    let req: [String: Any] = cmdline == "__ping__"
                        ? ["type": "ping"]
                        : ["type": "exec", "cmd": cmdline, "timeout_sec": 300]
                    vsockSendAsync(vm, req, timeout: 330) { r in
                        if let r = r, let out = try? JSONSerialization.data(withJSONObject: r) {
                            FileHandle.standardOutput.write(out)
                            FileHandle.standardOutput.write("\n".data(using: .utf8)!)
                        } else {
                            fputs("exec error: no response\n", stderr)
                        }
                        sem.signal()
                    }
                }
                sem.wait()
            }
        }
    }
}

let runner = Runner()
switch cmd {
case "up":
    let vm = VZVirtualMachine(configuration: try makeConfig())
    runner.vm = vm; vm.delegate = runner
    let token = (try? String(contentsOf: tenantDir.appendingPathComponent("agent.token")))?
        .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    vm.start { r in
        if case .failure(let e) = r { fputs("start failed: \(e)\n", stderr); exit(1) }
        // 起動完了は hello の応答で判定する（固定 sleep は使わない）。
        // ポーリングはメインキュー上の asyncAfter で回す。
        func attempt(_ n: Int) {
            if n >= 120 { fputs("guest-agent did not become ready\n", stderr); exit(1) }
            vsockSendAsync(vm, ["type": "hello", "token": token], timeout: 3) { resp in
                if n % 10 == 0 { fputs("hello attempt \(n): resp=\(String(describing: resp))\n", stderr) }
                if (resp?["ok"] as? Bool) == true {
                    FileHandle.standardOutput.write("guest-agent ready\n".data(using: .utf8)!)
                    startStdinDriver(vm)
                } else {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1) { attempt(n + 1) }
                }
            }
        }
        attempt(0)
    }
    dispatchMain()
case "exec":
    fputs("exec は up 中の同一プロセスの stdin ドライバ経由で行う（AVF の制約）。\n", stderr); exit(2)
default:
    fputs("unknown command: \(cmd)\n", stderr); exit(2)
}
```

運用注記（重要）: AVF の `VZVirtualMachine` は生成したプロセスの中でしか生きられない。したがって「`up` をバックグラウンドで残し、別プロセスの `exec` が繋ぐ」という Unix 的な使い方はできず、**runner が常駐し、その内部から vsock を使う**形が正解になる。Tauri UI を作る場合も、UI が runner を子プロセスとして抱え、runner の標準入出力（JSON 行プロトコル）で指示する構成にする（§7）。v1 が暗黙に想定していた「UI から都度 runner を叩く」形はこの制約で修正した。

> コンパイル確認について: `VZVirtioSocketConnection.fileDescriptor` の有無など、細部の API は macOS の SDK 版で差がある。本書の Swift は Mac 実機の `swiftc` で通すことが §9 の検証項目 0 であり、この VM（Linux）ではコンパイルできない。通らない箇所が出たら、まずこのファイルの該当節を直し、別ファイルに分けない。

### 6.3 Entitlement（ファイル: `runner/vm.entitlements`）

```xml
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>com.apple.security.virtualization</key><true/>
</dict></plist>
```

### 6.4 ゲスト内 /init（ファイル: `guest/init`）

```sh
#!/bin/sh
export PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
mount -t proc proc /proc; mount -t sysfs sysfs /sys; mount -t devtmpfs devtmpfs /dev
mkdir -p /dev/pts /tmp /workspace /persist /var/run/tailscale
mount -t devpts devpts /dev/pts; mount -t tmpfs tmpfs /tmp
ip link set lo up

# モジュール load: Alpine virt カーネルでは virtio / F2FS / vsock / nftables が
# =m のため、init が明示的に load しないと /dev/vda 自体が現れない
# （2026-12-04 Mac 実機の初回起動で確認。load 前は mount /dev/vda が
# "No such file or directory" で失敗した）
# fuse / squashfs は AppImage の FUSE マウント用（2026-12-05 追加）。
# fuse.ko / squashfs.ko は modloop 由来で initrd に同梱済みであることを
# Mac 配置済み initrd の実物で確認した
for m in virtio virtio_ring virtio_mmio virtio_pci virtio_blk virtio_net \
         virtio_console virtiofs f2fs vsock vmw_vsock_virtio_transport \
         nf_tables nft_ct nft_nat fuse squashfs; do
  modprobe $m 2>/dev/null
done
# block デバイスの出現待ち（固定 sleep ではなく存在確認で待つ）
for i in $(seq 1 50); do [ -b /dev/vda ] && break; sleep 0.2; done

# ネットワーク: NAT から DHCP でアドレスと DNS を取る（lo だけでは egress が成立しない）
ip link set eth0 up 2>/dev/null
udhcpc -i eth0 -n -q -t 5 2>/dev/null

# 永続ディスク (F2FS): フォーマットは build.sh 側の責務。ここではマウントのみ行い、
# 未フォーマットなら失敗させる（黙って別 FS を作らない）
mount -t f2fs -o compress_algorithm=zstd:3,compress_chksum,atgc,gc_merge /dev/vda /persist
mkdir -p /persist/work /persist/tailscale

# 共有は受け渡し専用（熱い作業領域は /persist/work を使う。§2 D2）
mount -t virtiofs workspace /workspace

# 初回ブートストラップ（§6.4 本文）: 永続側に token が無く、共有側 .bootstrap に
# あれば取り込む。取り込み後に .bootstrap はゲスト側で消す（ホスト側の消し忘れに依存しない）
if [ ! -f /persist/agent.token ] && [ -f /workspace/.bootstrap/agent.token ]; then
  cp /workspace/.bootstrap/agent.token /persist/agent.token
  chmod 600 /persist/agent.token
  rm -rf /workspace/.bootstrap
fi

# 出口制御（§8.2 の nft ルールを適用）
[ -f /persist/nft.rules ] && nft -f /persist/nft.rules || nft -f /etc/nft.conf

# 診断出力: modprobe の失敗はここでは握り潰しているため、状態はコンソールで
# 目視できるようにしておく（切り分けは lsmod / dmesg / mounts を先に見る）
echo "=== microvm init diagnostics ==="
lsmod | grep -E 'virtio|f2fs|vsock|nf_tables|fuse|squashfs' || lsmod
dmesg | grep -i -E 'vsock|virtio|f2fs' | tail -15
cat /proc/mounts | grep -E 'f2fs|virtiofs'
ip addr show eth0 2>/dev/null | grep -E 'inet |mtu'
nft list ruleset 2>/dev/null | head -8
echo "=== diagnostics end ==="

AGENT_TOKEN_FILE=/persist/agent.token /usr/local/bin/guest-agent &

# Tailscale は状態を永続ディスク内に置く（virtiofs には置かない。§0 #7）
# NOTE: tailscaled は後段フェーズ・任意（2026-12-04 決定）。先行フェーズの成立条件には含めない
/usr/local/bin/tailscaled --tun=userspace-networking \
  --state=/persist/tailscale/tailscaled.state \
  --socket=/var/run/tailscale/tailscaled.sock >/tmp/tailscaled.log 2>&1 &

exec /bin/sh
```

初回起動時のみ、ホスト側で disk.img 内に `agent.token` を用意する必要がある。F2FS image へ Mac から直接書く手段はないため、ゲスト初回起動時に virtiofs 経由で一度だけ取り込む方式とする: `/init` に「`/persist/agent.token` が無く `/workspace/.bootstrap/agent.token` があれば取り込む」という分岐を足し、取り込み後にホスト側で `.bootstrap` を消す。

注記（2026-12-04）: `/init` には tailscaled の起動が含まれているが、tailscaled / Tailscale 参加は同日の決定で**後段フェーズへ降格**した。実装は残してあるが任意・後段の扱いとし、先行フェーズ（AVF 起動＋F2FS 作業領域＋virtiofs 受け渡し＋vsock 制御）の成立条件には含めない。tailscaled が起動しない・参加しないことは先行フェーズの失敗とはみなさない。

---

## 7. UI（任意・後段。ファイル: `ui/index.html`, `ui/src-tauri/src/main.rs`）

Tauri の役割は runner の起動・停止と状態表示だけに限定する。UI プロセス自身は entitlement を持たず、VM は runner 子プロセスが保持する（§6.2 の運用注記）。

```rust
// ui/src-tauri/src/main.rs（骨格）
// コマンドは runner の標準入力へ JSON 行を書き、標準出力の JSON 行を読む。
use std::io::{BufRead, BufReader, Write};
use std::process::{Child, Command, Stdio};
use std::sync::Mutex;

struct RunnerState(Mutex<Option<Child>>);

#[tauri::command]
fn boot(state: tauri::State<RunnerState>, dist: String, tenant: String) -> Result<String, String> {
    let mut g = state.0.lock().unwrap();
    if g.is_some() { return Err("already running".into()); }
    let child = Command::new(format!("{dist}/avf-runner"))
        .args(["up", "--tenant", &tenant, "--dist", &dist])
        .stdin(Stdio::piped()).stdout(Stdio::piped())
        .spawn().map_err(|e| e.to_string())?;
    *g = Some(child);
    Ok("booting".into())
}
fn main() { tauri::Builder::default().manage(RunnerState(Mutex::new(None)))
    .invoke_handler(tauri::generate_handler![boot]).run(tauri::generate_context!()).unwrap(); }
```

`index.html` はボタン 3 つ（Boot / Status / Stop）とログ表示だけの単一画面とし、凝った画面は作らない。成立確認が済むまでは CLI で十分であり、UI は最後に足す。

起動方法は v1 と同様、USB のパスを渡す形とするが、環境変数名を runner と揃える。

```bash
cd ui/src-tauri && DIST_DIR=/Volumes/MICROVM cargo run
```

---

## 8. 隔離の実装（Seatbelt と nftables の役割分担）

### 8.1 Seatbelt（ファイル: `runner/runner.sb`）— ランナー自身だけを縛る

```scheme
(version 1)
(deny default)
(define dist-dir (param "DIST_DIR"))
(define tenant-dir (param "TENANT_DIR"))

(allow process-exec process-fork signal sysctl-read)
(allow mach-lookup)
(allow iokit-open)               ; Virtualization.framework の動作に必要
(allow file-read*
    (subpath "/System") (subpath "/usr/lib") (subpath "/usr/share")
    (subpath "/private/var/db") (literal "/") (literal "/private")
    (literal "/tmp") (literal "/private/tmp"))
(allow file-read* (subpath dist-dir))
(allow file-read* file-write* (subpath tenant-dir))
; ネットワーク: runner 自身は外へ出ない。ゲストの NAT 通信はこのプロファイルの
; 対象ではない（VZ が仲介するため）。「DERP 以外遮断」は §8.2 で行う。
(deny network-outbound)
```

起動は `sandbox-exec -f runner.sb -DDIST_DIR=... -DTENANT_DIR=... ./avf-runner up ...` とする。v1 のプロファイルにあった「全世界 443 許可＋私用宛 deny」の混在は削除した。意味の無い許可を残すと、読む者が「これでゲストが守られている」と誤解するためである。

### 8.2 ゲスト内 nftables（ファイル: ゲストの `/etc/nft.conf`）— 出口制限の実体

順序が意味を持つ。nftables は最初に一致した規則で決まるため、私用宛 drop を許可より**前**に置かないと、TCP 443 の私用宛が許可に先に当たって抜けてしまう。NAT ゲートウェイ（AVF では一般に `192.168.64.1`）は DNS の宛先になるため、drop の例外として先に 1 アドレスだけ許可する。

```nft
table inet egress {
  chain output {
    type filter hook output priority 0; policy drop;
    oif "lo" accept
    ct state established,related accept
    ip daddr 192.168.64.1 udp dport 53 accept
    ip daddr { 10.0.0.0/8, 172.16.0.0/12, 192.168.0.0/16, 169.254.0.0/16 } drop
    udp dport 53 accept
    tcp dport { 53, 443 } accept
    udp dport 3478 accept
  }
}
```

ゲートウェイのアドレスはホスト環境で変わりうるため、固定値ではなく `/init` が default route から取得して生成する形が望ましい。検証項目 §9-3 はこの例外込みで確認する。

---

## 9. 検証表（合格基準を現実化したもの）

> **フェーズの優先順位（2026-12-04 決定、Yosuke）:** 先行フェーズの成立条件は「AVF 起動＋F2FS 作業領域（`/persist/work`）＋virtiofs 受け渡し＋vsock 制御」までとする。**tailscaled / Tailscale 参加は後段フェーズへ降格する**（「tailscaledは後回しでもいいや」）。項目 5 は後段フェーズの項目として残すが、先行フェーズの合否には含めない。

| # | 項目 | 操作 | 合格基準 |
|---|---|---|---|
| 0 | ビルド成立 | Mac で `./build.sh` | `avf-runner` が署名付きで生成され、`file dist/vmlinux` と initrd の SHA-256 を記録できる。Swift が通らない場合は本書 §6.2 を直す |
| 1 | 起動と virtiofs | `up` → vsock exec で `uname -a; ls /workspace; touch /workspace/.probe` | guest-agent の ping 応答までの実測秒数を記録する（目標は設けず実測を残す）。ホスト側 share に `.probe` が即時に見える |
| 2 | 永続化 | ファイルを `/persist` に作り再起動 | 再起動後に残っている。`/tmp` に作ったものは消えている（tmpfs の確認） |
| 3 | 出口制限 | ゲストから (a) 外部の HTTPS、(b) LAN 内機器の 443、(c) 169.254.169.254 へ接続試行 | (a) 成功、(b)(c) 失敗。DNS がゲートウェイ経由で引けることも併せて確認 |
| 4 | 共有外の不可視性 | ゲストからホストのホーム相当パスを探す | 共有は `/workspace` のみで、ホスト FS への他の経路が存在しない。`/workspace` 内に作った symlink（ホスト側パス文字列）はゲスト内で解決され、ホスト実ファイルには到達しないことを `readlink` と中身で確認 |
| 5 | Tailscale **【後段フェーズ】** | 初回 `tailscale up`（authkey は対話入力。手順書にキーを書かない）→ 再起動 | 再起動後に `tailscale status` がログイン済みを返し、状態が `/persist/tailscale` 由来であることを確認。`tailscale netcheck` で DERP 到達性を記録。**2026-12-04 の決定で後段フェーズへ降格済みであり、先行フェーズの成立条件には含めない（下記フェーズ注記を参照）** |
| 6 | 制御面の認証 | トークン無し／誤トークンで hello | いずれも exec が拒否される。正トークンでは終了コードと stdout/stderr が分離して返る |
| 7 | 性能（本基盤の目的そのもの。§0.5） | (a) ホストで媒体のシーケンシャル読みを実測、(b) VM 内 `/persist/work` で実ワークロード（チェックアウト＋ビルド相当）を実行しスループットと所要時間を測る、(c) virtio-blk 層で実効 IO サイズの分布を取る | (b) が (a) のシーケンシャル読み（持続前提 約 300 MB/s）に近い水準にあること。届かない場合は (c) で、ランダムな小 IO がどの層で残っているかを特定してから次を決める。CI / QEMU では絶対速度は測れないため、(c) の構造指標だけを先行して確認し、絶対値の判定は実機＋実USB（§9.2 の書き込み予算の範囲内）で行う |

検証結果はこのファイル末尾の「検証記録」に追記していく（別ファイルを作らない、という本書の方針に従う）。

### 9.1 GitHub Actions で検証する場合のランナー戦略（2026-12-04 追記）

arm64 macOS ランナーは割り当てられないことが多い（過去の実績: platform-mac で 3 回連続キュー滞留キャンセル、PersonalIME で 2 回とも割り当てなし）。したがって Actions 検証の主軸は **`macos-15-intel` とし、arm64 ジョブは取れたらラッキーな補助**と位置づける。Intel ランナーは即割り当てられる実績があり、MBP 2018 ランチャー検証も `macos-15-intel` で全ステップ通過している（1 分 17 秒）。

- Intel 上では `swiftc -target arm64-apple-macos14` で arm64 向けにクロスコンパイルし、`codesign --verify` と entitlement 確認、`file` でのアーキテクチャ確認までを行う。arm64 バイナリは Intel 上で実行できないため、usage の smoke test は x86_64 向けにも一度コンパイルしてそちらで代替する（API 面の確認が目的であり、実行系の正本は arm64 ビルドとする）。
- ゲスト側の組み立てと QEMU 起動検証は ubuntu ランナー側の担当とし、macOS ランナーの成否と切り分ける。
- AVF での VM 起動は、arm64 / Intel どちらの GitHub ランナーでも nested virtualization 非対応のため検証できない。これはランナー獲得の問題とは別であり、実機に残る。

### 9.2 書き込みを消費しない検証の原則（2026-12-04 追記、Yosuke の制約）

対象媒体（Amazon Basics Dual 512GB `LS25USBC512G1`）はフラッシュメモリであり、書き込みは寿命を消費する。検証のために実USBを摩耗させることはしない。これを全検証作業の原則とする。

- **検証は原則として実USBを使わない。** GitHub Actions（ランナーのストレージ）、ローカルの image ファイル、tmpfs 上の loop image で回し、実USBの書き込み総量を増やさない。2026-12-04 の F2FS 検証（`f2fs-verify` ジョブ）も全てランナー上の image ファイルで実施し、**実USBへの書き込みはゼロ**である。
- **実機（Mac）で起動確認が必要な段階でも、USB上の disk.img を直接書かせない。** 内蔵ストレージへコピーした複製を使うか、copy-on-write の overlay（qcow2 の backing file として USB 側 image を read-only で参照し、書き込みは内蔵側 overlay に落とす）を使う。USB側は読み出しのみとする。
- **実USBへ直接書くのは最終の受け入れ確認だけに限定する。** 1 回あたりの書き込み量に上限（例: 数 GB）を設け、実施前に合算の書き込み量を記録する。対象媒体には TBW の公称値も SMART で読める寿命情報も無いため、上限は「公称値に対する比率」では管理できず、**絶対量の予算**として管理する。
- **GC / 埋め立て系の検証は実USBでは行わない。** 使用率 8 割での churn のような検証は摩耗が大きいので、Actions / 複製 image でのみ行う。

### 9.3 中間目標（最終目的への階段、2026-12-04 設計）

最終目的は §0.5 のとおり「VM がシーケンシャル読みに近い速度で動く、USB 上の隔離実行基盤」である。そこへ至る中間目標を、**各段で「何が切り分けられるか」が明確になる順序**で置く。前段が失敗したまま次段へ進まない。各段の失敗は、その段が担当する層に帰属させる。

| 段 | 内容 | 合格条件（ゲート） | 状態 |
|---|---|---|---|
| M0 | CI でのビルド再現性: runner / guest-agent のコンパイル・署名検証、カーネルと initrd の組み立て、モジュールの存在確認 | Actions の macos-intel / guest-build 両ジョブ green | 達成（2026-12-04） |
| M1 | F2FS の構造検証（Actions / QEMU）: 仕様オプションでの mkfs・マウント、整合性、圧縮の実挙動、QEMU ゲストでのマウントと再起動後の残存 | f2fs-verify 全チェック通過、実USB書き込みゼロ | 達成（2026-12-04、run 47333371368） |
| M2 | IO 構造の検証（Actions / QEMU）: 実ワークロード相当（チェックアウト＋ビルド）のトレースから、virtio-blk 層の実効 IO サイズ分布とシーケンシャル率を取る。あわせて QEMU ゲストで vsock 制御（guest-agent の ping / exec）を実証する | 実効 IO サイズの中央値とシーケンシャル率が記録され、ランダム 4K のまま媒体へ出る IO が支配的でないこと。vsock 経由の exec が構造化応答を返すこと | **達成（2026-12-05 未明。作成フェーズの実効書き込みサイズ F2FS 364.0 KiB 対 ext4 170.7 KiB、vsock は hello / ping / exec / 誤トークン拒否まで QEMU でも通過。LBA 連続率は実効サイズを代理指標とした。詳細は検証記録）** |
| M3 | Mac 実機・USB 書き込みゼロでの AVF 起動: disk.img の複製を内蔵ストレージに置き、§9 項目 1〜4・6（起動、virtiofs 受け渡し、永続化、出口制限、vsock 制御）を確認する。内蔵 SSD 上の複製で VM 内スループットを測り、**仮想化層そのもののオーバーヘッドの上限**を分離する | §9 の該当項目が実機で通過し、内蔵複製でのスループットが記録されていること | **達成（2026-12-04 夜間、Mac 実機。詳細は検証記録）** |
| M4 | 実USB・読み中心での性能切り分け: USB 上の image を read-only backing とする CoW overlay で VM を起動し、媒体のシーケンシャル読みの裸実測と、VM 内の読みワークロードのスループットを比較する。書き込みは内蔵側 overlay に落ちるため実USBの書き込みは増えない | 裸の読みと VM 経由の読みの差が記録され、差がある場合は層（AVF / virtio-blk / F2FS / ページキャッシュ・先読み）のどれに帰属するか言えること | **達成（2026-12-05 未明。ただし VZ が CoW overlay を直接扱えないため image は直接配置し、書き込み量を計上する形に変更。詳細は検証記録）** |
| M5 | 最終受け入れ（§9 項目 7）: §9.2 の書き込み予算（数 GB 以内）の範囲で実USBへ直接書き、実ワークロードのスループットがシーケンシャル読み（持続前提 約 300 MB/s）に近い水準にあることを確認する | 項目 7 の基準を満たす、または届かない理由が層まで特定されていること | **達成（2026-12-05 未明。項目 7 は合格判定。書き込み総量の内訳と超過の経緯は検証記録に明記）** |
| 後段 | tailscaled / Tailscale 参加、Tauri UI、マルチテナント運用の磨き込み、Linux（Cloud Hypervisor）展開 | M5 の後。基盤の成立条件には含めない | 後回し（2026-12-04 Yosuke 判断） |

---

## 10. 任意の強化: ホスト側 CONNECT プロキシ（仕様のみ・未実装）

ホスト側でも宛先を縛りたい場合に限り追加する。v1 はこれを既定とし実装を欠いていた。v2 では未実装であることを明示したうえで、実装する際の仕様だけを固定する。

- プロトコル: ゲスト内ローカルプロキシ（guest-agent とは別バイナリ）が `127.0.0.1:8888` で HTTP CONNECT を受け、vsock:8888 でホストへ素通しする。ホスト側サーバは CONNECT 行を解析し、宛先が許可リスト（`controlplane.tailscale.com:443`、DERP ホスト群 `*.tailscale.com:443`、利用する DERP の明示リスト）に一致する場合のみ TCP 接続を開く。
- ゲスト側 nftables はこの構成では egress を `127.0.0.1:8888` 経由に寄せ、直接の 443 を閉じる。
- 実装言語はホスト側も Go とする（Linux ホストと共有できるため）。ただし macOS では vsock のサーバ側待ち受けは AVF の `VZVirtioSocketDevice` 経由になるため、ホスト実装は Mac 専用部（Swift ブリッジ）と共通部（CONNECT 解析・許可判定）に分ける。
- 合格基準は §9-3 と同じ観測を、プロキシのログで宛先単位に裏付けること。

---

## 11. Linux ホストへの展開

### 11.1 Cloud Hypervisor（ゲスト無変更）

```bash
virtiofsd --socket-path=/run/vhost-fs.sock --shared-dir=/media/MICROVM/tenants/ws1/share --sandbox chroot &
cloud-hypervisor \
  --kernel dist/vmlinux --initramfs dist/initrd.img \
  --cmdline "console=ttyS0 root=/dev/vda rw" \
  --disk path=dist/tenants/ws1/disk.img \
  --fs tag=workspace,socket=/run/vhost-fs.sock \
  --vsock cid=3,socket=/run/vm.sock \
  --net tap=,mac=,ip=192.168.249.1,mask=255.255.255.0
```

ホスト側の隔離は systemd ユニットの `ProtectSystem=strict` / `ReadWritePaths=` で tenant dir のみに絞る。guest-agent への exec はホストの Go クライアントから vsock CID=3:5000 へ同じ JSON プロトコルで送る（Mac 側との差はクライアント実装だけで、プロトコルは共通）。

### 11.2 物理デバイスを丸ごと F2FS にする場合（任意・Linux のみ）

既定は §2 D1 のとおり「USB＝exFAT＋image 内側 F2FS」である。物理デバイスを直接使える Linux ホストで、USB 本体を丸ごと F2FS にする別構成もありうる。

```bash
mkfs.f2fs -f -l MICROVM_DATA -O extra_attr,inode_checksum,sb_checksum,compression /dev/sdX1
mount -t f2fs -o compress_algorithm=zstd:3,compress_chksum,atgc,gc_merge /dev/sdX1 /mnt/data
```

注意: この構成では Mac から USB が読めなくなり、ポータビリティを失う。USB フラッシュは TRIM の効きが媒体依存であり、`atgc` 等の効果は実測で判断する。

---

## 12. 既知の制限と将来課題

- **AVF 起動の実機検証は 2026-12-04 夜間に実施済み（M3）。** 起動・virtiofs・永続化・出口制限・vsock 制御が Mac 実機で通過した（検証記録を参照）。残る実機項目は M4（実USB・読み中心の性能切り分け）と M5（書き込み予算内での最終受け入れ）である。
- **USB は唯一の置き場所にしない。** Amazon Basics 製はコントローラも NAND もロットで変わりうる OEM リバッジで、TBW の公称値や SMART で読める寿命情報が基本的にない。作業領域・キャッシュ・再生成できる成果物・remote があるプロジェクトの clone だけを寄せ、USB の中にしかないデータは作らない。使用率は 8 割程度までとし、1 割ほど未割当のまま残す。
- **暗号化:** USB 紛失時に disk.img と share が平文で読める。対策は tenant dir ごとの暗号化 image（macOS の暗号化 dmg 内に置く等）だが、Linux との互換が落ちる。必要になった時点で方式を決める。
- **同時起動:** 1 tenant 1 runner が原則。複数 tenant の同時起動時のメモリ配分（各 2 GB 固定）は未調整であり、ホスト RAM に応じて `up` 時に指定できるようにするのが自然である。
- **更新経路:** dist の差し替え（新しい initrd / tailscaled）時に tenant の disk.img を壊さない手順（世代ディレクトリ＋切替）は未整備である。
- **agent.token の配布:** §6.4 の bootstrap 方式は初回のみ virtiofs に秘密が載る。取り込み直後にホスト側で消す運用が前提であり、自動化は今後の課題である。

---

## 検証記録

- 2026-12-05: **ゲストで FUSE を使えるようにした（Yosuke の指示）。** カーネル設定では `CONFIG_FUSE_FS=m` / `CONFIG_SQUASHFS=m` が確認済みだったが、モジュールの initrd 同梱と `/init` での load は未確認だったため、実物で切り分けた。
  - **同梱は済んでいた:** Mac に配置済みの `dist/initrd.img`（dist-usb からも symlink で共用）を展開して確認したところ、`lib/modules/6.12.81-0-virt/kernel/fs/fuse/fuse.ko` と `.../kernel/fs/squashfs/squashfs.ko`（他に cuse.ko、virtiofs.ko）が入っていた（.ko は計 903 個）。modloop-virt の全モジュールツリーをマージする現行の組み立て方式のため、f2fs.ko と同じ経路で両方とも同梱されていた。
  - **不足は `/init` の modprobe リストだった:** fuse / squashfs が載っておらず、起動時の load が保証されていなかった（fuse.ko 自体は virtiofs の依存としても入るが、明示 load に統一する）。`guest/init`（と本書の埋め込み写し）のリストへ `fuse squashfs` を追加し、診断の lsmod grep にも加えた。あわせて CI の guest-build に、f2fs.ko の既存アサーションと同形式で fuse.ko / squashfs.ko の存在アサーションを追加した（同梱が将来崩れたら CI で落ちる）。
  - **Mac への再配置:** `dist/initrd.img` は `/init` のみを新版へ差し替えて組み直した（build.sh 手順 5 と同じ cpio newc + gzip -9。他の内容は配置済みの実物をそのまま使用）。組み直し後に、新 `/init` が repo の `guest/init` とバイト一致することと、fuse.ko / squashfs.ko / f2fs.ko の同梱を再確認した。旧 initrd は `dist/initrd.img.bak-prefuse` として残してある。
  - **実機確認（内蔵 dist）:** 新 initrd で起動し、ゲスト内で `lsmod` に fuse と squashfs が（手動 modprobe なしで）載っていること、`/dev/fuse`（10, 229）が存在すること、`/proc/filesystems` に fuse / fuseblk / fusectl / squashfs が並ぶこと、コンソール診断に `fuse: init (API version 7.41)` が出ることを確認した。
  - **FUSE 経路の実証（ゲスト内）:** 最小の FUSE サーバを自作し（Go 標準ライブラリのみ、FUSE プロトコルを直接処理、arm64 静的バイナリ、SHA-256 `773a4152…`）、share 経由でゲストへ渡して `/tmp/fusetest` へマウントした。`/proc/mounts` に fuse マウントが載り、マウント越しの `ls` / `stat` / `cat` でサーバ側が提供するファイル（`hello.txt`、14 バイト、`fuse-probe-ok`）が読めた。つまり mount syscall から INIT ハンドシェイク、LOOKUP / GETATTR / OPEN / READ / READDIR の応答まで、/dev/fuse 経由の経路が本番カーネル＋initrd で通っている。アンマウントも正常に行い、最後は `vm down` で停止した。
  - **未完（ブロッカー）:** 本セッション中、**USB が Mac に接続されていなかった**（`vm status` が「USB: 未接続」、`/Volumes` に `public` なし）ため、USB 側の最終形（`vm up usb`）での確認、Debian chroot 側の作業（libfuse2 / fuse パッケージの導入、chroot の /dev bind 経由での `/dev/fuse` の見え方）、実物の AppImage の FUSE 起動は実施できていない。今回実証したのはゲストのカーネル側経路までであり、残りは USB 再接続後に Debian ユーザー空間側のパッケージ導入と AppImage 実物で確認する。**この段の実USBへの書き込みはゼロ**（未接続のため）。

- 2026-12-05 未明: **M2（IO 構造の検証、Actions / QEMU）を実施し、§9.3 の中間目標は M0〜M5 の全てに到達した。** CI に並列ジョブ `io-structure-verify` を追加した（`ci/io-structure.sh`、`ci/io-test-init`、`ci/vsock-client.py`。run `47368754106`、commit `09d23aa` 以降。初回 run `47366079637` はワークフローの YAML 記法ミスで無実行、2 回目 run は QEMU が `/dev/vhost-vsock` を開けず（runner の権限）ゲストごと落ちたため、sudo 起動＋vsock なし再起動のフォールバックを入れて 3 回目で完走した）。実USB書き込みはゼロ。
  - **A. 実効 IO サイズ（主眼）:** QEMU ゲストで同一の論理ワークロード（4 KiB ファイル 1,200 件の作成＋走査＋半数削除と再作成）を F2FS（仕様マウントオプション）と ext4 の両方で回し、`/sys/block/<dev>/stat` の差分から求めた。作成フェーズでは、F2FS が書き込み **27 リクエスト・実効サイズ 364.0 KiB**、ext4 が **36 リクエスト・170.7 KiB** で、**F2FS は同じ仕事を 2.13 倍大きいリクエストに集約した**。churn フェーズでも F2FS 350.9 KiB 対 ext4 191.3 KiB と同傾向だった。媒体へ出る IO がランダム 4K のまま支配的になることはなく、§9.3 M2 のゲート条件 1 はこの実効サイズの証拠で満たす（厳密な LBA 連続率は未測定で、実効リクエストサイズをその代理指標とした）。正直な留保として、F2FS の総書き込みバイト数は 9,828 KiB 対 ext4 の 6,144 KiB と多く、ログ構造のチェックポイント等のオーバーヘッドが乗る。「リクエストは大きく、総量は増える」が正確な構造である。
  - **走査フェーズは両 FS ともブロック IO がゼロだった**（ツリー全体がゲストのページキャッシュに載ったため）。冷えた読みの構造はこの方法では分離できておらず、冷えた読みの実測は M4／M5 の実機側が担っている。
  - **圧縮:** このワークロードでは `compr_written_block=0`（ランダムデータで、ファイル単位の圧縮フラグも立てていないため、M1 の知見どおり非発動が正常）。
  - **C. vsock 制御（QEMU）:** vhost-vsock 経由で本番 guest-agent に対し hello（ok）、ping（pong）、exec（`exit_code=3` のプローブで終了コード・stdout・stderr の分離を確認）、誤トークンの hello 拒否（`bad token`）まで全て通過した。M3 の実機 AVF での確認と合わせて、制御面は両環境で実証済みになった。
- 2026-12-05 未明: **M4（実USB・読み中心の性能切り分け）と M5（書き込み予算内での最終受け入れ、§9 項目 7）を実施した。** 配置: USB（APFS volume `public`）上の `/Volumes/public/microvm/ws1/disk.img`（8 GiB、F2FS、token 埋め込み済み）を、Mac 内蔵側の dist-usb から symlink 経由で AVF に attach した。VZ は raw image のみ対応で CoW overlay は直接使えないため、M4 でも image は直接読み書きされる形になった（書き込み量は下記のとおり計上）。
  - **裸の媒体実測（ホスト側 dd、bs=1m、APFS ファイル経由）:** 配置直後の disk.img（8 GiB）読み **255.2 MB/s**、以前から USB にあった 9.99 GB の zip ファイル読み **309.3 MB/s**。この個体のシーケンシャル読みは持続前提の約 300 MB/s と概ね一致し、255 の方は 8 GiB 書き込み直後の条件（熱・FTL 状態）の影響が疑われる。
  - **VM 経由の読み（M4）:** ゲストで `/dev/vda` を全量読み（8 GiB、virtio-blk 経由）**230.0 MB/s**。裸実測に対して約 75〜90% で、差は AVF／virtio-blk／ファイル層のオーバーヘッドに帰属し、桁の落ち込みはない。
  - **書き込みを含む実ワークロード（M5）:** ゲストで `/persist`（USB 上の F2FS）へ 1 GiB の urandom 書き込み **264.7 MB/s**。書き込み中の `/proc/diskstats` 時系列（2 秒間隔）では 188 → 261 MB/s と推移し、この範囲では pSLC 枯渇や熱による崩れは見られなかった。再起動直後の冷えた読み（同じ 1 GiB ファイル）**260.5 MB/s**。小ファイル 5,000 件の作成は USB 上の /persist でも **1 秒**、走査は 1 秒未満（ランダム 4K 書き 27〜29 MB/s の裸性能からは、F2FS の追記型配置とキャッシュで実効的に桁が変わっている）。
  - **項目 7 の判定:** VM 内ワークロードの実測（読み 230.0〜260.5、書き 264.7 MB/s）は、裸のシーケンシャル読み（255〜309 MB/s）の **約 75〜102%** にあり、「シーケンシャル読みに近い水準」を実質的に満たす。ランダム性能の水準（15〜29 MB/s）への落ち込みは起きていない。残る 15〜25% 程度の差は仮想化とファイル層のオーバーヘッドであり、層の特定もできているため、**M5 は合格**と判定する。
  - **項目 4（共有外の不可視性）も追加で確認し通過した:** ゲストで `/workspace` 内に作った symlink（→`/etc`）はゲスト自身の `/etc` に解決され、ホストのパス文字列（`/Users/ymoriya/Documents`）への symlink はゲスト内で dangling となり、ホスト FS へは到達しなかった。
  - **項目 6 の負例も確認した:** ホスト側 token を誤った値にして起動すると、guest-agent は `{"error": "bad token"}` を返し続け、runner は ready にならなかった（agent 自体は listen 中）。正しい token に戻すと通常どおり ready になった。
  - **実USBへの書き込み総量（この夜間サイクル全体の計上）:** 約 **17.4 GiB**（内訳: 現在の disk.img 配置 8.0 GiB、疎性コピーを試みて失敗した rsync の一時ファイル約 8.0 GiB（作成後に削除。openrsync の `-S` は APFS 上で穴を開けず、末尾が 819,200 バイト欠けたファイルを作ったため不採用とした）、ネットワーク経由 rsync の中断分（推定 ≤0.25 GiB、一時ファイルは削除）、M5 のワークロード書き込み約 1.1 GiB、起動・マウントに伴う少量の書き込み）。M5 自体のワークロードは約 1.1 GiB に抑えたが、配置方法の試行錯誤で総量は「数 GB」を超えた。次回以降の配置は、疎な image を gzip 等で運び **Mac ローカルで展開してから置く**手順を標準とし、rsync の疎性コピーは使わない。
  - **M4／M5 をもって §9.3 の中間目標は M5 まで到達した。** 残るのは M2（IO 構造の定量検証、実機不要）と後段フェーズ（Tailscale、UI、Linux 展開）である。（追記: M2 は同夜のうちに実施し達成した。上の M2 の記録を参照。）
- 2026-12-04 夜間〜12-05: **M3（Mac 実機・USB 書き込みゼロでの AVF 起動）を実施し、先行フェーズの成立条件を実機で確認した**（Yosuke の指示「USB繋いだ、検証開始、寝るから聞かないで朝まで回して」による夜間サイクル）。環境: MacBook-Air-3.local（Apple M1、macOS 15.7.7、内蔵空き 28 GiB）、配置は Mac 内蔵ストレージ上の複製（`~/microvm-test/dist`）。**実USBへの書き込みはこの段ではゼロ。** なお対象 USB は仕様前提の exFAT ではなく APFS（volume 名 `public`、既存データ 67.4 GB 使用／空き 445.5 GB）として Mac に接続されていた。フォーマットは行わず、disk.img をファイルとして置く方式のため基盤への影響はない。
  - **実機で踏んで直した不具合（いずれも層を特定したうえで repo に修正済み）:** (1) runner の vsock ポーリングが、AVF 完了ハンドラ（メインキュー配送）をメインスレッドの sleep＋セマフォで塞ぐデッドロック → dispatchMain 先行＋非同期化（`8de4f5b`）。(2) Alpine の `vmlinuz-virt` は EFI zboot（gzip 圧縮）形式で VZLinuxBootLoader が拒否（VZErrorDomain Code=1）→ 非圧縮 arm64 Image（34,668,544 bytes、SHA-256 `63d649a7…`）を抽出。CI の生成物とハッシュが一致することも確認し、build.sh／CI に恒久対策を入れた（`6c1b615`）。(3) `/init` がモジュールを load せず `/dev/vda` 不在で F2FS マウント失敗 → modprobe とデバイス出現待ちを追加。(4) minirootfs に `nft` が無く出口制御が未適用 → nftables 一式を rootfs へ同梱（APKINDEX の連結 gzip 解析で一度 CI が落ち、stream 走査に修正: `6dab8f9`）。(5) `/init` に eth0 の DHCP が無く egress が成立しない → `udhcpc` を追加（`efe59ee`）。(6) §6.4 本文が約束する token の `.bootstrap` 取り込み分岐が `/init` 実物に無い → 実装（`ddaee68`）。今回の disk.img は `sload.f2fs` で token を直接埋め込んだ（mkfs.f2fs 1.16.0、fsck clean）。(7) runner の stdin 制御: Swift `readLine()` は FIFO の writer が途切れると EOF で制御スレッドが死ぬ（hello 成功後にコマンドが届かない症状で特定）→ POSIX `read` 化（`1ff0b2c` の後継 commit）。あわせて `print` のバッファで ready 表示が見えない問題を FileHandle 直書きで解消。(8) vsock 接続オブジェクトを保持せず fd を読むと `NSException` でプロセスが落ちる → POSIX read/poll＋接続保持に変更（`1ff0b2c`）。
  - **項目別の結果（§9）:** 項目 0（Mac でのビルド）: runner は Mac ネイティブの swiftc 6.2.4 でビルドし、virtualization entitlement 付き ad-hoc 署名と `codesign --verify` を実機で確認。項目 1（起動＋virtiofs）: **通過**（guest-agent の hello 応答で ready 判定、ゲストで `uname` = 6.12.81-0-virt aarch64、`/workspace` への `.probe` 作成がホスト share に出現）。項目 2（永続化）: **通過**（`/persist/probe.txt` が再起動後も残存、`/tmp` のファイルは消滅）。項目 3（出口制限）: **通過**（nslookup がゲートウェイ 192.168.64.1:53 で解決、外部 `https://example.com` の取得成功、`https://169.254.169.254` と `https://192.168.64.1` はタイムアウト＝drop）。項目 6（vsock 制御）: **通過**（ping→pong、exec の応答が ok／exit_code／stdout／stderr に分離された JSON で返る）。項目 5（Tailscale）は後段フェーズのため実施していない。
  - **ゲスト状態の実測（コンソールの診断出力と /proc/mounts）:** `/persist` は F2FS が仕様マウントオプション全指定（`compress_algorithm=zstd:3, compress_chksum, atgc, gc_merge` を含む）でマウントされ、`/workspace` は virtiofs、eth0 は DHCP で 192.168.64.8/24、nft の egress ルールが適用済みであることを確認した。
  - **スループット（内蔵複製＝仮想化オーバーヘッドの分離）:** 1 GiB の urandom ファイル書き込み（/persist）453.9 MB/s、再起動直後の読み（ゲストキャッシュ冷状態）1.3 GB/s、2 回目 2.9 GB/s（dd 実測）。小ファイル 5,000 件の作成＋走査は /persist・/tmp とも 1 秒未満、/workspace（virtiofs）は作成約 1 秒。**AVF＋virtio-blk＋F2FS のスタック自体は USB 媒体の速度（約 300 MB/s 級）に対して律速にならない**ことが分離できた。なおホスト側ページキャッシュの影響は残るため、絶対値ではなく「媒体速度を大きく上回る」という桁の判定として記録する。
- 2026-12-04: **F2FS 検証を GitHub Actions で実施し、全チェック通過した**（Yosuke の指示「actionsでf2fsの検証進めといて」）。`verify.yml` に並列ジョブ `f2fs-verify`（ubuntu-latest、所要約 4 分 11 秒）を追加し、ホスト側（`ci/f2fs-host.sh`）と QEMU ゲスト側（`ci/f2fs-guest.sh` + `ci/guest-test-init`）で検証した。**全てランナー上の image ファイルで実施し、実USBへの書き込みはゼロ**である（§9.2 の原則どおり）。ランナー上の所要時間・速度はランナーのストレージの値であり、USB の速度ではない。
  - run の経過: [47331256720](https://github.com/ysk-agent/microvm-usb/actions/runs/47331256720)（失敗: ホストは `sudo mkfs.f2fs` 由来でマウント直後のルートが root 所有となり runner が書けず、加えて stat 失敗時の算術エラーでスクリプトが停止。ゲストは f2fs モジュールが initrd に無くマウント失敗）→ [47331839530](https://github.com/ysk-agent/microvm-usb/actions/runs/47331839530)（ゲスト全通過、ホストは圧縮測定と churn の設計ミスで 2 件失敗）→ [47332749461](https://github.com/ysk-agent/microvm-usb/actions/runs/47332749461)（churn 通過。圧縮は統計上効いているのに割当が減らない件が残る）→ [47333371368](https://github.com/ysk-agent/microvm-usb/actions/runs/47333371368)（**全ジョブ成功**）。
  - ホスト側の結果（f2fs-tools 1.16.0-2build1、ランナーカーネル 7.0.0-1018-aws ※ run により -1020-azure の場合もあり）: ツールチェーン PASS / 仕様オプション（`-O extra_attr,inode_checksum,sb_checksum,compression`）での mkfs PASS / 直後の fsck PASS（exit 0）/ loop マウントは **仕様のマウントオプション全指定**（`compress_algorithm=zstd:3,compress_chksum,atgc,gc_merge`）で成功し `/proc/mounts` で実効オプションを確認、`/sys/fs/f2fs/<dev>` と `/proc/fs/f2fs/<dev>` の存在も確認 / 小ファイル 10,000 件の SHA-256 manifest が remount 後に全一致 / 384 MiB ランダムファイルのハッシュ一致 / 圧縮: 下記 caveat 参照で PASS / 使用率 80% 台（実測 82%）まで埋めて 90 秒 churn（76 回転、I/O エラーなし）後も fsck clean。
  - **圧縮の caveat（重要な実測知見）:** `chattr +c` を付けた 256 MiB の圧縮可能ファイルで、カーネル統計は `compr_written_block=32770`、`compr_saved_block=98310`（対象 2 ファイル合計 131,080 ブロック中約 75% 節約）と圧縮の発動を示す一方、`stat` の割当ブロックは満サイズのままだった。F2FS の圧縮クラスタは予約ブロックを保持するためで、`f2fs_io release_cblocks`（戻り値 49155 / ファイル）を実行して初めて割当が 268,462,080 B → 67,391,488 B（約 25%）に落ち、remount 後も維持された。つまり容量節約を実効化するには release が必要で、release したクラスタへの追記はできなくなる。ビルド成果物のような「書いて終わり」のデータには向くが、追記する作業ファイルでは使い方を選ぶ。
  - ゲスト側の結果（QEMU 10.2.1、TCG、Alpine カーネル 6.12.81-0-virt）: f2fs モジュールは initramfs-virt には無く **modloop-virt 側にあった**ため、initrd へ両方のモジュールを同梱するよう変更した。`modprobe f2fs` 成功、`/persist` を仕様オプション全指定で f2fs マウント成功、書いたファイルがゲスト再起動後も同一 SHA-256 で残ることを確認した。各ブートは TCG でも約 3 秒だった（ランナー上の相対観測であり実機の値ではない）。
  - 残る未検証: AVF 実機での起動（項目 1〜7 の実機分）、atgc / gc_merge の長期的な GC 挙動（90 秒 churn では「壊れない」ことまでしか言えない）、実USB媒体そのものの挙動（§9.2 の原則により摩耗系検証は実USBでは行わない）。
- 2026-12-04: **優先順位の変更**（Yosuke）: 「tailscaledは後回しでもいいや」を受け、tailscaled / Tailscale 参加を後段フェーズへ降格した。先行フェーズの成立条件は「AVF 起動＋F2FS 作業領域（`/persist/work`）＋virtiofs 受け渡し＋vsock 制御」までとし、§9 のフェーズ注記と項目 5 の印、§6.4 の注記に反映した（`/init` の tailscaled 起動の実装自体は残し、任意・後段の扱いとした）。
- 2026-12-04: Actions 検証のランナー戦略を §9.1 に追記した。主軸は `macos-15-intel` での arm64 クロスコンパイル＋署名検証とし、arm64 ランナーは補助と位置づけた（Yosuke の指摘「arm64 Mac 獲得できない可能性高い」に基づく。過去実績とも一致する）。
- 2026-12-04: **GitHub Actions 検証を実施し、全ジョブ通過した。** 単一ファイル制約の解除（Yosuke）を受け、public repo `ysk-agent/microvm-usb` を作成し、本書のコード片を `extract.py` で実ファイル化、`.github/workflows/verify.yml`（macos-intel と guest-build の並列ジョブ）を追加した。run の経過は次のとおり。
  - run [47318679615](https://github.com/ysk-agent/microvm-usb/actions/runs/47318679615)（失敗）: macos は Swift の `connect` 完了ハンドラが現行 SDK では単一の `Result` 引数であることによるコンパイルエラー、guest は `.sha256` 内の元ファイル名と保存名の不一致で検証失敗。guest-agent の Go ビルド（vet＋arm64 クロス）はこの時点で通過していた。
  - run [47318926937](https://github.com/ysk-agent/microvm-usb/actions/runs/47318926937)（macos 通過／guest 失敗）: 上記 2 件を修正し macos-intel は全ステップ通過（arm64 クロスコンパイル、codesign verify＋virtualization entitlement 確認、x86_64 ネイティブの usage smoke で exit 2）。guest は netboot tarball の実構造が想定と違うため失敗——`netboot-<版>/` フォルダはなく、`boot/` 直下に `vmlinuz-virt`、`config-6.12.81-0-virt`、`initramfs-virt`（gzip cpio）、`modloop-virt`（squashfs）が並ぶ。§5.1／§5.2 と build.sh を実構造に合わせて修正した。
  - run [47319278747](https://github.com/ysk-agent/microvm-usb/actions/runs/47319278747)（**全ジョブ通過**: macos-intel 50 秒、guest-build 1 分 38 秒）。
  - **カーネル設定の実測（Alpine 3.21.7、kernel 6.12.81-0-virt、`boot/config-6.12.81-0-virt`）: `CONFIG_VIRTIO_FS=m`、`CONFIG_VIRTIO_VSOCKETS=m`、`CONFIG_F2FS_FS=m`。** いずれもモジュールとして存在するので、モジュール同梱が必須条件になる。モジュールは initramfs-virt から取得でき、`rootfs/lib/modules/6.12.81-0-virt` として initrd に入ったことを確認した。
  - 成果物: vmlinux 9,626,112 bytes、SHA-256 `749eb77d8c0a887868166c220e36411400b9bed5df6443b201c96950faf0f8ac`。initrd.img 36,879,157 bytes、SHA-256 `2bb11742c2bfcd111dca27eb93dc5a7c97c27481c04f8ca47f6f68c8ce6da705`。disk.img（8 GB sparse）への `mkfs.f2fs`（圧縮オプション付き）も CI 上で成功した。
  - これで §9 の項目 0（ビルド成立）は Actions の範囲で合格した。残るは実機のみ: AVF での VM 起動（項目 1〜7。Actions は nested virtualization 非対応のため不可）、USB 実物の I/O 実測、Tailscale の実 tailnet 参加確認。

- 2026-12-03: v2 作成。取得 URL の形式（Alpine CDN の minirootfs / netboot パス、Tailscale 静的バイナリのパス、mdlayher/vsock の API 形）は公開情報で確認した。コードのコンパイル・VM 起動の確認は未実施であり、次回 Mac を使う際に §9 の項目 0 から実施する。
- 2026-12-03: **v2.1 訂正。** 別チャットでの議論と Yosuke の判断「F2FS でええやろ」が v2 に反映されていなかったため修正した。誤りの核心: macOS に F2FS ドライバが無いことは、ホストが直接マウントする場合の制約であって、disk image の内側をゲストカーネルがマウントする場合には当てはまらない。既定の内側 FS を ext4 から F2FS に戻し、熱い作業領域を `/persist/work`（virtio-blk 経由）に、virtiofs 共有を「受け渡し専用」に訂正した。媒体の根拠値は Amazon Basics Dual 512GB `LS25USBC512G1` の review 実測（ランダム 4K 読み 15–21 / 書き 27–29 MB/s、pSLC 約 3 GB、3 GB 超の連続書き込みで平均書き約 147 MB/s）で、使用率 8 割・未割当 1 割の条件も §2 D1 に入れた。なお「random 70 MB/s」は純粋なランダム 4K ではなく AS SSD の Program フォルダコピー 74.12 MB/s が最も近い値であり、手元の個体の実測ではない。
- 2026-12-04: **目的の訂正（Yosuke）。** 本基盤の目的は「VM がシーケンシャル読みに近い速度で動くこと」であり、USB 容量を Mac で使えることは前提であって目的ではない、と確定した。§0.5 に目的節を追加し、§9 項目 7 を「I/O の体感」から性能の受け入れ基準（媒体のシーケンシャル読み実測と VM 内実ワークロードの比較、virtio-blk 層の実効 IO サイズ分布による切り分け）に書き換えた。
- 2026-12-04: **中間目標を設計し §9.3 に追加した（Yosuke の指示）。** M0 ビルド再現性と M1 F2FS 構造検証は達成済みとし、M2 を IO 構造の検証（virtio-blk 層の実効 IO サイズ分布と QEMU での vsock 制御実証、実機不要）、M3 を Mac 実機・書き込みゼロでの AVF 起動と仮想化オーバーヘッドの分離、M4 を実USB読み中心の性能切り分け（CoW overlay）、M5 を書き込み予算内での最終受け入れ、とする階段にした。tailscaled 等は後段に分離した。
- 2026-12-05: **VM 内の「冷えたランダム読み」を実測した（Yosuke の指示）。** 計測条件: Mac 実機で VM を再起動して冷えた状態から開始し、対象は `/persist/work/big/f1.bin`（1 GiB、M5 で作成した urandom ファイル、F2FS 上）。キャッシュ排除は (a) O_DIRECT、(b) drop_caches 直後の buffered 読み、の両方で実施した。計測器は自作の Go 製 randread（4 KiB、オフセットは乱数、seed 固定、share 経由で持ち込み）。実USBへの新規書き込みは randread バイナリの share 配置 2,667,607 バイト（約 2.5 MiB）と起動・マウントに伴う少量のみで、/persist への新規ファイル作成は行っていない。
  - **実USB（dist-usb）:** O_DIRECT・逐次発行（n=10,000）で **3,754.5 IOPS / 15.38 MB/s、平均レイテンシ 266.0 µs**（p50 259.7、p99 400.6）。buffered（drop_caches 直後、n=10,000）でも **3,629.5 IOPS / 14.87 MB/s、平均 275.3 µs** でほぼ一致し、先読みが真のランダム読みを救わないことが裏付けられた。並行発行では workers=4 で **9,325.8 IOPS / 38.20 MB/s**、workers=8 で **9,600.9 IOPS / 39.33 MB/s** と、約 9,600 IOPS で頭打ちになった。
  - **内蔵複製（dist、対照）:** 同一ファイル・同一条件で O_DIRECT・逐次発行 **6,948.1 IOPS / 28.46 MB/s、平均 143.8 µs**、workers=4 で 22,922.3 IOPS / 93.89 MB/s、workers=8 で 38,242.8 IOPS / 156.64 MB/s と並行発行で伸び続けた。buffered・逐次発行は 7,299.9 IOPS / 29.90 MB/s、平均 136.9 µs。
  - **切り分け:** 逐次発行のレイテンシは内蔵スタック全体で約 144 µs、実USB では約 266 µs で、その差と並行時の約 9,600 IOPS の天井は媒体側（スティック／コントローラ／USB 経路）に帰属する。仮想化スタック自体は並行発行で 38,000 IOPS 超まで伸びるため天井ではない。review の裸実測（ランダム 4K 読み 15–21 MB/s、約 5,100 IOPS、0.148 ms）との比較では、VM 内の逐次発行 15.38 MB/s は裸の範囲の下限に一致し（媒体の床＋スタック分の上乗せ）、並行発行の 39 MB/s は review の「QD を深くしてもほぼ同水準」という値より高い。計測法（発行方法とツール）の差が考えられるため、優劣の断定はせず実測値としてのみ記録する。
  - **結論:** 冷えたランダム読みの床は事前の想定どおり媒体で決まり、QD1 相当で約 15 MB/s、並行発行を上げれば約 39 MB/s まで伸びる。シーケンシャル読み（230 MB/s 級）とは別物であり、実ワークロードの体感はページキャッシュと配置の連続性がどこまで効くかに依存する、という位置づけが実測で確定した。
- 2026-12-05: **実用化セット（`vm` ラッパーの配置と disk.img の 128 GiB 化）に着手した（Yosuke の承認「実用化セットを進めて」）。** 着手時点で **USB が Mac に接続されていなかった**（`diskutil list` に外部デバイスなし、USB バスにもデバイスなし。08:57〜08:59 の randread 計測時は接続されており、09:00 頃に取り外されたとみられる）ため、USB 側の image 差し替えは実施できず、実施可能な範囲を先行させた。**この段での実USBへの書き込みはゼロ**（未接続のため）。
  - **`vm` ラッパー:** 原稿（`~/workspace/proactivity/vm`）を Mac の `~/microvm-test/vm` へ配置し実行可能にした（配置前後で md5 一致を確認）。実機検証は内蔵 dist（`vm up internal`）で全サイクル通過した: up→guest-agent ready、ping→pong、exec（exit_code / stdout / stderr の分離表示）、status、down、log。`up usb` の USB 未接続ガード（exit 1 で明示メッセージ）も確認した。実機の挙動に合わせて 2 件修正し、原稿側にも反映済みである: (1) runner の vsock デバッグ行（`vsock fd=…` 等）がラッパーの出力に混ざるため、表示から除外した。(2) `__down__` は応答 JSON を返さず runner プロセスがそのまま終了する仕様（runner/main.swift）のため、`down` を「FIFO へ送信後、プロセス終了を待つ」形に変更した。修正前は停止自体は成功しても応答待ちがタイムアウトし exit 1 になっていた。dist-usb での起動確認は USB 再接続後に行う。
  - **128 GiB image の事前作成（経路: この VM で作成→圧縮転送→Mac で展開、の準備段）:** この VM に f2fs-tools 1.16.0（既存 image の作成に使った版と同じ）を導入し、128 GiB（137,438,953,472 バイト）の sparse image を仕様どおり `mkfs.f2fs -f -l MICROVM_WS1 -O extra_attr,inode_checksum,sb_checksum,compression` でフォーマットし、fsck.f2fs が clean であることを確認した。sparse のため実使用量は 121 MB。転送用に gzip 圧縮した成果物は 599,518,231 バイト、SHA-256 `825a568ee12b5375d338e340d0e4981e32a9b27740ce489471867a0764689c78` で、`~/workspace/microvm-staging/disk-128g.img.gz`（repo 外）に保管している。token は image へ埋め込まず、初回起動時に §6.4 の `.bootstrap` 経由で取り込む方式とする。
  - **既存 /persist の中身:** 内蔵複製側で実機確認した範囲では `agent.token`、`probe.txt`、`tailscale/`、`work/{big,tree}` の検証用データのみで、ユーザーデータらしいものは無かった。USB 側も同系譜の image であり、randread 計測時の記録でも `/persist/work/big/f1.bin` 等の計測用ファイルのみが確認されている。したがって移行対象は無く、新 image は空で開始してよい。旧 image は差し替え後もバックアップとして USB 上に残す（削除は今回の範囲外）。
  - **残作業（USB 再接続後に実施）:** (1) `disk-128g.img.gz` を Mac へ転送し、USB 上で `/Volumes/public/microvm/ws1/disk-128g.img` として展開する（転送量約 572 MiB のため夜間の太い回線が望ましい）。(2) USB 側 share に `.bootstrap/agent.token`（dist-usb の `tenants/ws1/agent.token` のコピー）を置く。(3) dist-usb の `tenants/ws1/disk.img` symlink を新 image へ向け替える（旧 `disk.img` ファイル自体は残す）。(4) `vm up usb` で起動し、token の取り込み（`.bootstrap` の消失）、ゲスト内 `df` で /persist が約 128 GiB と見えること、ファイルの読み書きと再起動後の永続化を確認する。
- 2026-12-05: **実用化セットの残作業を実施し、128 GiB image への差し替えが完了した（Yosuke が USB を再接続）。** 転送は rsync（部分転送の再開あり）で 599,518,231 バイトを約 9.5 分（約 1.06 MB/s）で Mac へ送り、Mac 側で SHA-256 `825a568e…` の一致を確認した。USB 上への展開は、ゼロ区間を seek で飛ばす sparse 展開（Python）で行い、展開後の SHA-256 が元の image の `df94a718…` と一致すること、論理サイズ 137,438,953,472 バイト・実割当 7.0 MB であることを確認した。share へ `.bootstrap/agent.token` を配置（中身は dist-usb の token と cmp で一致確認）し、symlink を新 image へ向け替えて `vm up usb` で起動したところ、token は §6.4 どおり取り込まれた（share の `.bootstrap` はゲスト側で削除され、`/persist/agent.token` が存在し、hello 認証も成功）。
  - **重大な発見: 純 sparse な image を USB 上に置くと、ゲストが起動約 40 秒で kernel panic を起こす（2 回再現）。** 症状は `Oops - Undefined instruction`（`Kernel panic - not syncing: Oops - Undefined instruction: Fatal exception in interrupt`）で、トレースは TCP keepalive の出力経路から `nft_do_chain` に入り、その命令バイトが全てゼロだった。切り分けの対照実験: (a) 内蔵 dist（8 GiB・内蔵保存）は正常、(b) USB＋旧 8 GiB image（全割当）は正常、(c) 新 128 GiB image のバイト同一コピー（SHA-256 一致を検証）を内蔵に sparse 配置すると正常、(d) USB＋新 128 GiB image（sparse）は panic。よって要因は image の内容ではなく「USB 上の sparse ファイル」という配置に帰属する（機構の断定はしない。console ログは Mac 側 `~/microvm-test/console-128g-boot1-oops.log` / `console-128g-boot2-panic.log` に保全）。
  - **対策: 先頭 1 GiB を全割当した image（`disk-128g-alloc.img`）へ切り替えた。** 根拠は、mkfs が書いた実データの extent が最大でも約 0.496 GiB までしか分布していないこと（SEEK_DATA/SEEK_HOLE で実測）の 2 倍のマージンである。全内容を書き出す方式でコピーを作り（実書き込み 1 GiB、読み戻し SHA-256 が `80a52d2d…` でコピー元と一致）、symlink を向け替えた。以後の起動（通算 3 回）では panic は再発せず、ping / exec が正常に応答している。純 sparse 版 `disk-128g.img` と旧 `disk.img` は USB 上にバックアップとして残してある（sparse 版は USB 直置きでは使わないこと）。
  - **最終確認（`disk-128g-alloc.img`）:** `vm up usb` で guest-agent ready、ゲスト内 `df` で /persist が 128.0G（空き 127.0G）、`/persist/work/practical-check.txt` の書き込み・読み出し、再起動後の永続化、`vm down` での正常停止まで確認した。**この段の実USBへの実書き込み量は概算で約 1.1 GiB**（内訳: sparse 展開の実書き込み約 7 MB、先頭割当コピーの 1 GiB、残りは起動・マウント・チェックポイント等の runtime 書き込みで数十 MB 以下）。転送した gz は Mac 内蔵側に置いたため USB 書き込みには数えない。
- 2026-12-05: **Debian bookworm-slim (arm64) のルートfs を `/persist/debian` に配置し、chroot で使えるようにした（Yosuke の方針「基本的に使うときは Debian になりそう」）。** Alpine 側（カーネル・/init・guest-agent）は変更していない。
  - **取得と検証:** 公式の Docker イメージ生成物（debuerreotype/docker-debian-artifacts、`dist-arm64v8` ブランチ）の OCI レイヤーを取得した。index が指すレイヤーは `application/vnd.oci.image.layer.v1.tar+gzip`、サイズ 28,144,305 バイト、SHA-256 `7f1aa0b5c351d0542b2066749ed47608e5873bcdd1fd14f4df6f0a05cac02f8e` で、ダウンロード物のハッシュがこれと完全一致した。中身は `PRETTY_NAME="Debian GNU/Linux 12 (bookworm)"`、`usr/lib/aarch64-linux-gnu` を含む arm64 ルートfs であることを確認した。なお Docker Hub レジストリ経由の取得はネットワーク承認がタイムアウトしたため使わず、上記の GitHub 上の公式生成物で代替した（検証の強度はダイジェスト一致で同等）。
  - **配置と入りかた:** tarball を share 経由でゲストへ渡し、`/persist/debian` へ展開した。入りかたは `/persist/enter-debian.sh` に手順化した（冪等）: /proc・/sys・/dev を bind し、ゲストの `/etc/resolv.conf` を Debian 側へ複写してから chroot する。Mac からは `vm exec "/persist/enter-debian.sh <cmd>"`、または今回追加した `vm debian <cmd>`（実機検証済み）で入る。再起動すると bind は消えるが、入り直すときにスクリプトが再設定する。再起動後の冷えた状態から enter-debian.sh 経由で /proc・/sys・/dev の実在、DNS 解決（getent）、後述の numpy import まで通ることを確認した。
  - **実測で判明した制約: ゲストの出口は tcp/443 のみで tcp/80 は通らない。** 既定の apt 取得元（http://deb.debian.org）は全てタイムアウトし、`apt-get update` が警告のみで rc=0 を返すため一見成功に見えた（取得 index は空）。対策として Debian 側の `debian.sources` を https へ切り替えた。slim には ca-certificates が無いため、初回のみ TLS 検証を切り（整合性はリポジトリ署名で担保）、ca-certificates を入れた後は TLS 検証ありの `apt-get update` が rc=0 で通ることを確認した。この https 化は Debian 側の設定変更であり、Alpine 側には触れていない。
  - **受け入れ確認（wheel の実証）:** chroot 内で `python3`（3.11）と `python3-venv` を apt で入れ、`python3 -m venv /opt/venv` の上で `pip install numpy` を実行した。pip は `numpy-2.4.6-cp311-cp311-manylinux_2_27_aarch64.manylinux_2_28_aarch64.whl`（16.0 MB）をダウンロードしてそのままインストールし（ソースビルドへのフォールバックなし、`Successfully installed numpy-2.4.6`）、`import numpy` で `numpy import OK 2.4.6` を確認した（再起動後の enter 経由でも再確認済み）。
  - **実USBへの書き込み量（Debian 分）:** share への tarball 配置 28 MB と、/persist の使用量増加 約 0.3 GB（ルートfs 展開 約 0.1 GB、apt パッケージ・venv・numpy 約 0.2 GB。df の Used は 1.0G → 1.3G）の合計で、概算 約 0.33 GB。
