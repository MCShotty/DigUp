import Foundation
import Testing
@testable import DigUpKit

/// Strict NVIDIA / AMD Vulkan GPU filtering, PCI bus lookup, Intel & software renderer exclusion, and sorting.
@Suite final class VulkanFilterTests {
    let folder: URL = {
        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        let url = caches.appendingPathComponent("DigUpVulkanFilterTests-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }()

    deinit {
        try? FileManager.default.removeItem(at: folder)
    }

    @Test func parsesAndNormalizesPCIBusAddressesAndRejectsTraversal() {
        let parsed = VulkanDeviceFilter.parsePCIBusAddress("0000:01:00.0")
        #expect(parsed?.domain == 0)
        #expect(parsed?.bus == 1)
        #expect(parsed?.device == 0)
        #expect(parsed?.function == 0)
        #expect(VulkanDeviceFilter.normalizePCIBusID("0000:C1:0A.2") == "0000:c1:0a.2")
        #expect(VulkanDeviceFilter.normalizePCIBusID("0:3:0.0") == "0000:03:00.0")

        // Reject malformed and path-traversal strings.
        #expect(VulkanDeviceFilter.parsePCIBusAddress("") == nil)
        #expect(VulkanDeviceFilter.parsePCIBusAddress("../../etc/passwd") == nil)
        #expect(VulkanDeviceFilter.parsePCIBusAddress("0000:01:00.0/../../x") == nil)
        #expect(VulkanDeviceFilter.parsePCIBusAddress("0000:01:00") == nil)
        #expect(VulkanDeviceFilter.parsePCIBusAddress("0000:ZZ:00.0") == nil)
        #expect(VulkanDeviceFilter.normalizePCIBusID("../0000:01:00.0") == nil)
    }

    @Test func classifiesExactPCIVendorIDs() {
        #expect(VulkanDeviceFilter.classifyPCIVendorID("0x10de") == .nvidia)
        #expect(VulkanDeviceFilter.classifyPCIVendorID("10DE") == .nvidia)
        #expect(VulkanDeviceFilter.classifyPCIVendorID("0x1002") == .amd)
        #expect(VulkanDeviceFilter.classifyPCIVendorID("1002") == .amd)
        #expect(VulkanDeviceFilter.classifyPCIVendorID("0x8086") == .intel)
        #expect(VulkanDeviceFilter.classifyPCIVendorID("8086\n") == .intel)
        #expect(VulkanDeviceFilter.classifyPCIVendorID("0x1414") == .other) // Microsoft
        #expect(VulkanDeviceFilter.classifyPCIVendorID("0x1af4") == .other) // VirtIO
        #expect(VulkanDeviceFilter.classifyPCIVendorID("0x15ad") == .other) // VMware
    }

    @Test func descriptionFallbackClassifiesVendorsAndRejectsIntelAndSoftwareRenderers() {
        // Intel GPUs (integrated and discrete Arc) must classify as .intel (never NVIDIA/AMD).
        for intelName in [
            "Intel(R) UHD Graphics 770",
            "Intel(R) Iris(R) Xe Graphics",
            "Intel(R) HD Graphics 620",
            "Intel(R) Arc(TM) Graphics",
            "Intel(R) Arc(TM) A770 Graphics",
            "Intel(R) Arc(TM) B580 Graphics",
            "Mesa Intel(R) Arc(tm) Graphics (MTL)",
            "Arc A380",
        ] {
            #expect(VulkanDeviceFilter.classifyDescription(intelName) == .intel, "expected .intel for \(intelName)")
        }

        // Software / virtual / translation renderers must always be rejected as .other (even if PCI lookup succeeds).
        for softName in [
            "llvmpipe (LLVM 19.1.0, 256 bits)",
            "SwiftShader Device (Subzero)",
            "Microsoft Basic Render Driver",
            "Dozen (NVIDIA GeForce RTX 4090)",
            "Microsoft Direct3D12 (AMD Radeon RX 7900)",
            "lavapipe",
        ] {
            #expect(VulkanDeviceFilter.classifyDescription(softName) == .other, "expected .other for \(softName)")
            #expect(VulkanDeviceFilter.classify(pciBusID: "0000:01:00.0", description: softName) { _ in "0x10de" } == .other)
        }
        // Empty description rejects on fallback, while exact PCI vendor still classifies accurately.
        #expect(VulkanDeviceFilter.classifyDescription("") == .other)
        #expect(VulkanDeviceFilter.classify(pciBusID: "0000:01:00.0", description: "") { _ in "0x10de" } == .nvidia)

        // NVIDIA variants.
        for nvName in [
            "NVIDIA GeForce RTX 4090",
            "GeForce GTX 1080 Ti",
            "RTX 4050 Laptop GPU",
            "Quadro P2000",
            "Tesla T4",
        ] {
            #expect(VulkanDeviceFilter.classifyDescription(nvName) == .nvidia, "expected .nvidia for \(nvName)")
        }

        // AMD variants.
        for amdName in [
            "AMD Radeon RX 7900 XTX",
            "AMD Radeon(TM) 780M Graphics",
            "RADV NAVI31",
            "AMD FirePro W9100",
            "AMD Instinct MI250",
        ] {
            #expect(VulkanDeviceFilter.classifyDescription(amdName) == .amd, "expected .amd for \(amdName)")
        }
    }

    @Test func pciLookupOverridesDescriptionAndFallsBackOnlyOnMiss() throws {
        let inMemoryVendors: [String: String] = [
            "0000:01:00.0": "0x10de",
            "0000:00:02.0": "0x8086",
            "0000:04:00.0": "0x1af4",
        ]
        let inMemoryLookup: (String) -> String? = { inMemoryVendors[$0] }

        // Exact PCI vendor wins over opaque or misleading descriptions.
        #expect(VulkanDeviceFilter.classify(pciBusID: "0000:01:00.0", description: "Opaque Graphics Device", lookupPCIVendor: inMemoryLookup) == .nvidia)
        #expect(VulkanDeviceFilter.classify(pciBusID: "0000:00:02.0", description: "Generic Graphics", lookupPCIVendor: inMemoryLookup) == .intel)
        #expect(VulkanDeviceFilter.classify(pciBusID: "0000:04:00.0", description: "VirtIO NVIDIA Pass", lookupPCIVendor: inMemoryLookup) == .other)

        // Missing PCI entry falls back to strict description classifier.
        #expect(VulkanDeviceFilter.classify(pciBusID: "0000:09:00.0", description: "AMD Radeon RX 7800 XT", lookupPCIVendor: inMemoryLookup) == .amd)
        #expect(VulkanDeviceFilter.classify(pciBusID: nil, description: "Intel(R) Iris(R) Xe Graphics", lookupPCIVendor: inMemoryLookup) == .intel)

        #if !os(Windows)
        // Linux sysfs BDF directories contain ':' which is illegal in NTFS filenames on Windows.
        let sysPCI = folder.appendingPathComponent("sys-pci")
        let nvDir = sysPCI.appendingPathComponent("0000:01:00.0")
        let intelDir = sysPCI.appendingPathComponent("0000:00:02.0")
        let virtioDir = sysPCI.appendingPathComponent("0000:04:00.0")
        try FileManager.default.createDirectory(at: nvDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: intelDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: virtioDir, withIntermediateDirectories: true)
        try Data("0x10de\n".utf8).write(to: nvDir.appendingPathComponent("vendor"))
        try Data("0x8086\n".utf8).write(to: intelDir.appendingPathComponent("vendor"))
        try Data("0x1af4\n".utf8).write(to: virtioDir.appendingPathComponent("vendor"))

        let sysfsLookup: (String) -> String? = { VulkanDeviceFilter.lookupPCIVendorLinux(busID: $0, sysPCIRoot: sysPCI) }
        #expect(VulkanDeviceFilter.classify(pciBusID: "0000:01:00.0", description: "Opaque Graphics Device", lookupPCIVendor: sysfsLookup) == .nvidia)
        #expect(VulkanDeviceFilter.classify(pciBusID: "0000:00:02.0", description: "Generic Graphics", lookupPCIVendor: sysfsLookup) == .intel)
        #expect(VulkanDeviceFilter.classify(pciBusID: "0000:04:00.0", description: "VirtIO NVIDIA Pass", lookupPCIVendor: sysfsLookup) == .other)
        #expect(VulkanDeviceFilter.classify(pciBusID: "0000:09:00.0", description: "AMD Radeon RX 7800 XT", lookupPCIVendor: sysfsLookup) == .amd)
        #expect(VulkanDeviceFilter.lookupPCIVendorLinux(busID: "../0000:01:00.0", sysPCIRoot: sysPCI) == nil)
        #endif
    }

    @Test func selectsOnlyVulkanNvidiaAndAmdGPUsSortedDiscreteFirstByVRAM() {
        let gib: UInt64 = 1024 * 1024 * 1024
        let descriptors: [VulkanDeviceFilter.DeviceDescriptor] = [
            // 0: CPU backend — must be ignored
            .init(backendName: "CPU", name: "CPU", description: "Intel Core Ultra 9", pciBusID: nil, isGPU: false, isDiscrete: false, memoryBytes: 64 * gib),
            // 1: CUDA backend — must be ignored (Vulkan-only policy)
            .init(backendName: "CUDA", name: "CUDA0", description: "NVIDIA GeForce RTX 4090", pciBusID: "0000:01:00.0", isGPU: true, isDiscrete: true, memoryBytes: 24 * gib),
            // 2: Intel integrated GPU via Vulkan — excluded and tracked in skippedIntel
            .init(backendName: "Vulkan", name: "Vulkan0", description: "Intel(R) Arc(TM) Graphics", pciBusID: "0000:00:02.0", isGPU: true, isDiscrete: false, memoryBytes: 16 * gib),
            // 3: AMD integrated GPU via Vulkan — eligible integrated (16 GiB)
            .init(backendName: "Vulkan", name: "Vulkan1", description: "AMD Radeon(TM) 780M Graphics", pciBusID: "0000:c4:00.0", isGPU: true, isDiscrete: false, memoryBytes: 16 * gib),
            // 4: Software renderer via Vulkan — rejected
            .init(backendName: "Vulkan", name: "Vulkan2", description: "llvmpipe (LLVM 19.1.0)", pciBusID: nil, isGPU: true, isDiscrete: false, memoryBytes: 32 * gib),
            // 5: NVIDIA discrete GPU via Vulkan (8 GiB)
            .init(backendName: "Vulkan", name: "Vulkan3", description: "NVIDIA GeForce RTX 4060", pciBusID: "0000:01:00.0", isGPU: true, isDiscrete: true, memoryBytes: 8 * gib),
            // 6: Intel discrete Arc GPU via Vulkan — excluded and tracked in skippedIntel
            .init(backendName: "Vulkan", name: "Vulkan4", description: "Intel(R) Arc(TM) A770 Graphics", pciBusID: "0000:03:00.0", isGPU: true, isDiscrete: true, memoryBytes: 16 * gib),
            // 7: AMD discrete GPU via Vulkan (24 GiB) — should sort first!
            .init(backendName: "Vulkan", name: "Vulkan5", description: "AMD Radeon RX 7900 XTX", pciBusID: "0000:06:00.0", isGPU: true, isDiscrete: true, memoryBytes: 24 * gib),
        ]

        let pciVendors: [String: String] = [
            "0000:00:02.0": "0x8086",
            "0000:c4:00.0": "0x1002",
            "0000:01:00.0": "0x10de",
            "0000:03:00.0": "0x8086",
            "0000:06:00.0": "0x1002",
        ]

        let result = VulkanDeviceFilter.select(from: descriptors) { pciVendors[$0] }
        #expect(result.eligible.map(\.name) == [
            "AMD Radeon RX 7900 XTX",
            "NVIDIA GeForce RTX 4060",
            "AMD Radeon(TM) 780M Graphics",
        ])
        #expect(result.eligible.map(\.vendor) == ["amd", "nvidia", "amd"])
        #expect(result.eligible.map(\.isDiscrete) == [true, true, false])
        #expect(result.eligibleIndices == [7, 5, 3])
        #expect(result.skippedIntel == [
            "Intel(R) Arc(TM) Graphics",
            "Intel(R) Arc(TM) A770 Graphics",
        ])
    }

    @Test func intelOnlyMachineProducesEmptyEligibleVulkanList() {
        let descriptors: [VulkanDeviceFilter.DeviceDescriptor] = [
            .init(backendName: "Vulkan", name: "Vulkan0", description: "Intel(R) UHD Graphics 770", pciBusID: "0000:00:02.0", isGPU: true, isDiscrete: false, memoryBytes: 8 * 1024 * 1024 * 1024),
            .init(backendName: "Vulkan", name: "Vulkan1", description: "Microsoft Basic Render Driver", pciBusID: nil, isGPU: true, isDiscrete: false, memoryBytes: 0),
        ]
        let result = VulkanDeviceFilter.select(from: descriptors) { $0 == "0000:00:02.0" ? "0x8086" : nil }
        #expect(result.eligible.isEmpty)
        #expect(result.eligibleIndices.isEmpty)
        #expect(result.skippedIntel == ["Intel(R) UHD Graphics 770"])
    }
}
