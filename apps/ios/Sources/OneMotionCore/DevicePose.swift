import CoreImage
import CoreML
import Vision

/// One detector per review, reused for every sampled frame. Only private
/// builds contain the converted model. Both paths use upright COCO-17 points.
final class DevicePose {
    static var bundled: URL? { Bundle.main.url(forResource: "ShotPose", withExtension: "mlmodelc") }
    private var model: PoseModel?
    private let request = VNDetectHumanBodyPoseRequest()
    var source: ShotCoach.Source { model == nil ? .vision : .coreML }

    init(modelURL: URL? = DevicePose.bundled) {
        if let url = modelURL, url.isFileURL { model = try? PoseModel(url) }
    }

    func detect(_ image: CIImage) throws -> [PoseFrame.Joint] {
        if let model {
            do { return try model.detect(image) }
            catch {
                // Retry the review from the first frame in Vision. Mixing the
                // two detectors mid-shot can create artificial joint motion.
                throw PoseModel.Failure.inference
            }
        }
        do {
            try VNImageRequestHandler(ciImage: image).perform([request])
        } catch {
            throw PracticeError.unavailable("Body tracking is unavailable on this device. You can still review the video frame by frame.")
        }
        return Self.joints(in: request.results ?? [])
    }

    private static func joints(in observations: [VNHumanBodyPoseObservation]) -> [PoseFrame.Joint] {
        guard observations.count == 1, let pose = observations.first else { return [] }
        let names: [(VNHumanBodyPoseObservation.JointName, String)] = [
            (.nose, "nose"), (.leftEye, "left_eye"), (.rightEye, "right_eye"),
            (.leftEar, "left_ear"), (.rightEar, "right_ear"),
            (.leftShoulder, "left_shoulder"), (.rightShoulder, "right_shoulder"),
            (.leftElbow, "left_elbow"), (.rightElbow, "right_elbow"),
            (.leftWrist, "left_wrist"), (.rightWrist, "right_wrist"),
            (.leftHip, "left_hip"), (.rightHip, "right_hip"),
            (.leftKnee, "left_knee"), (.rightKnee, "right_knee"),
            (.leftAnkle, "left_ankle"), (.rightAnkle, "right_ankle")
        ]
        return names.compactMap { name, key in
            guard let point = try? pose.recognizedPoint(name), point.confidence >= 0.5,
                  (0...1).contains(point.x), (0...1).contains(point.y) else { return nil }
            return PoseFrame.Joint(name: key, x: point.x, y: 1-point.y, confidence: Double(point.confidence))
        }
    }
}

final class PoseModel {
    enum Failure: Error { case incompatible, inference }
    private static let side = 640
    private static let names = [
        "nose", "left_eye", "right_eye", "left_ear", "right_ear",
        "left_shoulder", "right_shoulder", "left_elbow", "right_elbow",
        "left_wrist", "right_wrist", "left_hip", "right_hip",
        "left_knee", "right_knee", "left_ankle", "right_ankle"
    ]

    private let model: MLModel
    private let outputName: String
    private let input: MLDictionaryFeatureProvider
    private let canvas: CVPixelBuffer
    private let context = CIContext(options: [.cacheIntermediates: false])
    private let colorSpace = CGColorSpaceCreateDeviceRGB()
    private let padding = CIImage(color: CIColor(red: 114/255, green: 114/255, blue: 114/255))

    init(_ url: URL) throws {
        let config = MLModelConfiguration()
        #if targetEnvironment(simulator)
        config.computeUnits = .cpuOnly
        #endif
        let model = try MLModel(contentsOf: url, configuration: config)
        let description = model.modelDescription
        guard let image = description.inputDescriptionsByName["image"]?.imageConstraint,
              image.pixelsWide == Self.side, image.pixelsHigh == Self.side,
              let output = description.outputDescriptionsByName.values.first,
              output.multiArrayConstraint?.shape == [1, 56, 8400] else { throw Failure.incompatible }
        var pixel: CVPixelBuffer?
        let attributes = [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary
        guard CVPixelBufferCreate(nil, Self.side, Self.side, kCVPixelFormatType_32BGRA, attributes,
                                  &pixel) == kCVReturnSuccess, let pixel else { throw Failure.incompatible }
        self.model = model
        outputName = output.name
        canvas = pixel
        input = try MLDictionaryFeatureProvider(dictionary: ["image": MLFeatureValue(pixelBuffer: pixel)])
    }

    func detect(_ image: CIImage) throws -> [PoseFrame.Joint] {
        let size = image.extent.size
        let side = Double(Self.side)
        let scale = side / max(size.width, size.height)
        let x = (side - size.width * scale) / 2
        let y = (side - size.height * scale) / 2
        let transform = CGAffineTransform(a: scale, b: 0, c: 0, d: scale,
                                          tx: x-image.extent.minX*scale, ty: y-image.extent.minY*scale)
        let frame = image.transformed(by: transform).composited(over: padding)
        context.render(frame, to: canvas, bounds: CGRect(x: 0, y: 0, width: side, height: side), colorSpace: colorSpace)
        guard let output = try model.prediction(from: input).featureValue(for: outputName)?.multiArrayValue else {
            throw Failure.incompatible
        }
        return try Self.decode(output, content: CGRect(x: x, y: y, width: size.width*scale, height: size.height*scale))
    }

    /// Decode raw YOLO11n-pose [1,56,N] output. Reject a second distinct
    /// person rather than switching subjects. Never clamp padding onto a joint.
    static func decode(_ output: MLMultiArray, content: CGRect) throws -> [PoseFrame.Joint] {
        guard output.dataType == .float32, output.shape.count == 3, output.shape[0] == 1, output.shape[1] == 56,
              content.width > 0, content.height > 0 else { throw Failure.incompatible }
        let count = output.shape[2].intValue
        return try output.withUnsafeBufferPointer(ofType: Float.self) { data in
            let row = output.strides[1].intValue, step = output.strides[2].intValue
            guard count > 0, count <= 8400, row > 0, step > 0,
                  55*row + (count-1)*step < data.count else { throw Failure.incompatible }
            func at(_ c: Int, _ i: Int) -> Double { Double(data[c*row + i*step]) }
            var candidates = [(index: Int, confidence: Double, box: CGRect)]()
            for i in 0..<count {
                let confidence = at(4, i)
                guard (0.45...1).contains(confidence) else { continue }
                let w = at(2,i), h = at(3,i)
                let center = CGPoint(x: at(0,i), y: at(1,i))
                guard content.contains(center), (4...700).contains(w), (4...700).contains(h) else { continue }
                let box = CGRect(x: center.x-w/2, y: center.y-h/2, width: w, height: h)
                candidates.append((i, confidence, box))
            }
            guard let best = candidates.max(by: { $0.confidence < $1.confidence }) else { return [] }
            for other in candidates where other.index != best.index {
                let overlap = best.box.intersection(other.box)
                let area = overlap.width * overlap.height
                let union = best.box.width*best.box.height + other.box.width*other.box.height - area
                if area < 0.45 * union { return [] }
            }
            return names.enumerated().compactMap { index, name in
                let base = 5 + 3*index
                let confidence = at(base+2, best.index)
                let x = (at(base, best.index)-content.minX) / content.width
                let y = (at(base+1, best.index)-content.minY) / content.height
                guard (0.5...1).contains(confidence), (0...1).contains(x), (0...1).contains(y) else { return nil }
                return PoseFrame.Joint(name: name, x: x, y: y, confidence: confidence)
            }
        }
    }
}
