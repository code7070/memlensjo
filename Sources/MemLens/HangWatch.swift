import Charts
import Foundation
import SwiftUI

/// One 30-second sample written by ~/brave-watch/watch.sh.
struct HangSample: Identifiable {
    struct Proc: Identifiable {
        let pid: Int
        let cpu: Double
        let mb: Double
        let name: String
        var id: Int { pid }
    }

    let date: Date
    var load = 0.0
    var cpuTotal = 0.0
    var browserCPU = 0.0
    var browserMB = 0.0
    var windowServerCPU = 0.0
    var procs: [Proc] = []

    var id: Date { date }
}

struct HangData {
    var samples: [HangSample] = []
    var marks: [Date] = []
}

/// Reads and controls the external hang-watch logger. The logging itself stays in the launchd
/// script, because MemLens only records while it is running.
enum HangWatch {
    static let label = "local.brave-watch"
    static let dir = NSHomeDirectory() + "/brave-watch"
    static let logPath = dir + "/log.tsv"
    static let plistPath = NSHomeDirectory() + "/Library/LaunchAgents/\(label).plist"
    /// How much of the log tail is read; a 3-hour window is about 360 samples.
    static let window: TimeInterval = 3 * 3600
    private static let tailBytes = 2_500_000

    private static func formatter() -> DateFormatter {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd'T'HH:mm:ss"
        return f
    }

    static var isInstalled: Bool { FileManager.default.fileExists(atPath: plistPath) }

    static func load(now: Date = Date()) -> HangData {
        guard let handle = FileHandle(forReadingAtPath: logPath) else { return HangData() }
        defer { try? handle.close() }
        let size = (try? handle.seekToEnd()) ?? 0
        let start = size > UInt64(tailBytes) ? size - UInt64(tailBytes) : 0
        try? handle.seek(toOffset: start)
        guard let data = try? handle.readToEnd(), var text = String(data: data, encoding: .utf8) else { return HangData() }
        // The first line is probably cut off when we started mid-file.
        if start > 0, let nl = text.firstIndex(of: "\n") { text = String(text[text.index(after: nl)...]) }

        let f = formatter()
        let cutoff = now.addingTimeInterval(-window)
        var samples: [Date: HangSample] = [:]
        var marks: [Date] = []
        for line in text.split(separator: "\n") {
            let cols = line.split(separator: "\t", omittingEmptySubsequences: false)
            guard cols.count >= 2, let date = f.date(from: String(cols[0])), date >= cutoff else { continue }
            switch cols[1] {
            case "mark":
                marks.append(date)
            case "summary":
                var s = samples[date] ?? HangSample(date: date)
                for col in cols.dropFirst(2) {
                    let kv = col.split(separator: "=", maxSplits: 1)
                    guard kv.count == 2, let v = Double(kv[1]) else { continue }
                    switch kv[0] {
                    case "load": s.load = v
                    case "cpu_total": s.cpuTotal = v
                    case "browser_cpu": s.browserCPU = v
                    case "browser_mb": s.browserMB = v
                    case "windowserver_cpu": s.windowServerCPU = v
                    default: break
                    }
                }
                samples[date] = s
            case "proc":
                guard cols.count >= 6, let pid = Int(cols[2]), let cpu = Double(cols[3]), let mb = Double(cols[4]) else { continue }
                var s = samples[date] ?? HangSample(date: date)
                s.procs.append(.init(pid: pid, cpu: cpu, mb: mb, name: String(cols[5])))
                samples[date] = s
            default:
                continue
            }
        }
        return HangData(samples: samples.values.sorted { $0.date < $1.date }, marks: marks.sorted())
    }

    /// Appends a marker line; the watch script's rotation only looks at the timestamp column.
    static func markNow() -> String? {
        let line = formatter().string(from: Date()) + "\tmark\tmanual\n"
        guard let handle = FileHandle(forWritingAtPath: logPath) else { return "Couldn't open \(logPath)." }
        defer { try? handle.close() }
        do {
            try handle.seekToEnd()
            try handle.write(contentsOf: Data(line.utf8))
            return nil
        } catch {
            return error.localizedDescription
        }
    }

    // MARK: launchd

    private static func launchctl(_ args: [String]) -> (status: Int32, output: String) {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/launchctl")
        p.arguments = args
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = pipe
        do { try p.run() } catch { return (-1, error.localizedDescription) }
        let out = pipe.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        return (p.terminationStatus, String(data: out, encoding: .utf8) ?? "")
    }

    private static var domain: String { "gui/\(getuid())" }

    static func isAgentLoaded() -> Bool {
        launchctl(["print", "\(domain)/\(label)"]).status == 0
    }

    /// Returns an error message, or nil on success.
    static func setAgent(on: Bool) -> String? {
        let r = on ? launchctl(["bootstrap", domain, plistPath]) : launchctl(["bootout", "\(domain)/\(label)"])
        guard r.status != 0 else { return nil }
        // Already in the requested state is fine.
        if isAgentLoaded() == on { return nil }
        return r.output.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

// MARK: - View

struct HangWatchView: View {
    @State private var data = HangData()
    @State private var agentOn = false
    @State private var loaded = false
    @State private var error: String?
    @State private var busy = false

    private var installed: Bool { HangWatch.isInstalled }

    var body: some View {
        List {
            Section {
                controls
                if let error { Text(error).font(.caption2).foregroundStyle(.red) }
            }
            if !data.samples.isEmpty {
                Section("Last 3 hours") { chart }
            }
            if !data.marks.isEmpty {
                Section("Marked hangs") {
                    ForEach(data.marks.reversed().prefix(10), id: \.self) { mark in
                        MarkRow(mark: mark, sample: nearest(to: mark))
                    }
                }
            }
            if loaded && data.samples.isEmpty {
                Text("No samples in the last 3 hours. Turn the logger on to start recording.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .navigationTitle("Hang Watch")
        .task {
            while !Task.isCancelled {
                await reload()
                try? await Task.sleep(for: .seconds(5))
            }
        }
    }

    private var controls: some View {
        VStack(alignment: .leading, spacing: 8) {
            Toggle(isOn: Binding(get: { agentOn }, set: { toggle($0) })) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Logger")
                    Text(statusLine).font(.caption).foregroundStyle(.secondary)
                }
            }
            .toggleStyle(.switch)
            .disabled(!installed || busy)
            HStack {
                Button("Mark hang now") { mark() }
                    .help("Writes a timestamp into the log so you can find this moment later")
                Text("Click it right when a tab says “Page Unresponsive”.")
                    .font(.caption2).foregroundStyle(.tertiary)
            }
        }
        .padding(.vertical, 4)
    }

    private var statusLine: String {
        if !installed { return "Not installed: \(HangWatch.plistPath.replacingOccurrences(of: NSHomeDirectory(), with: "~")) is missing." }
        guard agentOn else { return "Off. Nothing is being recorded." }
        guard let last = data.samples.last else { return "On. Waiting for the first sample." }
        let age = Int(Date().timeIntervalSince(last.date))
        return age > 120 ? "On, but the last sample is \(age / 60) min old." : "On. Last sample \(age) s ago."
    }

    private var chart: some View {
        Chart {
            ForEach(data.samples) { s in
                LineMark(x: .value("Time", s.date), y: .value("CPU %", s.browserCPU), series: .value("Series", "Browsers"))
                    .foregroundStyle(by: .value("Series", "Browsers"))
                LineMark(x: .value("Time", s.date), y: .value("CPU %", s.windowServerCPU), series: .value("Series", "WindowServer"))
                    .foregroundStyle(by: .value("Series", "WindowServer"))
            }
            ForEach(data.marks, id: \.self) { m in
                RuleMark(x: .value("Mark", m)).foregroundStyle(.red.opacity(0.7))
            }
        }
        .chartForegroundStyleScale(["Browsers": Color.blue, "WindowServer": Color.orange])
        .chartYAxisLabel("CPU %")
        .frame(height: 160)
        .padding(.vertical, 4)
    }

    private func nearest(to date: Date) -> HangSample? {
        data.samples.min { abs($0.date.timeIntervalSince(date)) < abs($1.date.timeIntervalSince(date)) }
            .flatMap { abs($0.date.timeIntervalSince(date)) <= 90 ? $0 : nil }
    }

    private func reload() async {
        let result = await Task.detached(priority: .utility) { (HangWatch.load(), HangWatch.isAgentLoaded()) }.value
        data = result.0
        if !busy { agentOn = result.1 }
        loaded = true
    }

    private func toggle(_ on: Bool) {
        busy = true
        agentOn = on
        error = nil
        Task {
            let message = await Task.detached { HangWatch.setAgent(on: on) }.value
            error = message
            agentOn = await Task.detached { HangWatch.isAgentLoaded() }.value
            busy = false
        }
    }

    private func mark() {
        error = HangWatch.markNow()
        Task { await reload() }
    }
}

struct MarkRow: View {
    let mark: Date
    let sample: HangSample?

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(mark.formatted(date: .abbreviated, time: .standard)).font(.callout.weight(.medium))
            if let s = sample {
                Text("Load \(s.load.formatted(.number.precision(.fractionLength(1)))) · browsers \(Int(s.browserCPU))% CPU, \(Bytes.format(UInt64(s.browserMB * 1_048_576))) · WindowServer \(Int(s.windowServerCPU))%")
                    .font(.caption).foregroundStyle(.secondary)
                ForEach(s.procs.sorted { $0.cpu > $1.cpu }.prefix(5)) { p in
                    HStack {
                        Text(p.name).lineLimit(1)
                        Spacer()
                        Text("\(p.cpu.formatted(.number.precision(.fractionLength(0))))% · \(Bytes.format(UInt64(p.mb * 1_048_576)))")
                            .monospacedDigit().foregroundStyle(.secondary)
                    }
                    .font(.caption2)
                }
            } else {
                Text("No sample near this time; the logger was off.").font(.caption).foregroundStyle(.secondary)
            }
        }
        .padding(.vertical, 2)
    }
}
