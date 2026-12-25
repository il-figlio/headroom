import CMemory
import Darwin
import Foundation
import Testing
@testable import HeadroomCore

@Suite struct MemoryTests {
    func app(_ pid: Int32, _ path: String, name: String = "App") -> AppIdentity {
        .init(pid: pid, name: name, bundlePath: path, bundleIdentifier: nil, launchDate: nil)
    }
    @Test func groupsDescendantsAndReparentedHelpersWithoutDoubleCounting() {
        let apps = [app(10, "/Applications/Browser.app"), app(20, "/Applications/Editor.app")]
        let processes = [
            ProcessMemory(pid: 10, parent: 1, path: "/Applications/Browser.app/Contents/MacOS/browser", footprint: 100),
            ProcessMemory(pid: 11, parent: 10, path: "/usr/bin/worker", footprint: 200),
            ProcessMemory(pid: 12, parent: 1, path: "/Applications/Browser.app/Contents/Helper.app/helper", footprint: 300),
            ProcessMemory(pid: 20, parent: 10, path: "/Applications/Editor.app/editor", footprint: 50),
            ProcessMemory(pid: 21, parent: 20, path: "/usr/bin/worker", footprint: 25),
            ProcessMemory(pid: 30, parent: 1, path: "/Applications/Browser.app.fake/worker", footprint: 999)
        ]
        let result = AppGrouping.group(apps: apps, processes: processes)
        #expect(result.map(\.bytes) == [600, 75])
        #expect(result.map(\.processCount) == [3, 2])
    }
    @Test func unreadableProcessesAndParentCycles() {
        let result = AppGrouping.group(apps: [app(10, "/A.app"), app(20, "/B.app")], processes: [
            .init(pid: 10, parent: 1, path: "/A.app/main", footprint: 10),
            .init(pid: 11, parent: 10, path: "/worker", footprint: nil),
            .init(pid: 20, parent: 1, path: "/B.app/main", footprint: nil),
            .init(pid: 30, parent: 31, path: "/worker", footprint: 1000),
            .init(pid: 31, parent: 30, path: "/worker", footprint: 1000)
        ])
        #expect(result[0].bytes == 10)
        #expect(result[0].unreadableCount == 1)
        #expect(result[1].bytes == nil)
    }
    @Test func longestBundlePathOwnsReparentedNestedHelper() {
        let result = AppGrouping.group(apps: [app(10, "/A.app"), app(20, "/A.app/Nested.app")], processes: [
            .init(pid: 21, parent: 1, path: "/A.app/Nested.app/helper", footprint: 50)
        ])
        #expect(result.first?.id == 20)
        #expect(result.first?.bytes == 50)
    }
    @Test func kernelPressureIsNotDerivedFromUsagePercent() {
        #expect(Pressure.fromKernel(1) == .normal)
        #expect(Pressure.fromKernel(2) == .warning)
        #expect(Pressure.fromKernel(4) == .critical)
        #expect(Pressure.fromKernel(6) == .critical)
        #expect(Pressure.fromKernel(0) == .unknown)
    }
    @Test func placementFallsBackWithoutNotch() {
        for placement in Placement.allCases { #expect(!placement.usesNotch(available: false)) }
        #expect(Placement.automatic.usesNotch(available: true))
        #expect(Placement.notch.usesNotch(available: true))
        #expect(!Placement.menuBar.usesNotch(available: true))
        #expect(!Placement.dock.usesNotch(available: true))
    }
    @Test func liveKernelReadAndOwnFootprint() throws {
        let memory = SystemMemory.read()
        #expect(memory.valid)
        #expect(memory.total > 0)
        #expect(memory.used <= memory.total)
        let own = try #require(ProcessMemory.read().first { $0.pid == ProcessInfo.processInfo.processIdentifier })
        #expect((own.footprint ?? 0) > 0)
    }

    /// Nothing goes missing: every process is either in an app or in the rest.
    @Test func unattributedMemoryIsWhatNoAppOwns() {
        let apps = [app(10, "/Applications/Browser.app")]
        let processes: [ProcessMemory] = [
            .init(pid: 10, parent: 1, path: "/Applications/Browser.app/Contents/MacOS/browser", footprint: 100),
            .init(pid: 11, parent: 10, path: "/usr/bin/worker", footprint: 200),
            .init(pid: 40, parent: 1, path: "/System/Library/Frameworks/WebKit.framework/com.apple.WebKit.WebContent", footprint: 700),
            .init(pid: 41, parent: 1, path: "/usr/libexec/agent", footprint: nil)
        ]
        let rest = AppGrouping.unattributed(apps: apps, processes: processes)
        #expect(rest == UnattributedMemory(bytes: 700, processCount: 2, unreadableCount: 1))
        let grouped = AppGrouping.group(apps: apps, processes: processes)
        #expect(grouped.compactMap(\.bytes).reduce(0, +) + rest.bytes == 1000)
        #expect(grouped.map(\.processCount).reduce(0, +) + rest.processCount == processes.count)
    }

    @Test func usedCountsAnonymousWiredAndCompressedPages() {
        // 1000 anonymous (50 purgeable), 200 wired, 300 held by the compressor.
        #expect(ml_used_bytes(1000, 50, 200, 300, 16384, 1 << 40) == 1450 * 16384)
        #expect(ml_used_bytes(10, 50, 200, 300, 16384, 1 << 40) == 500 * 16384, "never below zero")
        #expect(ml_used_bytes(1000, 0, 0, 0, 16384, 4096) == 4096, "never above the total")
    }

    /// The live reading uses the anonymous count, not the active one, which
    /// includes cached files. Memory moves between the two reads, so it only
    /// has to be close.
    @Test func liveUsedMatchesTheDocumentedCounters() throws {
        func expected() throws -> Double {
            var vm = vm_statistics64()
            var count = mach_msg_type_number_t(MemoryLayout<vm_statistics64>.size / MemoryLayout<integer_t>.size)
            let result = withUnsafeMutablePointer(to: &vm) {
                $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { host_statistics64(mach_host_self(), HOST_VM_INFO64, $0, &count) }
            }
            try #require(result == KERN_SUCCESS)
            return Double(UInt64(vm.internal_page_count) - UInt64(vm.purgeable_count) + UInt64(vm.wire_count) + UInt64(vm.compressor_page_count)) * Double(vm_kernel_page_size)
        }
        let closest = try (0..<5).map { _ in abs(Double(SystemMemory.read().used) - (try expected())) }.min()!
        #expect(closest < 256 * 1_048_576)
    }
}
