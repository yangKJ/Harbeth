import XCTest
import Metal
@testable import Harbeth

final class DeviceLibraryTests: XCTestCase {

    func testSwiftPackageCanLoadHarbethMetalLibrary() throws {
        let device = MTLCreateSystemDefaultDevice()
        try XCTSkipIf(device == nil, "Metal device is unavailable in this environment.")

        let library = Device.makeFrameworkLibrary(device!, for: "Harbeth")

        XCTAssertNotNil(library)
    }

    func testRegisterExternalLibraryProviderIsIdempotent() throws {
        HarbethContext.shared.recoverExecution()
        let baseline = Device.externalLibraryProviderIdentifiers()
        let provider = MockExternalLibraryProvider(identifier: "tests.mock.provider")

        XCTAssertTrue(Device.registerExternalLibraryProvider(provider))
        XCTAssertFalse(Device.registerExternalLibraryProvider(provider))

        let identifiers = Device.externalLibraryProviderIdentifiers()
        XCTAssertEqual(identifiers.filter { $0 == provider.providerIdentifier }.count, 1)
        XCTAssertEqual(identifiers.count, baseline.count + 1)
        XCTAssertTrue(Device.externalLibraryRegistryDebugDescription().contains(provider.providerIdentifier))
    }

    func testContextResetKeepsExternalLibraryProviders() {
        let context = HarbethContext.shared
        let provider = MockExternalLibraryProvider(identifier: "tests.reset.provider.\(UUID().uuidString)")

        XCTAssertTrue(context.registerExternalLibraryProvider(provider))
        context.resetCaches()

        XCTAssertTrue(context.externalLibraryProviderIdentifiers.contains(provider.providerIdentifier))
    }

    func testOptInExternalLibraryReuseCachesProviderLibraryAcrossFunctionLookups() throws {
        let context = HarbethContext.shared
        let library = try context.device.makeLibrary(source: Self.twoFunctionLibrarySource, options: nil)
        let provider = CountingExternalLibraryProvider(library: library)
        XCTAssertTrue(context.registerExternalLibraryProvider(provider, reuseLibrary: true))

        let first = Self.libraryIdentity("testsOptInFirst", provider: provider)
        let second = Self.libraryIdentity("testsOptInSecond", provider: provider)

        DispatchQueue.concurrentPerform(iterations: 8) { _ in
            do {
                _ = try context.runtimeDevice.readMTLFunction(first)
            } catch {
                XCTFail(String(describing: error))
            }
        }
        XCTAssertEqual(try context.runtimeDevice.readMTLFunction(second).name, "testsOptInSecond")
        XCTAssertEqual(provider.provideCount, 1)

        context.resetCaches()
        XCTAssertEqual(try context.runtimeDevice.readMTLFunction(first).name, "testsOptInFirst")
        XCTAssertEqual(provider.provideCount, 2)
    }

    func testOptInProviderRetriesAfterNilAndLegacyProviderKeepsLoading() throws {
        let context = HarbethContext.shared
        let library = try context.device.makeLibrary(source: Self.twoFunctionLibrarySource, options: nil)
        let retrying = CountingExternalLibraryProvider(library: library, failuresRemaining: 1)
        XCTAssertTrue(context.registerExternalLibraryProvider(retrying, reuseLibrary: true))

        XCTAssertThrowsError(try context.runtimeDevice.readMTLFunction(Self.libraryIdentity("testsOptInFirst", provider: retrying)))
        _ = try context.runtimeDevice.readMTLFunction(Self.libraryIdentity("testsOptInFirst", provider: retrying))
        _ = try context.runtimeDevice.readMTLFunction(Self.libraryIdentity("testsOptInSecond", provider: retrying))
        XCTAssertEqual(retrying.provideCount, 2)

        let legacy = CountingExternalLibraryProvider(library: library)
        XCTAssertTrue(context.registerExternalLibraryProvider(legacy))
        _ = try context.runtimeDevice.readMTLFunction(Self.libraryIdentity("testsOptInFirst", provider: legacy))
        _ = try context.runtimeDevice.readMTLFunction(Self.libraryIdentity("testsOptInSecond", provider: legacy))
        XCTAssertEqual(legacy.provideCount, 2)
    }

    private static func libraryIdentity(_ name: String, provider: CountingExternalLibraryProvider) -> KernelFunctionIdentity {
        KernelFunctionIdentity(kind: .compute, primaryName: name, librarySource: .externalProvider(provider.providerIdentifier))
    }

    func testReadFrameworkBundleFallsBackToHarbethHostBundle() {
        let bundle = R.readFrameworkBundle(with: "Harbeth")
        XCTAssertNotNil(bundle)
        XCTAssertNotNil(R.cacheBundles["Harbeth"])
    }

    func testContextRuntimeSurfacesResolveToOneDefaultOwner() {
        let context = HarbethContext.shared
        let owner = context.runtimeDevice
        let textureCache = context.cvMetalTextureCache

        XCTAssertTrue(context.device === owner.device)
        XCTAssertEqual(context.colorSpace, owner.colorSpace)
        XCTAssertEqual(context.debugCacheSnapshot().hasCVMetalTextureCache, textureCache != nil)
    }

    func testLookupAndCubeKeepResourceOwnerMetadataWhenResourcesAreMissing() {
        let lookup = C7LookupTable(name: "missing_lookup", forResource: "Harbeth", intensity: 0.42)
        let cube = C7ColorCube(cubeName: "missing_cube", forResource: "Harbeth", intensity: 0.73)
        let multiZone = C7MultiZoneLookup(
            shadowThreshold: 0.25,
            highlightThreshold: 0.75,
            transitionWidth: 0.12,
            shadowLookupName: "shadow",
            midtoneLookupName: "midtone",
            highlightLookupName: "highlight",
            forResource: "Harbeth"
        )

        XCTAssertEqual(lookup.resourceName, "missing_lookup")
        XCTAssertEqual(lookup.resourceBundleName, "Harbeth")
        XCTAssertEqual(lookup.otherInputTextures.count, 0)

        XCTAssertEqual(cube.resourceName, "missing_cube")
        XCTAssertEqual(cube.resourceBundleName, "Harbeth")
        XCTAssertEqual(cube.otherInputTextures.count, 0)

        XCTAssertEqual(multiZone.resourceBundleName, "Harbeth")
        XCTAssertEqual(multiZone.otherInputTextures.count, 0)
    }

    func testMetalFunctionLookupFailureDescriptionIncludesCandidateSources() {
        let description = Device.metalFunctionLookupFailureDescription("missing_kernel")
        XCTAssertTrue(description.contains("missing_kernel"))
        XCTAssertTrue(description.contains("Default Library"))
        XCTAssertTrue(description.contains("External Registry"))
    }

    func testReadMetalFunctionByKernelIdentityUsesLibrarySource() throws {
        let identity = KernelFunctionIdentity(kind: .compute, primaryName: "C7Brightness", librarySource: .automatic)

        let function = try Device.readMTLFunction(identity)
        let description = Device.metalFunctionLookupFailureDescription(identity)

        XCTAssertEqual(function.name, "C7Brightness")
        XCTAssertTrue(description.contains("C7Brightness"))
        XCTAssertTrue(description.contains("library=automatic"))
    }

    func testMissingMetalFunctionThrowsInDebugAndRelease() {
        let identity = KernelFunctionIdentity(
            kind: .compute,
            primaryName: "__harbeth_missing_kernel_for_test__",
            librarySource: .defaultLibrary
        )

        XCTAssertThrowsError(try Device.readMTLFunction(identity)) { error in
            guard case HarbethError.readFunction(let name) = error else {
                return XCTFail("Expected readFunction, received \(error)")
            }
            XCTAssertEqual(name, identity.primaryName)
        }
    }

    func testMissingComputeKernelReturnsErrorWithoutLeavingAnOpenEncoder() throws {
        guard let device = MTLCreateSystemDefaultDevice() else { throw XCTSkip("Metal 不可用") }
        let queue = try XCTUnwrap(device.makeCommandQueue())
        let commandBuffer = try XCTUnwrap(queue.makeCommandBuffer())
        let filter = MissingComputeFunctionFilter()

        try autoreleasepool {
            XCTAssertThrowsError(try Compute.drawing(
                with: filter.kernel, commandBuffer: commandBuffer, textures: [], filter: filter
            )) { error in
                guard case HarbethError.computePipelineState(let name) = error else {
                    return XCTFail("应返回管线错误：\(error)")
                }
                XCTAssertEqual(name, filter.kernel)
            }
        }
        let nextEncoder = try XCTUnwrap(commandBuffer.makeBlitCommandEncoder())
        nextEncoder.endEncoding()
        commandBuffer.commit()
        commandBuffer.waitUntilCompleted()
        XCTAssertNotEqual(commandBuffer.status, .error)
    }

    func testMissingComputeKernelAsynchronouslyLeavesCommandBufferUsable() throws {
        guard let device = MTLCreateSystemDefaultDevice() else { throw XCTSkip("Metal 不可用") }
        let queue = try XCTUnwrap(device.makeCommandQueue())
        let commandBuffer = try XCTUnwrap(queue.makeCommandBuffer())
        let completion = HarbethUncheckedTransfer(value: expectation(description: "缺失函数返回错误"))
        let filter = MissingComputeFunctionFilter()

        Compute.drawing(with: filter.kernel, commandBuffer: commandBuffer, textures: [], filter: filter) { result in
            switch result {
            case .failure(let error):
                guard case .computePipelineState(let name) = error else {
                    XCTFail("应返回管线错误：\(error)")
                    completion.value.fulfill()
                    return
                }
                XCTAssertEqual(name, filter.kernel)
            case .success: XCTFail("缺失函数不能成功编码")
            }
            completion.value.fulfill()
        }
        wait(for: [completion.value], timeout: 5)
        let nextEncoder = try XCTUnwrap(commandBuffer.makeBlitCommandEncoder())
        nextEncoder.endEncoding()
        commandBuffer.commit()
        commandBuffer.waitUntilCompleted()
        XCTAssertNotEqual(commandBuffer.status, .error)
    }

    func testHeapTexturePoolCapabilityReportUsesStablePlatformContract() {
        let report = Device.metalCapabilityReport(.heapTexturePool)

        XCTAssertEqual(report.capability, .heapTexturePool)
        XCTAssertTrue(report.minimumPlatform.contains("iOS 13"))
        XCTAssertTrue(report.minimumPlatform.contains("macOS 10.15"))
        XCTAssertTrue(report.minimumPlatform.contains("tvOS 13"))
        XCTAssertFalse(report.reason.isEmpty)
    }

    private static let twoFunctionLibrarySource = """
    #include <metal_stdlib>
    using namespace metal;
    kernel void testsOptInFirst(texture2d<half, access::write> dst [[texture(0)]], uint2 p [[thread_position_in_grid]]) {
        if (p.x < dst.get_width() && p.y < dst.get_height()) { dst.write(half4(1.0h), p); }
    }
    kernel void testsOptInSecond(texture2d<half, access::write> dst [[texture(0)]], uint2 p [[thread_position_in_grid]]) {
        if (p.x < dst.get_width() && p.y < dst.get_height()) { dst.write(half4(0.5h), p); }
    }
    """
}

private final class MockExternalLibraryProvider: ExternalMTLLibraryProvider {
    let providerIdentifier: String

    init(identifier: String) { self.providerIdentifier = identifier }

    func provideLibrary(for device: MTLDevice) -> MTLLibrary? { nil }
}

private final class CountingExternalLibraryProvider: ExternalMTLLibraryProvider {
    let providerIdentifier = "tests.library-reuse.\(UUID().uuidString)"
    private let library: MTLLibrary
    private let lock = NSLock()
    private var count = 0
    private var failuresRemaining: Int

    var provideCount: Int { lock.withLock { count } }

    init(library: MTLLibrary, failuresRemaining: Int = 0) {
        self.library = library
        self.failuresRemaining = failuresRemaining
    }

    func provideLibrary(for device: MTLDevice) -> MTLLibrary? {
        lock.withLock {
            count += 1
            if failuresRemaining > 0 {
                failuresRemaining -= 1
                return nil
            }
            return library.device === device ? library : nil
        }
    }
}

private struct MissingComputeFunctionFilter: C7FilterProtocol {
    let kernel = "__harbeth_missing_compute_encoder_regression__"
    var modifier: ModifierEnum { .compute(kernel: kernel) }
    var factors: [Float] { [] }
}
