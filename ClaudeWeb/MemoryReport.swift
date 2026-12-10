import Darwin
import Foundation
import WebKit

/// Memory figures for the debug log: the app's own footprint, and the web content process that holds the
/// page, so a report shows which process is the app's and how much it holds. A read that iOS refuses says why.
@MainActor
enum MemoryReport {
    /// What a summary of the web view looks like in the log, with the app's footprint and the page's process.
    static func summary(of webView: WKWebView) -> String {
        var lines = ["App footprint: " + appFootprint()]
        switch webContentProcess(of: webView) {
        case .none:
            lines.append("Web content process: its ID isn't available on this WebKit")
        case .some(let pid) where pid <= 0:
            lines.append("Web content process: none running (WebKit stopped it)")
        case .some(let pid):
            lines.append("Web content process \(pid), resident " + residentMemory(of: pid))
        }
        return lines.joined(separator: "\n")
    }

    /// The app's memory footprint, the figure iOS counts against it.
    private static func appFootprint() -> String {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
        let result = withUnsafeMutablePointer(to: &info) { pointer in
            pointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { integers in
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), integers, &count)
            }
        }
        guard result == KERN_SUCCESS else { return "not readable (error \(result))" }
        return megabytes(info.phys_footprint)
    }

    /// The web content process's ID, which CocoaTop lists. WebKit doesn't document it, so it's read only
    /// where the web view exposes it.
    private static func webContentProcess(of webView: WKWebView) -> pid_t? {
        let key = "_webProcessIdentifier"
        guard webView.responds(to: NSSelectorFromString(key)) else { return nil }
        return (webView.value(forKey: key) as? NSNumber).map { pid_t($0.int32Value) }
    }

    private typealias ProcPidInfo = @convention(c) (Int32, Int32, UInt64, UnsafeMutableRawPointer?, Int32) -> Int32

    /// The resident memory of another process, through libproc's proc_pidinfo, which iOS may refuse.
    private static func residentMemory(of pid: pid_t) -> String {
        // RTLD_DEFAULT (-2) looks the function up in the libraries already loaded, so no header is needed.
        guard let symbol = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "proc_pidinfo") else {
            return "not readable (proc_pidinfo isn't available)"
        }
        let procPidInfo = unsafeBitCast(symbol, to: ProcPidInfo.self)
        // struct proc_taskinfo is 96 bytes, and its second field is the resident size.
        var buffer = [UInt64](repeating: 0, count: 12)
        let size = Int32(buffer.count * MemoryLayout<UInt64>.size)
        var failure: Int32 = 0
        let filled = buffer.withUnsafeMutableBytes { bytes -> Int32 in
            let count = procPidInfo(pid, 4, 0, bytes.baseAddress, size)  // PROC_PIDTASKINFO
            failure = errno
            return count
        }
        guard filled == size else { return "not readable (\(filled) bytes, error \(failure))" }
        return megabytes(buffer[1])
    }

    private static func megabytes(_ bytes: UInt64) -> String {
        String(format: "%.1f MB", Double(bytes) / 1_048_576)
    }
}
