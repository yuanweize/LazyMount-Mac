import Darwin
import LazyMountMac
import SwiftUI

private struct ResourceSample: Sendable {
    var time = ProcessInfo.processInfo.systemUptime
    var ticks = [UInt32]()
    var physical = ProcessInfo.processInfo.physicalMemory
    var available: UInt64?
    struct Entry: Sendable {
        var name: String
        var cpu: UInt64
        var resident: UInt64
    }
    var processes = [Int32: Entry]()

    static func take() -> Self {
        var result = Self()
        var cpu = host_cpu_load_info()
        var count = mach_msg_type_number_t(MemoryLayout.size(ofValue: cpu) / 4)
        let host = mach_host_self()
        defer { mach_port_deallocate(mach_task_self_, host) }
        let code = withUnsafeMutablePointer(to: &cpu) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                host_statistics(host, HOST_CPU_LOAD_INFO, $0, &count)
            }
        }
        if code == KERN_SUCCESS {
            let t = cpu.cpu_ticks
            result.ticks = [t.0, t.1, t.2, t.3]
        }
        var vm = vm_statistics64()
        count = mach_msg_type_number_t(MemoryLayout.size(ofValue: vm) / 4)
        let vmCode = withUnsafeMutablePointer(to: &vm) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                host_statistics64(host, HOST_VM_INFO64, $0, &count)
            }
        }
        if vmCode == KERN_SUCCESS { result.available = UInt64(vm.free_count) * UInt64(getpagesize()) }
        var managed = Set<Int32>()
        let dir = NativeConfiguration.directory
        if let config = try? NativeConfigurationStore().load().configuration {
            for spec in config.mounts where spec.backend == .rclone {
                let file = dir.appendingPathComponent("rclone-\(spec.id.rawValue).json")
                if let data = try? Data(contentsOf: file), let record = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                   let owner = record["owner"] as? [String: Any], let pid = owner["pid"] as? Int32 { managed.insert(pid) }
            }
        }
        let names = ["lazymount-menu":"UI", "lazymount-runtime":"Runtime", "lazymount-io":"Worker"]
        var ids = [Int32](repeating: 0, count: Int(max(0, proc_listallpids(nil, 0))) + 128)
        let n = proc_listallpids(&ids, Int32(ids.count * 4))
        for pid in ids.prefix(max(0, Int(n))) where pid > 0 {
            var path = [CChar](repeating: 0, count: 4096)
            guard proc_pidpath(pid, &path, UInt32(path.count)) > 0 else { continue }
            let url = URL(fileURLWithPath: String(decoding: path.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self))
            let role = url.deletingLastPathComponent() == Bundle.main.executableURL?.deletingLastPathComponent()
                ? names[url.lastPathComponent] : managed.contains(pid) && url.lastPathComponent == "rclone" ? "Rclone" : nil
            guard let role else { continue }
            var value = proc_taskinfo()
            let size = Int32(MemoryLayout.size(ofValue: value))
            if proc_pidinfo(pid, PROC_PIDTASKINFO, 0, &value, size) == size {
                result.processes[pid] = Entry(name: role, cpu: value.pti_total_user + value.pti_total_system,
                                              resident: value.pti_resident_size)
            }
        }
        return result
    }

    func lines(previous: Self?) -> [String] {
        func size(_ bytes: UInt64) -> String {
            ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .memory)
        }
        var percent = "–"
        if let previous, ticks.count == 4, previous.ticks.count == 4 {
            let delta = zip(ticks, previous.ticks).map { Double($0 &- $1) }
            let sum = delta.reduce(0,+)
            if sum > 0 { percent = String(format: "%.1f%%", 100 * (sum - delta[2]) / sum) }
        }
        var rows = ["CPU  \(percent)    RAM  \(size(physical))    ↑ \(Int(time / 3600))h \(Int(time / 60) % 60)m"]
        if let available { rows.append("RAM (free)  " + size(available)) }
        for name in ["UI", "Runtime", "Worker", "Rclone"] {
            let group = processes.filter { $0.value.name == name }
            var usage = "–"
            if let previous, time > previous.time, !group.isEmpty, group.allSatisfy({ previous.processes[$0.key]?.name == name }) {
                let diff = group.reduce(0.0) { $0 + max(0, Double($1.value.cpu) - Double(previous.processes[$1.key]?.cpu ?? 0)) }
                usage = String(format: "%.1f%%", diff / (time - previous.time) / 1e7)
            }
            let rss = group.isEmpty ? "–" : size(group.values.reduce(0) { $0 + $1.resident })
            rows.append("\(name)  ×\(group.count)   CPU  \(usage)    RSS  \(rss)")
        }
        return rows
    }
}

struct ResourcePanel: View {
    @State private var lines = [String]()
    var body: some View {
        GroupCard(title: "Diagnostics", symbol: "cpu") {
            ForEach(lines, id: \.self) { line in Text(verbatim: line).font(.body.monospaced()) }
        }.task {
            var last: ResourceSample?
            while !Task.isCancelled {
                if NSApp.windows.contains(where: { $0.identifier?.rawValue == "org.lazymount.storage-manager" &&
                    $0.occlusionState.contains(.visible) && !$0.isMiniaturized }) {
                    let sample = await Task.detached(priority: .utility) { ResourceSample.take() }.value
                    lines = sample.lines(previous: last)
                    last = sample
                } else { last = nil }
                do { try await Task.sleep(for: .seconds(3)) } catch { return }
            }
        }
    }
}
