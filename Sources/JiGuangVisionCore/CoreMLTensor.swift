import CoreML
import Foundation

/// Reads Core ML tensors in row-major order. An output can be padded (a
/// stride larger than the size of the dimensions below it), so the storage
/// is walked with the strides Core ML reports instead of as a flat buffer.
public enum CoreMLTensor {
    public static func floatValues(of array: MLMultiArray) throws -> [Float] {
        let shape = array.shape.map(\.intValue)
        let strides = array.strides.map(\.intValue)
        guard !shape.isEmpty, shape.count == strides.count,
              shape.allSatisfy({ $0 > 0 }), strides.allSatisfy({ $0 >= 0 }) else {
            throw ProcessorError.invalidMedia("Core ML 张量形状无效：\(shape)")
        }
        let count = shape.reduce(1, *)
        // One past the furthest element the strides can reach.
        let extent = zip(shape, strides).reduce(1) { $0 + ($1.0 - 1) * $1.1 }
        var values = [Float](repeating: 0, count: count)
        switch array.dataType {
        case .float16:
            read(array, as: Float16.self, extent: extent, shape: shape, strides: strides, into: &values) { Float($0) }
        case .float32:
            read(array, as: Float.self, extent: extent, shape: shape, strides: strides, into: &values) { $0 }
        case .double:
            read(array, as: Double.self, extent: extent, shape: shape, strides: strides, into: &values) { Float($0) }
        case .int32:
            read(array, as: Int32.self, extent: extent, shape: shape, strides: strides, into: &values) { Float($0) }
        default:
            throw ProcessorError.invalidMedia("Core ML 张量类型不受支持")
        }
        return values
    }

    private static func read<Element>(
        _ array: MLMultiArray,
        as _: Element.Type,
        extent: Int,
        shape: [Int],
        strides: [Int],
        into values: inout [Float],
        _ convert: (Element) -> Float
    ) {
        let input = array.dataPointer.bindMemory(to: Element.self, capacity: extent)
        let inner = shape[shape.count - 1]
        let innerStride = strides[strides.count - 1]
        var outerIndex = [Int](repeating: 0, count: shape.count - 1)
        var base = 0
        values.withUnsafeMutableBufferPointer { output in
            for row in 0..<(output.count / inner) {
                let destination = row * inner
                for x in 0..<inner { output[destination + x] = convert(input[base + x * innerStride]) }
                // Advance the outer dimensions like an odometer.
                var dimension = outerIndex.count - 1
                while dimension >= 0 {
                    outerIndex[dimension] += 1
                    base += strides[dimension]
                    if outerIndex[dimension] < shape[dimension] { break }
                    base -= strides[dimension] * shape[dimension]
                    outerIndex[dimension] = 0
                    dimension -= 1
                }
            }
        }
    }
}
