import Foundation
import JiGuangVisionCore

extension SelfTest {
    static func runUpdateSessionTests(ready: StagedUpdate, into failures: inout [String]) {
        let offer = UpdateManifest(version: "2.0", build: ready.manifest.build + 1, minimumSystemVersion: "13.0",
                                   archive: "new.zip", length: 8_000_000, signature: "")
        var state = UpdateSessionState()
        check(state.manualCheck(skippedBuild: nil) == .check && state.phase == .checking
              && state.manualCheck(skippedBuild: nil) == .showCurrent, "手动检查复用在途请求", into: &failures)
        state.close(ready: nil)
        check(state.phase == .idle && state.beginDownload() == nil && !state.cancelDownload(),
              "关闭检查恢复空闲，拒绝越级开始和取消下载", into: &failures)
        state.phase = .available(offer)
        let skipped = state.skip(ready: nil)
        state.close(ready: nil)
        check(skipped == offer.build && state.phase == .idle && state.isBannerDismissed
              && state.manualCheck(skippedBuild: skipped) == .check && state.phase == .checking,
              "跳过版本隐藏横幅，手动检查重新请求清单", into: &failures)
        state.phase = .available(offer)
        let skippedWithReady = state.skip(ready: ready)
        state.close(ready: ready)
        check(skippedWithReady == offer.build && state.phase == .ready(ready)
              && state.manualCheck(skippedBuild: skippedWithReady) == .check && state.phase == .checking,
              "已暂存的旧包不会挡住手动重新检查跳过的新版本", into: &failures)
        state.close(ready: ready)
        check(state.manualCheck(skippedBuild: nil) == .showCurrent && state.phase == .ready(ready),
              "取消检查后仍可打开已验签的暂存包", into: &failures)
        state.phase = .available(offer)
        state.close(ready: ready)
        check(state.deferredBuild == offer.build && !state.isBannerDismissed
              && state.manualCheck(skippedBuild: skipped) == .showCurrent && state.phase == .available(offer),
              "稍后可经横幅直接重开，不覆盖新版清单", into: &failures)
        check(state.beginDownload()?.manifest == offer && state.isActivelyUpdating && state.beginDownload() == nil,
              "立即更新只创建一个下载", into: &failures)
        for ongoing: UpdateSessionState.Phase in [
            .downloading(offer, UpdateDownloadProgress(bytesWritten: 4_000_000, manifestLength: offer.length)),
            .downloading(offer, UpdateDownloadProgress(bytesWritten: 4_000_000, manifestLength: offer.length,
                                                      retryAttempt: 2, retryDelaySeconds: 3)),
            .preparing(offer),
        ] {
            state.phase = ongoing
            state.close(ready: ready)
            check(state.isActivelyUpdating && state.skip(ready: ready) == nil
                  && state.manualCheck(skippedBuild: skipped) == .showCurrent && state.phase == ongoing,
                  "关闭下载、重试倒计时或准备窗口只转后台，重开不丢进度", into: &failures)
            let cancelled = state.cancelDownload()
            state.close(ready: ready)
            check(cancelled && !state.cancelDownload() && state.phase == .available(offer) && !state.isActivelyUpdating
                  && !state.isBannerDismissed && state.deferredBuild == offer.build,
                  "取消后保留当前版本横幅，重复取消无效", into: &failures)
            check(state.manualCheck(skippedBuild: nil) == .showCurrent && state.beginDownload()?.manifest == offer
                  && state.phase == .downloading(offer, UpdateDownloadProgress(bytesWritten: 0, manifestLength: offer.length)),
                  "取消后重开并从零下载，不沿用旧尝试的字节与倒计时", into: &failures)
        }
        state.phase = .failed(manifest: offer, message: "校验失败")
        state.close(ready: ready)
        check(state.phase == .ready(ready) && !state.isActivelyUpdating, "新版失败后旧暂存包仍就绪", into: &failures)
        state.phase = .installing(ready)
        state.close(ready: ready)
        check(!state.cancelDownload() && state.isActivelyUpdating && state.phase == .installing(ready),
              "关闭窗口和取消下载不能中途撤销安装", into: &failures)
    }

    static func runUpdateGenerationTests(
        ready: StagedUpdate, replacement: StagedUpdate, into failures: inout [String]
    ) {
        var state = UpdateSessionState()
        let manifest = replacement.manifest
        let progress = UpdateDownloadProgress(bytesWritten: 100, manifestLength: manifest.length)
        state.phase = .available(manifest)
        guard let first = state.beginDownload(), state.report(progress, for: first), state.prepare(first),
              state.cancelDownload(), let second = state.beginDownload() else {
            check(false, "生成独立的两次同版本更新请求", into: &failures)
            return
        }
        let reset = state.phase
        check(first != second && !state.report(progress, for: first) && !state.prepare(first)
              && !state.fail(first, message: "迟到的错误") && !state.finish(replacement, for: first)
              && state.phase == reset, "同一版本取消后立即重开，迟到的进度、完成和失败均失效", into: &failures)
        check(state.prepare(second) && !state.report(progress, for: second) && !state.finish(ready, for: second)
              && !state.finish(replacement, for: first) && state.phase == .preparing(manifest),
              "准备中不接受进度倒退、异版暂存包和上一代的验签结果", into: &failures)
        check(state.fail(second, message: "校验失败") && !state.finish(replacement, for: second),
              "失败后不再接受同代的完成事件", into: &failures)
        state.close(ready: ready)
        check(state.phase == .ready(ready) && !state.isBannerDismissed
              && FileManager.default.fileExists(atPath: ready.bundleURL.path),
              "关闭失败窗口仍能访问先前真实验签的更新包", into: &failures)
        state.phase = .available(manifest)
        guard let third = state.beginDownload() else {
            check(false, "失败后重试创建新请求", into: &failures)
            return
        }
        check(!state.finish(replacement, for: third) && state.prepare(third) && state.finish(replacement, for: third)
              && !state.fail(second, message: "旧请求失败") && !state.cancelDownload()
              && state.phase == .ready(replacement), "只接受当前代准备后的暂存结果且仅结算一次", into: &failures)
    }

    static func runUpdateMeterTests(into failures: inout [String]) {
        var meter = UpdateDownloadMeter()
        let start = ContinuousClock.now
        func sample(_ count: Int64, _ seconds: Double, total: Int64 = 12_000_000) -> UpdateDownloadProgress {
            meter.sample(bytes: count, expected: -1, manifestLength: total, now: start.advanced(by: .seconds(seconds)))
        }
        let first = sample(4_000_000, 0)
        let early = sample(4_500_000, 0.25)
        let measured = sample(6_000_000, 1)
        check(first.remainingSeconds == nil && early.remainingSeconds == nil
              && measured.transferText(at: start + .seconds(1)) == "2.00 MB/s · 预计还需 3 秒",
              "下载按实际增量采样，不把续传偏移或首包计入速度", into: &failures)
        check(measured.transferText(at: start + .seconds(5)) == nil && sample(7_000_000, 3601).remainingSeconds == nil,
              "断网和睡眠后不显示过期的速度与剩余时间", into: &failures)
        let resumed = sample(7_750_000, 3602)
        check(resumed.remainingSeconds == 6 && sample(10, 3602.1).remainingSeconds == nil,
              "唤醒重新估算向上取整，服务器回退全量时丢弃旧样本", into: &failures)
        let unknown = sample(1_000_010, 3603.1, total: 0)
        check(unknown.remainingSeconds == nil && unknown.transferText(at: start + .seconds(3604)) == "1.00 MB/s",
              "未知长度只显示速度，不虚构剩余时间", into: &failures)
        check(sample(12_000_000, 3604).remainingSeconds == nil, "下载完成移除速度与估时", into: &failures)
        var slow = UpdateDownloadMeter()
        _ = slow.sample(bytes: 0, expected: 100, manifestLength: 0, now: start)
        let tiny = slow.sample(bytes: 1, expected: 100, manifestLength: 0, now: start + .seconds(1))
        check(tiny.transferText(at: start + .seconds(1)) == "低于 0.01 MB/s · 预计还需 2 分钟",
              "慢速下载不显示零速", into: &failures)
        _ = sample(1_000_000, 3605)
        _ = sample(2_000_000, 3606)
        _ = sample(2_400_000, 3606.2)
        check(sample(2_100_000, 3606.3).remainingSeconds == nil
              && sample(2_600_000, 3607.3).transferText(at: start + .seconds(3607.3)) == "0.50 MB/s · 预计还需 19 秒",
              "两个采样周期之间的字节回退也使旧速度失效", into: &failures)
        _ = sample(-1, 3607.4, total: .max)
        let huge = sample(1, 3609.4, total: .max)
        check(huge.remainingSeconds == nil && huge.transferText(at: start + .seconds(3609.4)) == "低于 0.01 MB/s",
              "异常长度或极慢下载的预计时长溢出时只显示速度", into: &failures)
    }

    static func runUpdateRetryTests(into failures: inout [String]) {
        let deadline = ContinuousClock.now + .seconds(45)
        for (offset, seconds) in [(-45.0, 45), (-2.1, 3), (-0.01, 1), (0, 0), (3600, 0)] {
            check(UpdateDownloadPolicy.secondsUntilRetry(deadline: deadline, now: deadline + .seconds(offset)) == seconds,
                  "网络重试按连续时钟截止，含睡眠跨过截止时间 \(offset)", into: &failures)
        }
        let data = Data([1, 2, 3])
        for metadata in [Data(), data] {
            let error = URLError(.networkConnectionLost, userInfo: [NSURLSessionDownloadTaskResumeData: metadata])
            let retry = UpdateDownloadPolicy.retry(after: error, attempt: 1, resuming: false, status: 200)
            check(retry?.delay == .seconds(5) && retry?.resumeData == (metadata.isEmpty ? nil : data),
                  "网络中断只采用非空的系统续传数据", into: &failures)
        }
        let bad = URLError(.badServerResponse)
        let partialError = URLError(.networkConnectionLost, userInfo: [NSURLSessionDownloadTaskResumeData: data])
        let rejected = UpdateDownloadPolicy.retry(after: partialError, attempt: 2, resuming: true, status: 416)
        check(rejected?.delay == .seconds(15) && rejected?.resumeData == nil
              && UpdateDownloadPolicy.retry(after: partialError, attempt: 2, resuming: false, status: 206) == nil
              && UpdateDownloadPolicy.retry(after: partialError, attempt: 2, resuming: true, status: 404) == nil,
              "异常响应体断流也不使用错误页续传数据", into: &failures)
        let reset = UpdateDownloadPolicy.retry(after: bad, attempt: 2, resuming: true, status: 416)
        check(reset?.delay == .seconds(15) && reset?.resumeData == nil
              && UpdateDownloadPolicy.retry(after: bad, attempt: 2, resuming: false, status: 416) == nil
              && UpdateDownloadPolicy.retry(after: bad, attempt: 2, resuming: true, status: 404) == nil
              && UpdateDownloadPolicy.retry(after: bad, attempt: 4, resuming: true, status: 416) == nil
              && UpdateDownloadPolicy.retry(after: URLError(.cancelled), attempt: 2, resuming: true, status: 416) == nil,
              "续传区间失效仅在重试预算内从头下载，不接受错误响应或重试用户取消", into: &failures)
    }

    static func runUpdateResponseTests(into failures: inout [String]) {
        let feed = UpdateConfiguration.feedURL
        func validFeed(version: String = "1.12.1", length: Int64 = 100, archive: String = "app.zip",
                       system: String = "13.0", notes: String? = nil) -> Bool {
            let manifest = UpdateManifest(version: version, build: 251, minimumSystemVersion: system,
                                          archive: archive, length: length, signature: "", notes: notes)
            guard let data = try? JSONEncoder().encode(manifest) else { return false }
            return (try? UpdateManifest.decodeFeed(data, relativeTo: feed)) == manifest
        }
        check(validFeed() && validFeed(system: "99.0") && !validFeed(version: " ")
              && !validFeed(version: "1.13\n伪造行") && !validFeed(system: "13..0")
              && !validFeed(length: 0) && !validFeed(length: .min)
              && !validFeed(archive: "../app.zip") && !validFeed(archive: "sub\\app.zip")
              && !validFeed(notes: String(repeating: "x", count: UpdateManifest.maximumFeedBytes)),
              "清单拒绝越界、异常字段和跨目录归档，保留合法的不兼容系统提示判定", into: &failures)
        func offset(_ status: Int, _ range: String?, _ requested: String? = nil, resuming: Bool = true) -> Int64? {
            guard let response = HTTPURLResponse(
                url: feed, statusCode: status, httpVersion: "HTTP/1.1",
                headerFields: range.map { ["Content-Range": $0] }
            ) else { return nil }
            return try? UpdateDownloadPolicy.archiveOffset(
                response: response, resuming: resuming, manifestLength: 100, requestedRange: requested
            )
        }
        check(offset(200, nil) == 0 && offset(200, nil, "bytes=25-") == 0
              && offset(206, "bytes 25-99/100", "bytes=25-") == 25
              && offset(206, "bytes 25-99/*") == 25
              && offset(200, "bytes 25-99/100") == nil && offset(206, "bytes 25-99/100", resuming: false) == nil,
              "只有真实后缀响应可计入断点，忽略 Range 的完整 200 从零计速", into: &failures)
        for range in [nil, "bytes 0-99/100", "bytes 25-98/100", "bytes 25-99/101", "bytes 26-99/100",
                      "bytes 18446744073709551615-99/100", "bytes -1-99/100", "items 25-99/100"] {
            check(offset(206, range, "bytes=25-") == nil, "拒绝异常续传区间 \(range ?? "缺失")", into: &failures)
        }
    }

    static func runGUISmokeRoutingTests(in root: URL, into failures: inout [String]) {
        let presets = ProcessingPresetStore(fileURL: root.appendingPathComponent("presets.json"))
        guard let fast = presets.preset(named: "照片 2× 极速") else {
            check(false, "找不到照片 2× 极速预设", into: &failures)
            return
        }
        let options = fast.applying(to: ProcessingOptions(scale: 4, model: .general))
        let photos = [ImageWorkload(width: 6048, height: 4032)]
        let original = ImageUpscaleEstimate.summary(for: photos, options: ProcessingOptions(), measured: { _ in nil })
        let estimate = ImageUpscaleEstimate.summary(for: photos, options: options, measured: { _ in nil })
        check(fast.mode == .imageUpscale && options.scale == 2 && options.model == .photoFast
              && options.model.coreMLModelName(forInferenceScale: options.scale) == "span-photo-x2"
              && original?.suggestsFastModel == true && estimate?.suggestsFastModel == false
              && original?.fastModelSeconds == estimate?.seconds && estimate?.inputMegapixels == 24.385536,
              "GUI 大图估时建议与照片 2× 极速预设对应同一 SPAN 模型和耗时", into: &failures)
    }
}
