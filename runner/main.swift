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
