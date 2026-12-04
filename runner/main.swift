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
    boot.commandLine = "console=hvc0 root=/dev/vda rw quiet"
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

// vsock exec クライアント: hello → exec の 2 往復を 1 回の実行とする
func vsockSend(_ vm: VZVirtualMachine, _ obj: [String: Any]) throws -> [String: Any] {
    guard let dev = vm.socketDevices.first as? VZVirtioSocketDevice else { throw NSError(domain: "runner", code: 1) }
    let sem = DispatchSemaphore(value: 0); var conn: VZVirtioSocketConnection?; var connErr: Error?
    dev.connect(toPort: 5000) { result in
        switch result {
        case .success(let c): conn = c
        case .failure(let e): connErr = e
        }
        sem.signal()
    }
    sem.wait(); if let e = connErr { throw e }
    guard let c = conn else { throw NSError(domain: "runner", code: 2) }
    let data = try JSONSerialization.data(withJSONObject: obj)
    // VZVirtioSocketConnection はファイルディスクリプタ経由で読み書きする
    let fh = FileHandle(fileDescriptor: c.fileDescriptor, closeOnDealloc: false)
    fh.write(data)
    var resp = Data(); let deadline = Date().addingTimeInterval(320)
    while Date() < deadline {
        let chunk = fh.availableData
        if chunk.isEmpty { break }
        resp.append(chunk)
        if (try? JSONSerialization.jsonObject(with: resp)) != nil { break }
    }
    return (try? JSONSerialization.jsonObject(with: resp)) as? [String: Any] ?? [:]
}

let runner = Runner()
switch cmd {
case "up":
    let vm = VZVirtualMachine(configuration: try makeConfig())
    runner.vm = vm; vm.delegate = runner
    vm.start { r in if case .failure(let e) = r { fputs("start failed: \(e)\n", stderr); exit(1) } }
    // 起動完了は ping で判定する（固定 sleep は使わない）
    let token = (try? String(contentsOf: tenantDir.appendingPathComponent("agent.token")))?
        .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    var ready = false
    for _ in 0..<120 {
        Thread.sleep(forTimeInterval: 1)
        if let r = try? vsockSend(vm, ["type": "hello", "token": token]), (r["ok"] as? Bool) == true {
            print("guest-agent ready"); ready = true; break
        }
    }
    if !ready { fputs("guest-agent did not become ready\n", stderr); exit(1) }
    // stdin ドライバ: exec は AVF の制約で up と同一プロセス内でしか行えないため、
    // up の標準入力を制御面とする。1 行 = 1 コマンドとして vsock exec へ送り、
    // 応答 JSON を 1 行で標準出力へ返す。特殊行: __ping__ / __down__。
    // stdin が EOF になっても VM は dispatchMain で保持し続ける。
    Thread.detachNewThread {
        while let line = readLine() {
            let cmdline = line.trimmingCharacters(in: .whitespaces)
            if cmdline.isEmpty { continue }
            if cmdline == "__down__" {
                vm.stop { _ in exit(0) }
                Thread.sleep(forTimeInterval: 3); exit(0)
            }
            let req: [String: Any] = cmdline == "__ping__"
                ? ["type": "ping"]
                : ["type": "exec", "cmd": cmdline, "timeout_sec": 300]
            do {
                let r = try vsockSend(vm, req)
                let out = try JSONSerialization.data(withJSONObject: r)
                FileHandle.standardOutput.write(out)
                FileHandle.standardOutput.write("\n".data(using: .utf8)!)
            } catch {
                fputs("exec error: \(error)\n", stderr)
            }
        }
    }
    dispatchMain()
case "exec":
    fputs("exec は up 中の別プロセスではなく、up と同一プロセス内で使うのが AVF の制約です。次節の運用注記を参照してください。\n", stderr); exit(2)
default:
    fputs("unknown command: \(cmd)\n", stderr); exit(2)
}
