import Darwin

/// Reads detailed topology, falling back to public kernel identity when libproc denies it.
struct DarwinProcessInfoReader {
    func readBSDInfo(_ pid: pid_t) -> proc_bsdinfo? {
        var info = proc_bsdinfo()
        let size = MemoryLayout<proc_bsdinfo>.stride
        if proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, Int32(size)) == size { return info }
        // libproc denies detailed records for other users, even though the
        // public process topology is readable. Keep those parent edges so an
        // unrelated protected process does not disable descendant accounting.
        // Its memory remains unavailable unless the resource APIs can read it.
        return fallbackBSDInfo(pid)
    }
    /// Whether no process with this PID exists anymore. A PID that exited
    /// after it was listed holds nothing, so it is absent rather than unreadable.
    func processHasExited(_ pid: pid_t) -> Bool {
        errno = 0
        return kill(pid, 0) != 0 && errno == ESRCH
    }
    /// Reads only the public topology and generation fields needed by the index.
    func fallbackBSDInfo(_ pid: pid_t) -> proc_bsdinfo? {
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
        var process = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.stride
        guard sysctl(&mib, u_int(mib.count), &process, &size, nil, 0) == 0,
              size == MemoryLayout<kinfo_proc>.stride,
              process.kp_proc.p_pid == pid else { return nil }
        return Self.bsdInfo(from: process)
    }

    /// Captures the entire process table in one `KERN_PROC_ALL` sysctl instead
    /// of issuing one `proc_pidinfo` + `sysctl(KERN_PROC_PID)` pair per PID.
    /// Eliminates multi-thread `proc_list_lock` contention under heavy scan load.
    func captureAllBSDInfo() -> DarwinProcessListing? {
        let stride = MemoryLayout<kinfo_proc>.stride
        guard stride > 0 else { return nil }
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_ALL, 0]
        var initialBytes = 0
        guard sysctl(&mib, u_int(mib.count), nil, &initialBytes, nil, 0) == 0,
              initialBytes > 0 else {
            return nil
        }

        var capacity = max(initialBytes / stride + 64, 128)
        var lastProcesses: [proc_bsdinfo] = []
        for _ in 0..<3 {
            guard capacity <= Int(Int32.max) / stride else { break }
            var buffer = [kinfo_proc](repeating: kinfo_proc(), count: capacity)
            var bytes = capacity * stride
            let status = sysctl(&mib, u_int(mib.count), &buffer, &bytes, nil, 0)
            if status != 0 {
                if errno == ENOMEM {
                    capacity = max(capacity * 2, capacity + 128)
                    continue
                }
                return nil
            }
            let count = min(bytes / stride, capacity)
            lastProcesses = Self.decodeProcessList(buffer.prefix(count))
            if count < capacity {
                return DarwinProcessListing(
                    processes: lastProcesses,
                    isComplete: true,
                    missingProcessCount: 0,
                    isTruncated: false
                )
            }
            capacity = max(capacity * 2, count + 64)
        }
        return DarwinProcessListing(
            processes: lastProcesses,
            isComplete: false,
            missingProcessCount: 0,
            isTruncated: true
        )
    }

    private static func decodeProcessList(_ records: ArraySlice<kinfo_proc>) -> [proc_bsdinfo] {
        var processes: [proc_bsdinfo] = []
        processes.reserveCapacity(records.count)
        var seen: Set<pid_t> = []
        seen.reserveCapacity(records.count)
        for record in records {
            let pid = record.kp_proc.p_pid
            guard pid > 0, seen.insert(pid).inserted else { continue }
            guard let info = bsdInfo(from: record) else { continue }
            processes.append(info)
        }
        return processes
    }

    static func bsdInfo(from process: kinfo_proc) -> proc_bsdinfo? {
        let pid = process.kp_proc.p_pid
        guard pid > 0 else { return nil }
        let start = process.kp_proc.p_un.__p_starttime
        guard start.tv_sec >= 0, start.tv_usec >= 0 else { return nil }
        var info = proc_bsdinfo()
        info.pbi_pid = UInt32(pid)
        info.pbi_ppid = UInt32(max(0, process.kp_eproc.e_ppid))
        info.pbi_pgid = UInt32(max(0, process.kp_eproc.e_pgid))
        info.e_tpgid = UInt32(max(0, process.kp_eproc.e_tpgid))
        info.e_tdev = UInt32(bitPattern: process.kp_eproc.e_tdev)
        info.pbi_uid = process.kp_eproc.e_ucred.cr_uid
        info.pbi_gid = process.kp_eproc.e_ucred.cr_groups.0
        info.pbi_status = UInt32(UInt8(bitPattern: process.kp_proc.p_stat))
        info.pbi_flags = UInt32(bitPattern: process.kp_proc.p_flag)
        info.pbi_start_tvsec = UInt64(start.tv_sec)
        info.pbi_start_tvusec = UInt64(start.tv_usec)
        withUnsafeMutableBytes(of: &info.pbi_comm) { destination in
            withUnsafeBytes(of: process.kp_proc.p_comm) { source in
                destination.copyBytes(from: source.prefix(destination.count - 1))
            }
        }
        return info
    }
}
