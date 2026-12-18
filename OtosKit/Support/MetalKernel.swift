import CoreImage

/// Compiles the one Core Image kernel a Metal source holds.
///
/// Core Image takes two kernels compiled from one source for one another: once a context has
/// drawn the first, it draws the second, on inputs of the same shape, with the first's code
/// (`docs/lessons.md`, macOS 27.2). So every kernel has a source of its own, and a source
/// holding more than one is refused. Helpers two kernels share are text put before each.
nonisolated enum MetalKernel {
    static func compiled<Kernel: CIKernel>(_: Kernel.Type = Kernel.self, from source: String) throws -> Kernel {
        let kernels = try CIKernel.kernels(withMetalString: source)
        guard kernels.count == 1, let kernel = kernels.first as? Kernel else {
            throw MetalKernelError.notOneKernel(names: kernels.map(\.name))
        }
        return kernel
    }

    /// What every source begins with.
    static let header = """
    #include <CoreImage/CoreImage.h>
    using namespace metal;

    """
}

nonisolated enum MetalKernelError: Error, Equatable {
    case notOneKernel(names: [String])
}
