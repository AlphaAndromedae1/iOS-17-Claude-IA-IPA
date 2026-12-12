import Darwin
import Foundation
import WebKit

/// Process figures for the debug log: the app's own footprint, and the web content process that holds the page.
/// iOS doesn't let the app read another process's memory, so CocoaTop is the source for that figure.
@MainActor
enum MemoryReport {
    /// What a summary looks like in the log: the app's footprint and the page's process.
    static func summary(of webView: WKWebView?) -> String {
        var lines = ["App footprint: " + appFootprint(), "Thermal state: " + thermalName]
        guard let webView else {
            lines.append("Web content process: no page open")
            return lines.joined(separator: "\n")
        }
        switch webContentProcess(of: webView) {
        case .none:
            lines.append("Web content process: its ID isn't available on this WebKit")
        case .some(let pid) where pid <= 0:
            lines.append("Web content process: none running (WebKit stopped it)")
        case .some(let pid):
            lines.append("Web content process \(pid)")
        }
        return lines.joined(separator: "\n")
    }

    /// The device's thermal state as iOS reports it, from nominal to critical.
    nonisolated static var thermalName: String {
        switch ProcessInfo.processInfo.thermalState {
        case .nominal: return "nominal"
        case .fair: return "fair"
        case .serious: return "serious"
        case .critical: return "critical"
        @unknown default: return "unknown"
        }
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
    static func webContentProcess(of webView: WKWebView) -> pid_t? {
        let key = "_webProcessIdentifier"
        guard webView.responds(to: NSSelectorFromString(key)) else { return nil }
        return (webView.value(forKey: key) as? NSNumber).map { pid_t($0.int32Value) }
    }

    private static func megabytes(_ bytes: UInt64) -> String {
        String(format: "%.1f MB", Double(bytes) / 1_048_576)
    }
}
