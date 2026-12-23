import Darwin
import Foundation

struct ProcInfo {
    let pid: pid_t
    let parentPID: pid_t
    let name: String
    /// Start time (seconds since 1970): guards against PID reuse.
    let startTime: Double
}

enum ProcessUtil {
    static func info(for pid: pid_t) -> ProcInfo? {
        guard pid > 0 else { return nil }
        var kinfo = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.stride
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
        guard sysctl(&mib, u_int(mib.count), &kinfo, &size, nil, 0) == 0, size > 0 else { return nil }

        let name = withUnsafeBytes(of: kinfo.kp_proc.p_comm) { raw in
            String(decoding: raw.prefix { $0 != 0 }, as: UTF8.self)
        }
        let tv = kinfo.kp_proc.p_un.__p_starttime
        let start = Double(tv.tv_sec) + Double(tv.tv_usec) / 1_000_000
        return ProcInfo(pid: pid, parentPID: kinfo.kp_eproc.e_ppid, name: name, startTime: start)
    }

    /// True if the process still exists and is the same one (same start time).
    static func isAlive(pid: pid_t, startTime: Double?) -> Bool {
        guard let info = info(for: pid) else { return false }
        guard let startTime else { return true }
        return abs(info.startTime - startTime) < 1.0
    }

    /// Running processes with exactly this name.
    static func processes(named name: String) -> [ProcInfo] {
        let capacity = Int(proc_listallpids(nil, 0)) + 64
        var pids = [pid_t](repeating: 0, count: capacity)
        let count = proc_listallpids(&pids, Int32(capacity * MemoryLayout<pid_t>.stride))
        guard count > 0 else { return [] }
        return pids.prefix(Int(count)).compactMap { info(for: $0) }.filter { $0.name == name }
    }

    /// Paths of the files opened by one of the user's processes.
    static func openFiles(of pid: pid_t) -> Set<String> {
        let stride = MemoryLayout<proc_fdinfo>.stride
        let needed = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, nil, 0)
        guard needed > 0 else { return [] }
        var fds = [proc_fdinfo](repeating: proc_fdinfo(), count: Int(needed) / stride + 32)
        let used = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, &fds, Int32(fds.count * stride))
        guard used > 0 else { return [] }

        var paths: Set<String> = []
        for fd in fds.prefix(Int(used) / stride) where fd.proc_fdtype == UInt32(PROX_FDTYPE_VNODE) {
            var vnode = vnode_fdinfowithpath()
            let size = Int32(MemoryLayout<vnode_fdinfowithpath>.size)
            guard proc_pidfdinfo(pid, fd.proc_fd, PROC_PIDFDVNODEPATHINFO, &vnode, size) == size else { continue }
            paths.insert(withUnsafeBytes(of: vnode.pvip.vip_path) { raw in
                String(decoding: raw.prefix { $0 != 0 }, as: UTF8.self)
            })
        }
        return paths
    }

    private static let wrappers: Set<String> = ["sh", "bash", "zsh", "dash", "fish", "env", "login", "timeout"]

    /// Walks up the process tree from the hook's parent, skipping shells,
    /// to find the Claude Code process that triggered the hook.
    static func findHookOwner() -> ProcInfo? {
        var pid = getppid()
        for _ in 0..<8 {
            guard pid > 1, let info = info(for: pid) else { return nil }
            if !wrappers.contains(info.name) { return info }
            pid = info.parentPID
        }
        return nil
    }
}

enum Shell {
    struct Result {
        let status: Int32
        let output: String
    }

    @discardableResult
    static func run(_ launchPath: String, _ arguments: [String]) -> Result {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: launchPath)
        process.arguments = arguments
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        process.standardInput = FileHandle.nullDevice
        do {
            try process.run()
        } catch {
            return Result(status: -1, output: error.localizedDescription)
        }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return Result(status: process.terminationStatus, output: String(decoding: data, as: UTF8.self))
    }
}
