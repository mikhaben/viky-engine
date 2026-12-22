import Darwin
import Foundation
import Synchronization

private let allocationCount = Atomic<Int>(0)
private let allocationBytes = Atomic<Int>(0)

private typealias MallocLogger = @convention(c) (UInt32, UInt, UInt, UInt, UInt, UInt32) -> Void

private let allocationTypeFlag: UInt32 = 2
private let deallocationTypeFlag: UInt32 = 4

private let recordAllocation: MallocLogger = { type, _, second, third, _, _ in
    guard type & allocationTypeFlag != 0 else { return }
    let isReallocation = type & deallocationTypeFlag != 0
    allocationCount.wrappingAdd(1, ordering: .relaxed)
    allocationBytes.wrappingAdd(Int(bitPattern: isReallocation ? third : second), ordering: .relaxed)
}

struct ProcessUsage {
    var instructions: UInt64
    var cycles: UInt64
    var cpuNanoseconds: UInt64
    var idleWakeups: UInt64
    var interruptWakeups: UInt64
    var contextSwitches: Int
    var footprint: UInt64

    static func read() throws -> ProcessUsage {
        var info = rusage_info_v4()
        let status = withUnsafeMutablePointer(to: &info) { pointer in
            pointer.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) {
                proc_pid_rusage(getpid(), RUSAGE_INFO_V4, $0)
            }
        }
        try expect(status == 0, "proc_pid_rusage could not measure the probe")
        var usage = rusage()
        try expect(getrusage(RUSAGE_SELF, &usage) == 0, "getrusage could not measure the probe")
        var timebase = mach_timebase_info_data_t()
        mach_timebase_info(&timebase)
        let ticks = info.ri_user_time + info.ri_system_time
        return ProcessUsage(
            instructions: info.ri_instructions, cycles: info.ri_cycles,
            cpuNanoseconds: ticks * UInt64(timebase.numer) / UInt64(timebase.denom),
            idleWakeups: info.ri_pkg_idle_wkups, interruptWakeups: info.ri_interrupt_wkups,
            contextSwitches: usage.ru_nvcsw + usage.ru_nivcsw, footprint: info.ri_phys_footprint)
    }
}

struct AllocationTally {
    let count: Int
    let bytes: Int

    static func during(_ body: () async throws -> Void) async throws -> AllocationTally {
        guard let symbol = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "malloc_logger") else {
            throw ProbeFailure(description: "this macOS has no malloc_logger to count allocations with")
        }
        let logger = symbol.assumingMemoryBound(to: MallocLogger?.self)
        let previous = logger.pointee
        allocationCount.store(0, ordering: .relaxed)
        allocationBytes.store(0, ordering: .relaxed)
        logger.pointee = recordAllocation
        defer { logger.pointee = previous }
        try await body()
        return AllocationTally(
            count: allocationCount.load(ordering: .relaxed), bytes: allocationBytes.load(ordering: .relaxed))
    }
}

struct PerfRow {
    let journey: String
    let step: String
    let units: Double
    let unit: String

    init(_ journey: String, _ step: String, per unit: String, units: Double) {
        self.journey = journey
        self.step = step
        self.units = units
        self.unit = unit
    }

    func measure(runs: Int = 5, _ body: () async throws -> Void) async throws {
        try await body()
        var instructions: [Double] = []
        var cpu: [Double] = []
        var wall: [Double] = []
        var switches: [Double] = []
        for _ in 0..<runs {
            let before = try ProcessUsage.read()
            let start = ContinuousClock.now
            try await body()
            let elapsed = ContinuousClock.now - start
            let after = try ProcessUsage.read()
            instructions.append(Double(after.instructions - before.instructions))
            cpu.append(Double(after.cpuNanoseconds - before.cpuNanoseconds) / 1_000)
            wall.append(elapsed / .microseconds(1))
            switches.append(Double(after.contextSwitches - before.contextSwitches))
        }
        let allocations = try await AllocationTally.during(body)
        report([
            ("instructions", spread(instructions)), ("cpu_us", spread(cpu)), ("wall_us", spread(wall)),
            ("switches", spread(switches)), ("allocations", rounded(Double(allocations.count) / units)),
            ("allocated_bytes", rounded(Double(allocations.bytes) / units)), ("runs", "\(runs)"),
        ])
    }

    func report(_ facts: [(String, String)]) {
        let values = facts.map { "\($0.0)=\($0.1)" }.joined(separator: " ")
        print("perf journey=\(journey) step=\(step) per=\(unit) \(values)")
    }

    private func spread(_ values: [Double]) -> String {
        let sorted = values.sorted().map { $0 / units }
        guard let low = sorted.first, let high = sorted.last else { return "none" }
        return "\(rounded(sorted[sorted.count / 2]))[\(rounded(low))...\(rounded(high))]"
    }
}

func rounded(_ value: Double) -> String {
    String(format: abs(value) < 100 ? "%.2f" : "%.0f", value)
}
