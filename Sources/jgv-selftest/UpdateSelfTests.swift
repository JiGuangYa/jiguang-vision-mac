import CryptoKit
import Foundation
import JiGuangVisionCore
import os

extension SelfTest {
    static func runUpdateTests(into failures: inout [String]) {
        runUpdatePromptTests(into: &failures)
        runUpdateReleaseNotesTests(into: &failures)
        runUpdateProgressTests(into: &failures)
        runUpdateDownloadPolicyTests(into: &failures)
        runUpdateMeterTests(into: &failures)
        runUpdateRetryTests(into: &failures)
        runUpdateResponseTests(into: &failures)
        do {
            let json = """
            {"version":"1.6.0","build":113,"minimumSystemVersion":"13.0",
             "archive":"JiGuang-Vision-1.6.0-113.zip","length":123,"signature":"c2ln","notes":"更新说明"}
            """
            let decoded = try JSONDecoder().decode(UpdateManifest.self, from: Data(json.utf8))
            check(decoded.build == 113 && decoded.length == 123 && decoded.notes == "更新说明"
                  && decoded.archiveURL(relativeTo: UpdateConfiguration.feedURL)?.absoluteString
                    == "https://apps.jiguang.fun/updates/vision/JiGuang-Vision-1.6.0-113.zip",
                  "更新清单解码并将 ZIP 定位到同级目录", into: &failures)
            for archive in ["", "../other.zip", "sub/app.zip", "/app.zip", ".hidden.zip", "app.dmg"] {
                check(updateManifest(archive: archive).archiveURL(relativeTo: UpdateConfiguration.feedURL) == nil,
                      "更新清单拒绝文件名：\(archive)", into: &failures)
            }
            let withoutNotes = try JSONDecoder().decode(UpdateManifest.self, from: Data(json.replacingOccurrences(of: ",\"notes\":\"更新说明\"", with: "").utf8))
            check(withoutNotes.notes == nil, "更新说明可以省略", into: &failures)
            check(decoded.runsOnThisSystem && updateManifest(system: "10").runsOnThisSystem,
                  "更新最低系统版本接受已支持系统", into: &failures)
            for system in ["99.0", "next", "", "13..0", "-1", "13.0.0.1"] {
                check(!updateManifest(system: system).runsOnThisSystem,
                      "更新最低系统版本拒绝：\(system)", into: &failures)
            }

            let key = Curve25519.Signing.PrivateKey()
            let publicKey = key.publicKey.rawRepresentation.base64EncodedString()
            let data = Data("archive".utf8)
            let signature = try key.signature(for: data).base64EncodedString()
            check(UpdateInstaller.isValidSignature(signature, of: data, publicKey: publicKey),
                  "更新签名接受正确密钥和内容", into: &failures)
            check(!UpdateInstaller.isValidSignature(signature, of: Data("archivE".utf8), publicKey: publicKey),
                  "更新签名拒绝篡改内容", into: &failures)
            let otherSignature = try Curve25519.Signing.PrivateKey().signature(for: data).base64EncodedString()
            check(!UpdateInstaller.isValidSignature(otherSignature, of: data, publicKey: publicKey)
                  && !UpdateInstaller.isValidSignature("not base64", of: data, publicKey: publicKey)
                  && !UpdateInstaller.isValidSignature(signature, of: data, publicKey: "invalid"),
                  "更新签名拒绝其他密钥与无效编码", into: &failures)
            check(UpdateInstaller.teamIdentifierMatches(nil, required: nil)
                  && UpdateInstaller.teamIdentifierMatches("TEAM", required: nil),
                  "临时签名不要求 Team ID", into: &failures)
            check(UpdateInstaller.teamIdentifierMatches("TEAM", required: "TEAM"),
                  "更新 Team ID 接受相同团队", into: &failures)
            check(!UpdateInstaller.teamIdentifierMatches("OTHER", required: "TEAM")
                  && !UpdateInstaller.teamIdentifierMatches(nil, required: "TEAM"),
                  "更新 Team ID 拒绝不同或缺失团队", into: &failures)

            let root = FileManager.default.temporaryDirectory.appendingPathComponent("jgv-update-\(UUID().uuidString)")
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: root) }
            let fixture = UpdateFixture(root: root, key: key)
            runGUISmokeRoutingTests(in: root, into: &failures)
            let (archive, manifest) = try fixture.makeUpdate(build: 113)
            let staged = try fixture.stage(archive, manifest)
            runUpdateSessionTests(ready: staged, into: &failures)
            let (newArchive, newManifest) = try fixture.makeUpdate(build: 114)
            let replacement = try fixture.stage(newArchive, newManifest)
            runUpdateGenerationTests(ready: staged, replacement: replacement, into: &failures)
            try checkUnpackCancellation(fixture, ready: staged, into: &failures)
            check(staged.manifest == manifest && staged.bundleURL.lastPathComponent == "JiGuang Vision.app",
                  "更新暂存接受签名有效的新应用", into: &failures)

            func rejects(_ name: String, _ operation: () throws -> Void) {
                do {
                    try operation()
                    check(false, name, into: &failures)
                } catch {
                    check(true, name, into: &failures)
                }
            }
            rejects("更新暂存拒绝不匹配的 Team ID") {
                _ = try fixture.stage(archive, manifest, team: "TEAM")
            }
            rejects("更新暂存拒绝长度不符") {
                _ = try fixture.stage(archive, UpdateManifest(
                    version: manifest.version, build: manifest.build, minimumSystemVersion: "13.0",
                    archive: manifest.archive, length: manifest.length + 1, signature: manifest.signature
                ))
            }
            var tampered = try Data(contentsOf: archive)
            tampered[tampered.count / 2] ^= 0xFF
            let tamperedArchive = root.appendingPathComponent("tampered.zip")
            try tampered.write(to: tamperedArchive)
            rejects("更新暂存拒绝篡改后的 ZIP 签名") { _ = try fixture.stage(tamperedArchive, manifest) }
            for (name, build, manifestBuild, identifier, signed) in [
                ("旧构建", 111, 111, UpdateFixture.bundleIdentifier, true),
                ("相同构建", 112, 112, UpdateFixture.bundleIdentifier, true),
                ("清单与实际构建不同", 113, 114, UpdateFixture.bundleIdentifier, true),
                ("其他应用", 113, 113, "com.example.Other", true),
                ("未签名应用", 113, 113, UpdateFixture.bundleIdentifier, false),
            ] {
                let (candidate, metadata) = try fixture.makeUpdate(
                    build: build, manifestBuild: manifestBuild, identifier: identifier, signed: signed
                )
                rejects("更新暂存拒绝\(name)") { _ = try fixture.stage(candidate, metadata) }
            }
            let emptyZIP = root.appendingPathComponent("empty.zip")
            let emptyDirectory = root.appendingPathComponent("not-an-app")
            try FileManager.default.createDirectory(at: emptyDirectory, withIntermediateDirectories: true)
            try Data("test".utf8).write(to: emptyDirectory.appendingPathComponent("file"))
            try UpdateFixture.run("/usr/bin/ditto", ["-c", "-k", "--keepParent", emptyDirectory.path, emptyZIP.path])
            rejects("更新暂存拒绝没有应用的 ZIP") {
                _ = try fixture.stage(emptyZIP, fixture.metadata(for: emptyZIP, build: 113))
            }
            let multiple = root.appendingPathComponent("multiple")
            try fixture.makeApp(at: multiple.appendingPathComponent("First.app"), build: "113")
            try fixture.makeApp(at: multiple.appendingPathComponent("Second.app"), build: "113")
            let multipleZIP = root.appendingPathComponent("multiple.zip")
            try UpdateFixture.run("/usr/bin/ditto", ["-c", "-k", multiple.path, multipleZIP.path])
            rejects("更新暂存拒绝多个顶层应用") {
                _ = try fixture.stage(multipleZIP, fixture.metadata(for: multipleZIP, build: 113))
            }

            try checkInstallTargets(fixture, archive: archive, manifest: manifest, into: &failures)
            let installed = root.appendingPathComponent("Applications/JiGuang Vision.app")
            try fixture.makeApp(at: installed, build: "112")
            try UpdateInstaller.install(staged, replacing: installed)
            let info = try PropertyListSerialization.propertyList(
                from: Data(contentsOf: installed.appendingPathComponent("Contents/Info.plist")), format: nil
            ) as? [String: Any]
            check(info?["CFBundleVersion"] as? String == "113"
                  && !FileManager.default.fileExists(atPath: staged.bundleURL.path)
                  && !FileManager.default.fileExists(atPath: UpdateInstaller.swapURL(for: installed).path),
                  "更新原子替换后新包就位并删除 swap 包", into: &failures)
            check(UpdateInstaller.swapURL(for: installed).lastPathComponent == ".JiGuang Vision.app.update"
                  && UpdateInstaller.canReplaceWithoutAuthorization(installed) && UpdateInstaller.canUpdate(installed),
                  "可写安装目录可直接更新，swap 名称正确", into: &failures)
            check(!UpdateInstaller.canUpdate(URL(fileURLWithPath: "/private/var/folders/xy/AppTranslocation/ABC/d/JiGuang Vision.app")),
                  "隔离运行的应用不能更新", into: &failures)
        } catch {
            check(false, "自动更新自检夹具失败：\(error.localizedDescription)", into: &failures)
        }
    }

    private static func checkUnpackCancellation(
        _ fixture: UpdateFixture, ready: StagedUpdate, into failures: inout [String]
    ) throws {
        let manager = FileManager.default
        let source = fixture.root.appendingPathComponent("extract-source")
        let target = fixture.root.appendingPathComponent("extract-staging")
        let archive = fixture.root.appendingPathComponent("extract.zip")
        try manager.createDirectory(at: source, withIntermediateDirectories: true)
        // Multiple entries make the start of actual ditto extraction observable
        // without a test-only delay or a substitute executable in the installer.
        for index in 0..<1024 {
            try Data([1]).write(to: source.appendingPathComponent("\(index)"))
        }
        try UpdateFixture.run("/usr/bin/ditto", ["-c", "-k", "--keepParent", source.path, archive.path])
        let manifest = try fixture.metadata(for: archive, build: 114)
        let publicKey = fixture.key.publicKey.rawRepresentation.base64EncodedString()
        let cancelled = OSAllocatedUnfairLock(initialState: false)
        let done = DispatchSemaphore(value: 0)
        let task = Task.detached {
            defer { done.signal() }
            do {
                _ = try UpdateInstaller.stage(
                    archive: archive, manifest: manifest, publicKey: publicKey, into: target,
                    bundleIdentifier: UpdateFixture.bundleIdentifier, currentBuild: 112, requiredTeamIdentifier: nil
                )
            } catch is CancellationError {
                cancelled.withLock { $0 = true }
            } catch {}
        }
        let unpacked = target.appendingPathComponent(source.lastPathComponent)
        let deadline = ContinuousClock.now + .seconds(10)
        while !manager.fileExists(atPath: unpacked.path), ContinuousClock.now < deadline {
            Thread.sleep(forTimeInterval: 0.002)
        }
        let started = manager.fileExists(atPath: unpacked.path)
        task.cancel()
        let finished = done.wait(timeout: .now() + .seconds(3)) == .success
        check(started && finished && cancelled.withLock { $0 } && !manager.fileExists(atPath: target.path)
              && manager.fileExists(atPath: ready.bundleURL.path),
              "签名通过后实际解压中取消，回收当前暂存目录且保留旧包", into: &failures)
    }

    private static func checkInstallTargets(
        _ fixture: UpdateFixture, archive: URL, manifest: UpdateManifest, into failures: inout [String]
    ) throws {
        let manager = FileManager.default
        let identifier = UpdateFixture.bundleIdentifier
        for (name, build, targetID, reason) in [
            ("更高构建", "114", identifier, "已安装更新的版本，无需更新"),
            ("相同构建", "113", identifier, "已安装相同版本，无需更新"),
            ("其他应用", "112", "com.example.Other", "应用标识不符"),
            ("构建号格式不同的其他应用", "1.2.3", "com.example.Other", "应用标识不符"),
            ("目标不存在", nil, identifier, "找不到要更新的应用"),
            ("构建号无效", "1.2.3", identifier, "无法读取目标应用的版本信息"),
        ] {
            let directory = fixture.root.appendingPathComponent(UUID().uuidString)
            let target = directory.appendingPathComponent("JiGuang Vision.app")
            try fixture.makeApp(at: target, build: "112")
            // Keep the original bundle loaded as in a running instance.
            let original = Bundle(url: target)
            _ = original?.infoDictionary
            let update = try fixture.stage(archive, manifest)
            try manager.removeItem(at: target)
            let targetCopy = directory.appendingPathComponent("target-copy")
            if let build {
                try fixture.makeApp(at: target, build: build, identifier: targetID)
                try manager.copyItem(at: target, to: targetCopy)
            }
            let stagedCopy = directory.appendingPathComponent("staged-copy")
            try manager.copyItem(at: update.bundleURL, to: stagedCopy)
            let result = withExtendedLifetime(original) {
                Result { try UpdateInstaller.install(update, replacing: target) }
            }
            let rejected: Bool
            if case .failure(let error as UpdateInstaller.UpdateError) = result {
                rejected = error.localizedDescription.contains(reason)
            } else {
                rejected = false
            }
            let unchanged = build == nil ? !manager.fileExists(atPath: target.path)
                : manager.contentsEqual(atPath: target.path, andPath: targetCopy.path)
            check(rejected && unchanged && manager.contentsEqual(atPath: update.bundleURL.path, andPath: stagedCopy.path),
                  "安装拒绝\(name)，说明原因并保留目标和暂存包", into: &failures)
        }

        let retry = try fixture.stage(archive, manifest)
        let swap = UpdateInstaller.swapURL(for: fixture.root.appendingPathComponent("Retry.app"))
        let retained = retry.readyAfterInstallFailure
        try manager.moveItem(at: retry.bundleURL, to: swap)
        try manager.removeItem(at: swap)
        check(retained == retry && retry.readyAfterInstallFailure == nil,
              "安装失败仅在暂存包已消耗时撤销就绪，允许重下同一构建", into: &failures)
    }

    private static func runUpdatePromptTests(into failures: inout [String]) {
        let available = updateManifest()
        let unsupported = updateManifest(system: "99.0")
        let prompt = UpdatePromptDecision.promptAvailable(available)
        typealias Scenario = (
            name: String, manifest: UpdateManifest, current: Int, ready: Int?, skipped: Int?, deferred: Int?,
            automatic: UpdatePromptDecision, manual: UpdatePromptDecision
        )
        let cases: [Scenario] = [
            ("系统不兼容", unsupported, 110, nil, nil, nil, .ignore, .upToDate),
            ("系统不兼容但有可用暂存包", unsupported, 110, 112, nil, nil, .ignore, .presentReady),
            ("清单等于当前版本", available, 113, nil, nil, nil, .ignore, .upToDate),
            ("清单低于当前版本且暂存包已过期", available, 114, 113, nil, nil, .ignore, .upToDate),
            ("暂存包等于当前版本", available, 113, 113, nil, nil, .ignore, .upToDate),
            ("清单过期但有更新的暂存包", available, 114, 115, nil, nil, .ignore, .presentReady),
            ("同版本已就绪", available, 110, 113, nil, nil, .ignore, .presentReady),
            ("更高版本已就绪", available, 110, 114, nil, nil, .ignore, .presentReady),
            ("首次发现", available, 110, nil, nil, nil, prompt, prompt),
            ("版本高于暂存包", available, 110, 112, nil, nil, prompt, prompt),
            ("已跳过", available, 110, nil, 113, nil, .ignore, prompt),
            ("本次已推迟", available, 110, 112, nil, 113, .ignore, prompt),
            ("跳过或推迟其他版本", available, 110, nil, 112, 114, prompt, prompt),
        ]
        for scenario in cases {
            for manual in [false, true] {
                let result = UpdatePromptDecision.decide(
                    manifest: scenario.manifest, currentBuild: scenario.current, readyBuild: scenario.ready,
                    skippedBuild: scenario.skipped, deferredBuild: scenario.deferred, userInitiated: manual
                )
                check(result == (manual ? scenario.manual : scenario.automatic),
                      "\(manual ? "手动" : "自动")检查更新：\(scenario.name)", into: &failures)
            }
        }
    }

    private static func runUpdateReleaseNotesTests(into failures: inout [String]) {
        let manifest = UpdateManifest(
            version: "1.11.0", build: 238, minimumSystemVersion: "13.0", archive: "app.zip", length: 1,
            signature: "", notes: " \n\tJiGUANG Vision 1.11.0  \r\n\r\n  改进体验  \n-  照片\n \n\n * 视频\n• 预览 \n"
        )
        let notes = UpdateReleaseNotes(manifest: manifest)
        check(notes.items == [.paragraph("改进体验"), .bullet("照片"), .bullet("视频"), .bullet("预览")],
              "更新说明移除重复标题、空行和多余空白，识别三种列表标记", into: &failures)
        check(notes.plainText == "改进体验\n• 照片\n• 视频\n• 预览",
              "更新说明生成紧凑的纯文本摘要", into: &failures)
        func parse(_ notes: String?) -> [UpdateReleaseNotes.Item] {
            UpdateReleaseNotes(notes: notes, version: "1.11.0").items
        }
        check(parse("  V1.11.0  \n - 修复闪退") == [.bullet("修复闪退")],
              "更新说明忽略纯版本标题的大小写", into: &failures)
        check(parse("JiGuang Vision 1.11.0 新功能\nv1.11.0\n-正文")
              == [.paragraph("JiGuang Vision 1.11.0 新功能"), .paragraph("v1.11.0"), .paragraph("-正文")],
              "更新说明保留有实际内容的标题、非首行版本与普通连字符", into: &failures)
        check(parse("v1.10.0") == [.paragraph("v1.10.0")], "更新说明保留其他版本标题", into: &failures)
        for empty in [nil, "", " \n\n\t", "v1.11.0\n", " JiGuang Vision 1.11.0 \r\n"] {
            check(parse(empty) == [.paragraph("包含功能改进与问题修复。")],
                  "更新说明为空或仅有标题时提供默认内容", into: &failures)
        }
    }

    private static func runUpdateProgressTests(into failures: inout [String]) {
        let progress = UpdateDownloadProgress(bytesWritten: 42_500_000, expectedBytes: 171_600_000, manifestLength: 1)
        check(progress.totalBytes == 171_600_000 && progress.fraction == 42.5 / 171.6
              && progress.percentageText == "25%" && progress.retryMessage == nil,
              "下载进度优先使用响应长度并四舍五入显示百分比", into: &failures)
        check(progress.byteCountText == "42.5 MB / 171.6 MB", "下载进度按文件大小显示已下载与总量", into: &failures)
        for expected: Int64? in [nil, -1, 0] {
            let fallback = UpdateDownloadProgress(bytesWritten: 5, expectedBytes: expected, manifestLength: 10)
            check(fallback.totalBytes == 10 && fallback.fraction == 0.5,
                  "下载响应长度缺失或无效时使用清单长度", into: &failures)
            let unknown = UpdateDownloadProgress(bytesWritten: 5, expectedBytes: expected, manifestLength: expected)
            check(unknown.totalBytes == nil && unknown.fraction == nil && unknown.percentageText == nil
                  && unknown.byteCountText == UpdateDownloadProgress.formattedBytes(5),
                  "无法确定总量时仅显示已下载字节数", into: &failures)
        }
        for (written, fraction) in [(Int64.min, 0.0), (0, 0.0), (10, 1.0), (Int64.max, 1.0)] {
            let value = UpdateDownloadProgress(bytesWritten: written, expectedBytes: 10)
            check(value.fraction == fraction && value.percentageText == (fraction == 0 ? "0%" : "100%"),
                  "下载进度限制在零到百分之百：\(written)", into: &failures)
        }
        let waiting = UpdateDownloadProgress(bytesWritten: 5, expectedBytes: 10, retryAttempt: 2, retryDelaySeconds: 5)
        check(waiting.fraction == 0.5 && waiting.retryMessage == "网络中断，将在 5 秒后自动重试（第 2/4 次）…",
              "下载重试保留进度并说明等待时间和下次尝试序号", into: &failures)
        check(UpdateDownloadProgress(bytesWritten: 0, retryAttempt: 2).retryMessage == nil
              && UpdateDownloadProgress(bytesWritten: 0, retryDelaySeconds: 5).retryMessage == nil,
              "重试信息不全时不显示等待提示", into: &failures)
    }

    private static func runUpdateDownloadPolicyTests(into failures: inout [String]) {
        let retryableCodes: [URLError.Code] = [
            .networkConnectionLost, .timedOut, .notConnectedToInternet,
            .cannotConnectToHost, .cannotFindHost, .dnsLookupFailed, .secureConnectionFailed,
        ]
        for code in retryableCodes {
            check(UpdateDownloadPolicy.isRetryable(URLError(code)),
                  "更新下载重试网络错误：\(code.rawValue)", into: &failures)
        }
        let nonRetryableCodes: [URLError.Code] = [
            .cancelled, .badServerResponse, .badURL, .unsupportedURL,
            .cannotCreateFile, .cannotWriteToFile, .cannotMoveFile, .serverCertificateUntrusted,
        ]
        for code in nonRetryableCodes {
            check(!UpdateDownloadPolicy.isRetryable(URLError(code)),
                  "更新下载不重试取消、响应或本地错误：\(code.rawValue)", into: &failures)
        }
        check(UpdateDownloadPolicy.isRetryable(NSError(domain: NSURLErrorDomain, code: URLError.networkConnectionLost.rawValue)),
              "更新下载识别桥接的网络错误", into: &failures)
        check(!UpdateDownloadPolicy.isRetryable(CancellationError())
              && !UpdateDownloadPolicy.isRetryable(CocoaError(.fileWriteNoPermission))
              && !UpdateDownloadPolicy.isRetryable(UpdateInstaller.UpdateError.invalidSignature),
              "更新下载不重试任务取消、文件写入或校验失败", into: &failures)

        let delays: [(Int, Duration?)] = [
            (-1, nil), (0, nil), (1, .seconds(5)), (2, .seconds(15)), (3, .seconds(45)), (4, nil), (5, nil),
        ]
        for (attempt, delay) in delays {
            check(UpdateDownloadPolicy.retryDelay(afterAttempt: attempt) == delay,
                  "更新下载第 \(attempt) 次失败的退避时间与停止条件", into: &failures)
        }
        for (statusCode, initial, resumed) in [
            (200, true, true), (206, false, true), (204, false, false),
            (301, false, false), (404, false, false), (416, false, false),
            (429, false, false), (500, false, false),
        ] {
            check(UpdateDownloadPolicy.acceptsStatusCode(statusCode, resuming: false) == initial,
                  "更新清单与首次下载的 HTTP 状态：\(statusCode)", into: &failures)
            check(UpdateDownloadPolicy.acceptsStatusCode(statusCode, resuming: true) == resumed,
                  "更新续传的 HTTP 状态：\(statusCode)", into: &failures)
        }
    }

    private static func updateManifest(archive: String = "JiGuang-Vision.zip", system: String = "13.0") -> UpdateManifest {
        UpdateManifest(version: "1.6.0", build: 113, minimumSystemVersion: system, archive: archive, length: 1, signature: "")
    }
}

private struct UpdateFixture {
    static let bundleIdentifier = "com.jiguang.visionmac"
    let root: URL
    let key: Curve25519.Signing.PrivateKey

    func stage(_ archive: URL, _ manifest: UpdateManifest, team: String? = nil) throws -> StagedUpdate {
        try UpdateInstaller.stage(
            archive: archive, manifest: manifest, publicKey: key.publicKey.rawRepresentation.base64EncodedString(),
            into: root.appendingPathComponent("staged-\(UUID().uuidString)"),
            bundleIdentifier: Self.bundleIdentifier, currentBuild: 112, requiredTeamIdentifier: team
        )
    }

    func makeUpdate(build: Int, manifestBuild: Int? = nil, identifier: String = Self.bundleIdentifier, signed: Bool = true) throws -> (URL, UpdateManifest) {
        let source = root.appendingPathComponent("build-\(UUID().uuidString)/JiGuang Vision.app")
        try makeApp(at: source, build: String(build), identifier: identifier, signed: signed)
        let archive = root.appendingPathComponent("JiGuang-Vision-\(UUID().uuidString).zip")
        try Self.run("/usr/bin/ditto", ["-c", "-k", "--keepParent", source.path, archive.path])
        return (archive, try metadata(for: archive, build: manifestBuild ?? build))
    }

    func metadata(for archive: URL, build: Int) throws -> UpdateManifest {
        let data = try Data(contentsOf: archive)
        return UpdateManifest(version: "1.6.0", build: build, minimumSystemVersion: "13.0",
                              archive: archive.lastPathComponent, length: Int64(data.count),
                              signature: try key.signature(for: data).base64EncodedString())
    }

    func makeApp(at url: URL, build: String, identifier: String = Self.bundleIdentifier, signed: Bool = true) throws {
        let macOS = url.appendingPathComponent("Contents/MacOS")
        try FileManager.default.createDirectory(at: macOS, withIntermediateDirectories: true)
        let executable = macOS.appendingPathComponent("JiGuangVisionMac")
        try FileManager.default.copyItem(atPath: "/usr/bin/true", toPath: executable.path)
        let info: [String: Any] = [
            "CFBundleExecutable": "JiGuangVisionMac", "CFBundleIdentifier": identifier,
            "CFBundlePackageType": "APPL", "CFBundleVersion": build, "CFBundleShortVersionString": "1.6.0"
        ]
        try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0)
            .write(to: url.appendingPathComponent("Contents/Info.plist"))
        if signed { try Self.run("/usr/bin/codesign", ["--force", "--sign", "-", url.path]) }
        else { try Self.run("/usr/bin/codesign", ["--remove-signature", executable.path]) }
    }

    static func run(_ executable: String, _ arguments: [String]) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            throw NSError(domain: "UpdateSelfTests", code: Int(process.terminationStatus),
                          userInfo: [NSLocalizedDescriptionKey: "夹具命令失败：\(executable)"])
        }
    }
}
