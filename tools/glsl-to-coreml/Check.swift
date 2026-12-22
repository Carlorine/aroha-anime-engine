import CoreML
import Foundation
import QuartzCore

func device(_ value: MLComputeDevice) -> String {
    switch value {
    case .cpu: return "CPU"
    case .gpu: return "GPU"
    case .neuralEngine: return "ANE"
    @unknown default: return "other"
    }
}

@main struct Check {
    static func main() async throws {
        let args = CommandLine.arguments
        let url = URL(fileURLWithPath: args[1])
        let name = url.deletingPathExtension().lastPathComponent
        let m5 = name.hasPrefix("M5")
        let cfg = MLModelConfiguration()
        cfg.computeUnits = .cpuAndNeuralEngine
        let plan = try await MLComputePlan.load(contentsOf: url, configuration: cfg)
        guard case .program(let prog) = plan.modelStructure, let block = prog.functions["main"]?.block else { fatalError() }
        for op in block.operations where op.operatorName != "const" {
            let usage = plan.deviceUsage(for: op)
            let supported = usage?.supported.map(device).joined(separator: "+") ?? "?"
            let pref = usage.map { device($0.preferred) } ?? "?"
            print("PLAN,\(name),\(op.operatorName),\(op.outputs[0].name),\(supported),\(pref)")
        }
        let model = try await MLModel.load(contentsOf: url, configuration: cfg)
        let inputDesc = model.modelDescription.inputDescriptionsByName[m5 ? "rgb" : "luma"]!
        let width: Int
        let height: Int
        if m5 {
            let shape = inputDesc.multiArrayConstraint!.shape.map(\.intValue)
            height = shape[2]
            width = shape[3]
        } else {
            let img = inputDesc.imageConstraint!
            width = img.pixelsWide
            height = img.pixelsHigh
        }
        precondition(width >= 64 && height >= 64)
        print("SIZE,\(width),\(height)")
        let pattern = try Data(contentsOf: URL(fileURLWithPath: args[2]))
        let input: MLFeatureValue
        if m5 {
            let arr = try MLMultiArray(shape: [1,3,NSNumber(value:height),NSNumber(value:width)], dataType: .float16)
            arr.withUnsafeMutableBytes { ptr,strides in
                let dst = ptr.baseAddress!.assumingMemoryBound(to: Float16.self)
                for c in 0..<3 {
                    for y in 0..<height {
                        let offset = c*strides[1]+y*strides[2]
                        for x in 0..<width {
                            let i = c*4096 + (y%64)*64 + x%64
                            dst[offset+x] = Float16(pattern[i])/255
                        }
                    }
                }
            }
            input = MLFeatureValue(multiArray:arr)
        } else {
            var pb: CVPixelBuffer?
            let attrs = [kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary] as CFDictionary
            precondition(CVPixelBufferCreate(nil,width,height,kCVPixelFormatType_OneComponent16Half,attrs,&pb)==0)
            let cv = pb!
            CVPixelBufferLockBaseAddress(cv,[])
            let dst = CVPixelBufferGetBaseAddress(cv)!.assumingMemoryBound(to:Float16.self)
            for y in 0..<height {
                let offset = y*CVPixelBufferGetBytesPerRow(cv)/2
                for x in 0..<width { dst[offset+x] = Float16(pattern[(y%64)*64+x%64])/255 }
            }
            CVPixelBufferUnlockBaseAddress(cv,[])
            input = MLFeatureValue(pixelBuffer:cv)
        }
        let feeds = try MLDictionaryFeatureProvider(dictionary:[m5 ? "rgb":"luma":input])
        for i in 0..<6 {
            try autoreleasepool {
                let t = CACurrentMediaTime()
                let values = try model.prediction(from: feeds)
                let feat = values.featureValue(for:"upscaled")!
                var crop = Data()
                if m5 {
                    feat.multiArrayValue!.withUnsafeBytes { bytes in
                        print("MS,\(name),\(i),\((CACurrentMediaTime()-t)*1000)")
                        if i==0 {
                            let strides = feat.multiArrayValue!.strides.map(\.intValue)
                            print("STRIDES,\(name),\(strides)")
                            precondition(strides[3] == 1)
                            for c in 0..<3 {
                                for y in 0..<128 {
                                    let base = c * strides[1] + y * strides[2]
                                    crop.append(bytes.baseAddress!.advanced(by: base*2).assumingMemoryBound(to:UInt8.self),count:256)
                                }
                            }
                        }
                    }
                } else {
                    let out = feat.imageBufferValue!
                    CVPixelBufferLockBaseAddress(out,.readOnly)
                    print("MS,\(name),\(i),\((CACurrentMediaTime()-t)*1000)")
                    if i == 0 {
                        for y in 0..<128 {
                            crop.append(CVPixelBufferGetBaseAddress(out)!.advanced(by:y*CVPixelBufferGetBytesPerRow(out)).assumingMemoryBound(to:UInt8.self),count:256)
                        }
                    }
                    CVPixelBufferUnlockBaseAddress(out,.readOnly)
                }
                if i == 0 { try crop.write(to: URL(fileURLWithPath:args[3])) }
            }
        }
    }
}
