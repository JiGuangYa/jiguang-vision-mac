import Foundation

extension VideoUpscaleEstimate {
    /// The benchmark measures decoded PNG sequence → converted sequence at
    /// 2× cadence. Scale output throughput by the actual frame pixel count.
    package static func interpolationSeconds(
        for workloads: [VideoWorkload], mode: TaskMode, options: ProcessingOptions,
        report: EngineBenchmarkReport?
    ) -> Double? {
        let settings = options.interpolationSettings
        guard mode.performsInterpolation, !workloads.isEmpty,
              workloads.allSatisfy({ $0.frameMegapixels > 0 }),
              let sample = report?.interpolation.first(where: { $0.id == settings.engine.rawValue }),
              sample.status == .measured, sample.width > 0, sample.height > 0,
              let fps = sample.framesPerSecond, fps.isFinite, fps > 0 else { return nil }
        let factor = settings.isSlowMotion ? settings.slowMotionFactor : options.interpolationFactor
        let scale = mode.performsUpscale ? Double(options.scale) : 1
        let reference = Double(sample.width) * Double(sample.height)
        var seconds = 0.0
        for item in workloads {
            let ratio: Double
            if settings.requestedTargetFPS != nil {
                guard item.duration.isFinite, item.duration > 0 else { return nil }
                let inputFPS = Double(item.frameCount) / item.duration
                ratio = settings.effectiveTargetFPS(sourceFPS: inputFPS, interpolationFactor: factor) / inputFPS
            } else {
                ratio = Double(factor)
            }
            seconds += item.frameMegapixels * 1_000_000 * scale * scale / reference * ratio / fps
        }
        guard seconds > 0, Int(exactly: seconds.rounded()) != nil else { return nil }
        return seconds
    }
}

extension EngineBenchmarkReport {
    /// Re-evaluate examples from the loaded table using the same lookup and
    /// estimates as the inspector. These examples are never persisted.
    package func exampleEstimates() -> [String: Double] {
        let calibration = AIUpscaleCalibrationStore(defaults: nil)
        calibration.apply(self)
        let options = ProcessingOptions(scale: 2, model: .photoFast)
        let video = [VideoWorkload(frameCount: 300, width: 1280, height: 720, duration: 10)]
        var examples: [String: Double] = [:]
        if let photo = ImageUpscaleEstimate.summary(for: [ImageWorkload(width: 6048, height: 4032)],
            options: options, measured: calibration.secondsPerInputMegapixel), photo.isMeasuredOnThisMac {
            examples["photoFast2x6048x4032"] = photo.seconds
        }
        if let movie = VideoUpscaleEstimate.summary(for: video, options: options,
            measured: calibration.secondsPerInputMegapixel), movie.isMeasuredOnThisMac {
            examples["photoFast2x720p300Frames"] = movie.seconds
        }
        for engine in InterpolationEngine.allCases {
            var recipe = options
            recipe.interpolationSettings.engine = engine
            recipe.interpolationFactor = 2
            examples[engine.rawValue + "2x720p300Frames"] = VideoUpscaleEstimate.interpolationSeconds(
                for: video, mode: .videoInterpolate, options: recipe, report: calibration.benchmarkReport
            )
        }
        return examples
    }

    package func displayJSON() throws -> Data {
        var object = try JSONSerialization.jsonObject(with: json()) as? [String: Any] ?? [:]
        object["estimatesSeconds"] = exampleEstimates()
        object["calibrationSaved"] = canSave
        return try JSONSerialization.data(withJSONObject: object, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
    }
}
