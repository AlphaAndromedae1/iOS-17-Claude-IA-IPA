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
            lines.append("Web content process \(pid): " + residentMemory(of: pid))
        }
        return lines.joined(separator: "\n")
    }

    /// The app's memory footprint, the figure iOS counts against it.
    private static func appFootprint() -> String {
        guard let info = vmInfo(of: mach_task_self_) else { return "not readable" }
        return megabytes(info.phys_footprint)
    }

    /// The web content process's ID, which CocoaTop lists. WebKit doesn't document it, so it's read only
    /// where the web view exposes it.
    static func webContentProcess(of webView: WKWebView) -> pid_t? {
        let key = "_webProcessIdentifier"
        guard webView.responds(to: NSSelectorFromString(key)) else { return nil }
        return (webView.value(forKey: key) as? NSNumber).map { pid_t($0.int32Value) }
    }

    private typealias TaskForPid = @convention(c) (mach_port_t, Int32, UnsafeMutablePointer<mach_port_t>) -> kern_return_t

    /// The resident memory and footprint of another process. Needs the system task-ports entitlement, declared in
    /// Supporting/ClaudeWeb.entitlements; without it iOS refuses and the error says so.
    static func residentLine(of pid: pid_t) -> String {
        residentMemory(of: pid)
    }

    private static func residentMemory(of pid: pid_t) -> String {
        // RTLD_DEFAULT (-2) looks the function up in the libraries already loaded, so no header is needed.
        guard let symbol = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "task_for_pid") else {
            return "not readable (task_for_pid isn't available)"
        }
        let taskForPid = unsafeBitCast(symbol, to: TaskForPid.self)
        var task: mach_port_t = 0
        let result = taskForPid(mach_task_self_, pid, &task)
        guard result == KERN_SUCCESS else { return "not readable (task_for_pid error \(result))" }
        defer { mach_port_deallocate(mach_task_self_, task) }
        guard let info = vmInfo(of: task) else { return "not readable (task_info failed)" }
        return "resident \(megabytes(info.resident_size)), footprint \(megabytes(info.phys_footprint))"
    }

    /// The memory figures for a task, or nil if the kernel refuses to say.
    private static func vmInfo(of task: mach_port_t) -> task_vm_info_data_t? {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
        let result = withUnsafeMutablePointer(to: &info) { pointer in
            pointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { integers in
                task_info(task, task_flavor_t(TASK_VM_INFO), integers, &count)
            }
        }
        return result == KERN_SUCCESS ? info : nil
    }

    private static func megabytes(_ bytes: UInt64) -> String {
        String(format: "%.1f MB", Double(bytes) / 1_048_576)
    }
}
