#!/bin/bash
set -euo pipefail

script_dir="$(cd "$(dirname "$0")" && pwd)"
project_dir="$(cd "$script_dir/.." && pwd)"
app_path="${JGV_UI_TEST_APP:-${1:-$project_dir/dist/JiGuang Vision Mac.app}}"
app_executable=""
current_uid="$(id -u)"
test_home=""
test_token=""
pid_file=""
fixture_good=""
fixture_broken=""
fixture_repair=""
isolated_home=""
isolated_tmp=""
isolated_cache=""
isolated_config=""
isolated_data=""

fail() {
  echo "界面冒烟测试失败：$1" >&2
  exit 1
}

owns_test_process() {
  local candidate_pid="$1"
  local process_uid
  local process_command

  [[ "$candidate_pid" =~ ^[0-9]+$ ]] || return 1
  (( candidate_pid > 1 )) || return 1
  process_uid="$(ps -p "$candidate_pid" -o uid= 2>/dev/null | tr -d '[:space:]')"
  process_command="$(ps -p "$candidate_pid" -o command= 2>/dev/null || true)"
  [[ "$process_uid" == "$current_uid" ]] || return 1
  [[ "$process_command" == "$app_executable"* ]] || return 1
  [[ "$process_command" == *"--jgv-ui-smoke-token=$test_token"* ]]
}

terminate_test_process() {
  local candidate_pid="$1"

  owns_test_process "$candidate_pid" || return 0
  kill -TERM "$candidate_pid" 2>/dev/null || true
  for _ in {1..30}; do
    owns_test_process "$candidate_pid" || return 0
    sleep 0.1
  done
  if owns_test_process "$candidate_pid"; then
    kill -KILL "$candidate_pid" 2>/dev/null || true
  fi
  for _ in {1..20}; do
    owns_test_process "$candidate_pid" || return 0
    sleep 0.05
  done
  return 1
}

cleanup() {
  local exit_status="$?"
  local candidate_pid=""
  local scan_attempts=3
  local scanned_pid=""

  if [[ -n "$pid_file" && -f "$pid_file" ]]; then
    candidate_pid="$(tr -d '[:space:]' < "$pid_file")"
  fi
  if [[ -n "$candidate_pid" ]] && owns_test_process "$candidate_pid"; then
    terminate_test_process "$candidate_pid" || true
  else
    # No live recorded PID means a replacement process may still be crossing
    # the LaunchServices boundary. Preserve the original bounded discovery
    # window instead of treating a stale PID file as proof that cleanup ended.
    scan_attempts=30
  fi

  # The recorded process may already have exited while a LaunchServices retry
  # is still starting. Always scan by the UID + executable + random token
  # triple so a dead original PID never suppresses cleanup of a test-owned
  # replacement instance.
  if [[ -n "$test_token" ]]; then
    for ((attempt = 1; attempt <= scan_attempts; attempt += 1)); do
      candidate_pid=""
      while read -r scanned_pid; do
        if owns_test_process "$scanned_pid"; then
          candidate_pid="$scanned_pid"
          terminate_test_process "$scanned_pid" || true
        fi
      done < <(pgrep -x -U "$current_uid" JiGuangVisionMac || true)
      if [[ -z "$candidate_pid" && "$attempt" -lt "$scan_attempts" ]]; then
        sleep 0.1
      fi
    done
  fi

  if [[ "$exit_status" != "0" && "${JGV_UI_SMOKE_KEEP_FAILURE:-0}" == "1" ]]; then
    echo "已保留失败现场：$test_home" >&2
    return
  fi

  case "$test_home" in
    /tmp/jgv-ui-smoke-home.*)
      [[ -d "$test_home" ]] && rm -rf -- "$test_home"
      ;;
  esac
}
trap cleanup EXIT

[[ -d "$app_path" ]] || fail "找不到应用：$app_path（请先运行 ./scripts/build-app.sh）"
app_path="$(cd "$app_path" && pwd -P)"
app_executable="$app_path/Contents/MacOS/JiGuangVisionMac"
[[ -x "$app_executable" ]] || fail "应用主程序不可执行：$app_path"

if pgrep -x -U "$current_uid" JiGuangVisionMac >/dev/null; then
  fail "检测到 JiGuang Vision Mac 已在运行；为避免干扰当前任务，请退出应用后重试"
fi

test_home="$(mktemp -d /tmp/jgv-ui-smoke-home.XXXXXX)"
test_token="$(uuidgen)"
pid_file="$test_home/test-app.pid"
fixture_dir="$test_home/fixtures"
fixture_good="$fixture_dir/good.png"
fixture_broken="$fixture_dir/broken.png"
fixture_repair="$fixture_dir/repaired-source.png"
fixture_ffmpeg="$app_path/Contents/Resources/tools/ffmpeg"
isolated_home="$test_home/home"
isolated_tmp="$test_home/tmp"
isolated_cache="$test_home/cache"
isolated_config="$test_home/config"
isolated_data="$test_home/data"

[[ -x "$fixture_ffmpeg" ]] || fail "打包应用缺少可执行 FFmpeg，无法创建隔离 GUI 回归夹具"
mkdir -p \
  "$fixture_dir" \
  "$isolated_home" \
  "$isolated_tmp" \
  "$isolated_cache" \
  "$isolated_config" \
  "$isolated_data"
HOME="$isolated_home" \
TMPDIR="$isolated_tmp/" \
XDG_CACHE_HOME="$isolated_cache" \
XDG_CONFIG_HOME="$isolated_config" \
XDG_DATA_HOME="$isolated_data" \
CFFIXED_USER_HOME="$isolated_home" \
"$fixture_ffmpeg" -hide_banner -loglevel error -y \
  -f lavfi -i "testsrc2=size=24x20:rate=1" -frames:v 1 "$fixture_good"
cp "$fixture_good" "$fixture_repair"
printf 'not a png' > "$fixture_broken"

HOME="$isolated_home" \
TMPDIR="$isolated_tmp/" \
XDG_CACHE_HOME="$isolated_cache" \
XDG_CONFIG_HOME="$isolated_config" \
XDG_DATA_HOME="$isolated_data" \
CFFIXED_USER_HOME="$isolated_home" \
JGV_UI_TEST_APP_PATH="$app_path" \
JGV_UI_TEST_HOME="$test_home" \
JGV_UI_TEST_TOKEN="$test_token" \
JGV_UI_TEST_PID_FILE="$pid_file" \
JGV_UI_TEST_GOOD_INPUT="$fixture_good" \
JGV_UI_TEST_BROKEN_INPUT="$fixture_broken" \
JGV_UI_TEST_REPAIR_INPUT="$fixture_repair" \
JGV_UI_TEST_ISOLATED_HOME="$isolated_home" \
JGV_UI_TEST_TMP_DIR="$isolated_tmp" \
JGV_UI_TEST_CACHE_DIR="$isolated_cache" \
JGV_UI_TEST_CONFIG_DIR="$isolated_config" \
JGV_UI_TEST_DATA_DIR="$isolated_data" \
swift - <<'SWIFT'
import AppKit
import ApplicationServices
import Darwin
import ImageIO

enum SmokeFailure: Error, CustomStringConvertible {
    case message(String)

    var description: String {
        switch self {
        case .message(let message): message
        }
    }
}

func terminate(_ application: NSRunningApplication) -> Bool {
    guard !application.isTerminated else { return true }
    _ = application.terminate()
    var deadline = Date().addingTimeInterval(3)
    while !application.isTerminated && Date() < deadline {
        RunLoop.current.run(until: Date().addingTimeInterval(0.05))
    }
    guard !application.isTerminated else { return true }

    _ = application.forceTerminate()
    deadline = Date().addingTimeInterval(2)
    while !application.isTerminated && Date() < deadline {
        RunLoop.current.run(until: Date().addingTimeInterval(0.05))
    }
    return application.isTerminated
}

func attribute(_ element: AXUIElement, _ name: CFString) -> AnyObject? {
    var value: CFTypeRef?
    guard AXUIElementCopyAttributeValue(element, name, &value) == .success else { return nil }
    return value
}

func accessibleName(_ element: AXUIElement) -> String? {
    (attribute(element, kAXDescriptionAttribute as CFString) as? String)
        ?? (attribute(element, kAXTitleAttribute as CFString) as? String)
        ?? (attribute(element, kAXValueAttribute as CFString) as? String)
}

func containsAccessibleText(_ element: AXUIElement, _ expected: String) -> Bool {
    let values = [
        attribute(element, kAXDescriptionAttribute as CFString) as? String,
        attribute(element, kAXTitleAttribute as CFString) as? String,
        attribute(element, kAXValueAttribute as CFString) as? String,
    ].compactMap { $0 }
    if values.contains(where: { $0.contains(expected) }) { return true }
    guard let children = attribute(element, kAXChildrenAttribute as CFString) as? [AXUIElement] else {
        return false
    }
    return children.contains { containsAccessibleText($0, expected) }
}

func find(_ element: AXUIElement, identifier: String) -> AXUIElement? {
    if let value = attribute(element, kAXIdentifierAttribute as CFString) as? String,
       value == identifier {
        return element
    }
    guard let children = attribute(element, kAXChildrenAttribute as CFString) as? [AXUIElement] else {
        return nil
    }
    for child in children {
        if let match = find(child, identifier: identifier) { return match }
    }
    return nil
}

func count(_ element: AXUIElement, identifier: String) -> Int {
    var result = 0
    if let value = attribute(element, kAXIdentifierAttribute as CFString) as? String,
       value == identifier {
        result += 1
    }
    if let children = attribute(element, kAXChildrenAttribute as CFString) as? [AXUIElement] {
        for child in children {
            result += count(child, identifier: identifier)
        }
    }
    return result
}

func find(_ element: AXUIElement, role: String, name: String) -> AXUIElement? {
    if let actualRole = attribute(element, kAXRoleAttribute as CFString) as? String,
       actualRole == role,
       accessibleName(element) == name {
        return element
    }
    guard let children = attribute(element, kAXChildrenAttribute as CFString) as? [AXUIElement] else {
        return nil
    }
    for child in children {
        if let match = find(child, role: role, name: name) { return match }
    }
    return nil
}

func waitFor(
    _ description: String,
    application: NSRunningApplication,
    timeout: TimeInterval = 12,
    condition: () -> Bool
) throws {
    let deadline = Date().addingTimeInterval(timeout)
    repeat {
        guard !application.isTerminated else {
            throw SmokeFailure.message("应用在等待\(description)时意外退出")
        }
        if condition() { return }
        usleep(100_000)
    } while Date() < deadline
    throw SmokeFailure.message("等待\(description)超时")
}

func imageHasPixelSize(_ url: URL, width: Int, height: Int) -> Bool {
    guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
          let image = CGImageSourceCreateImageAtIndex(
            source,
            0,
            [kCGImageSourceShouldCacheImmediately: true] as CFDictionary
          ) else {
        return false
    }
    return image.width == width && image.height == height
}

func runSmokeTest() -> Int32 {
    guard AXIsProcessTrusted() else {
        fputs("界面冒烟测试失败：当前终端没有“辅助功能”权限，请在系统设置 → 隐私与安全性 → 辅助功能中授权后重试\n", stderr)
        return 1
    }

    let environment = ProcessInfo.processInfo.environment
    guard let appPath = environment["JGV_UI_TEST_APP_PATH"],
          let testHome = environment["JGV_UI_TEST_HOME"],
          let testToken = environment["JGV_UI_TEST_TOKEN"],
          let pidFile = environment["JGV_UI_TEST_PID_FILE"],
          let goodInputPath = environment["JGV_UI_TEST_GOOD_INPUT"],
          let brokenInputPath = environment["JGV_UI_TEST_BROKEN_INPUT"],
          let repairInputPath = environment["JGV_UI_TEST_REPAIR_INPUT"],
          let isolatedHome = environment["JGV_UI_TEST_ISOLATED_HOME"],
          let isolatedTmp = environment["JGV_UI_TEST_TMP_DIR"],
          let isolatedCache = environment["JGV_UI_TEST_CACHE_DIR"],
          let isolatedConfig = environment["JGV_UI_TEST_CONFIG_DIR"],
          let isolatedData = environment["JGV_UI_TEST_DATA_DIR"] else {
        fputs("界面冒烟测试失败：缺少隔离启动参数\n", stderr)
        return 1
    }

    let isolatedEnvironment = [
        "HOME": isolatedHome,
        "TMPDIR": isolatedTmp + "/",
        "XDG_CACHE_HOME": isolatedCache,
        "XDG_CONFIG_HOME": isolatedConfig,
        "XDG_DATA_HOME": isolatedData,
        "CFFIXED_USER_HOME": isolatedHome,
        "CFPREFERENCES_AVOID_DAEMON": "1",
        "JGV_UI_SMOKE_TEST_ROOT": testHome,
    ]
    let configuration = NSWorkspace.OpenConfiguration()
    configuration.createsNewApplicationInstance = true
    configuration.environment = isolatedEnvironment
    configuration.arguments = ["--jgv-ui-smoke-token=\(testToken)"]

    var launchedApplication: NSRunningApplication?
    var launchError: Error?
    var launchFinished = false
    NSWorkspace.shared.openApplication(
        at: URL(fileURLWithPath: appPath),
        configuration: configuration
    ) { application, error in
        launchedApplication = application
        launchError = error
        launchFinished = true
    }

    let launchDeadline = Date().addingTimeInterval(15)
    while !launchFinished && Date() < launchDeadline {
        RunLoop.current.run(until: Date().addingTimeInterval(0.05))
    }
    guard let application = launchedApplication else {
        fputs("界面冒烟测试失败：\(launchError.map(String.init(describing:)) ?? "应用启动超时")\n", stderr)
        return 1
    }

    do {
        try "\(application.processIdentifier)\n".write(
            toFile: pidFile,
            atomically: true,
            encoding: .utf8
        )
    } catch {
        _ = terminate(application)
        fputs("界面冒烟测试失败：无法记录测试实例：\(error)\n", stderr)
        return 1
    }

    let conflictingApplications = NSRunningApplication.runningApplications(
        withBundleIdentifier: "com.jiguang.visionmac"
    ).filter {
        $0.processIdentifier != application.processIdentifier &&
            !$0.isTerminated &&
            kill($0.processIdentifier, 0) == 0
    }
    if !conflictingApplications.isEmpty {
        _ = terminate(application)
        fputs("界面冒烟测试失败：启动测试实例时检测到另一个 JiGuang Vision Mac 进程\n", stderr)
        return 1
    }

    let root = AXUIElementCreateApplication(application.processIdentifier)
    AXUIElementSetMessagingTimeout(root, 1)
    let modeIdentifiers = [
        "mode.imageUpscale",
        "mode.videoUpscale",
        "mode.videoInterpolate",
        "mode.videoEnhance",
    ]
    var initialMode: String?
    var failure: String?
    let goodInput = URL(fileURLWithPath: goodInputPath).standardizedFileURL
    let brokenInput = URL(fileURLWithPath: brokenInputPath).standardizedFileURL
    let repairInput = URL(fileURLWithPath: repairInputPath).standardizedFileURL
    let outputDirectory = goodInput.deletingLastPathComponent()
        .appendingPathComponent("JiGuang Vision Output", isDirectory: true)
    let goodOutput = outputDirectory.appendingPathComponent("good-AI-2x.png")
    let repairedOutput = outputDirectory.appendingPathComponent("broken-AI-2x.png")
    let recoveryFile = URL(fileURLWithPath: testHome, isDirectory: true)
        .appendingPathComponent("Library/Application Support/JiGuang Vision Mac/recovery", isDirectory: true)
        .appendingPathComponent("pending-session.json")
    let recoveryDirectory = recoveryFile.deletingLastPathComponent()

    func element(_ identifier: String) throws -> AXUIElement {
        guard let element = find(root, identifier: identifier) else {
            throw SmokeFailure.message("找不到控件 \(identifier)")
        }
        return element
    }

    func description(_ identifier: String) -> String? {
        guard let element = find(root, identifier: identifier) else { return nil }
        return accessibleName(element)
    }

    func require(
        _ identifier: String,
        label: String? = nil,
        role: String? = nil,
        enabled: Bool? = nil
    ) throws {
        let identifierCount = count(root, identifier: identifier)
        guard identifierCount == 1 else {
            throw SmokeFailure.message("控件标识 \(identifier) 应唯一，实际出现 \(identifierCount) 次")
        }
        let target = try element(identifier)
        if let label {
            let actual = accessibleName(target)
            guard actual == label else {
                throw SmokeFailure.message("控件 \(identifier) 的可读名称错误（预期“\(label)”，实际“\(actual ?? "缺失")”）")
            }
        }
        if let role {
            let actual = attribute(target, kAXRoleAttribute as CFString) as? String
            guard actual == role else {
                throw SmokeFailure.message("控件 \(identifier) 的角色错误（预期 \(role)，实际 \(actual ?? "缺失")）")
            }
        }
        if let enabled {
            let actual = (attribute(target, kAXEnabledAttribute as CFString) as? NSNumber)?.boolValue
            guard actual == enabled else {
                throw SmokeFailure.message("控件 \(identifier) 的启用状态错误（预期 \(enabled)，实际 \(String(describing: actual))）")
            }
        }
    }

    func press(_ target: AXUIElement, description: String) throws {
        guard AXUIElementPerformAction(target, kAXPressAction as CFString) == .success else {
            throw SmokeFailure.message("无法点击\(description)")
        }
    }

    func press(_ identifier: String) throws {
        try press(element(identifier), description: "控件 \(identifier)")
    }

    func pressAdvancedDisclosure() throws {
        guard let disclosure = find(
            root,
            role: kAXDisclosureTriangleRole as String,
            name: "高级质量与保真设置"
        ) else {
            throw SmokeFailure.message("找不到高级质量与保真设置折叠按钮")
        }
        try press(disclosure, description: "高级质量与保真设置")
    }

    func isSelected(_ identifier: String) -> Bool {
        guard let target = find(root, identifier: identifier) else { return false }
        return (attribute(target, kAXSelectedAttribute as CFString) as? NSNumber)?.boolValue == true
    }

    func openDocuments(_ urls: [URL]) throws {
        let openConfiguration = NSWorkspace.OpenConfiguration()
        openConfiguration.createsNewApplicationInstance = false
        openConfiguration.environment = isolatedEnvironment
        openConfiguration.arguments = ["--jgv-ui-smoke-token=\(testToken)"]
        var openedApplication: NSRunningApplication?
        var openError: Error?
        var openFinished = false
        NSWorkspace.shared.open(
            urls,
            withApplicationAt: URL(fileURLWithPath: appPath),
            configuration: openConfiguration
        ) { result, error in
            openedApplication = result
            openError = error
            openFinished = true
        }
        let deadline = Date().addingTimeInterval(10)
        while !openFinished && Date() < deadline {
            RunLoop.current.run(until: Date().addingTimeInterval(0.05))
        }
        guard openFinished else {
            throw SmokeFailure.message("无法向测试实例发送素材：打开文稿超时")
        }
        if let openedApplication,
           openedApplication.processIdentifier != application.processIdentifier {
            let terminated = terminate(openedApplication)
            throw SmokeFailure.message(
                terminated
                    ? "素材被发送到意外的新实例，已安全终止该实例"
                    : "素材被发送到意外的新实例，且该实例无法安全终止"
            )
        }
        guard openError == nil else {
            throw SmokeFailure.message("无法向测试实例发送素材：\(openError.map(String.init(describing:)) ?? "打开文稿超时")")
        }
        guard openedApplication?.processIdentifier == application.processIdentifier else {
            throw SmokeFailure.message("素材没有发送到令牌绑定的测试实例")
        }
    }

    func outputDirectoryEntries() throws -> [URL] {
        try FileManager.default.contentsOfDirectory(
            at: outputDirectory,
            includingPropertiesForKeys: nil
        )
    }

    func hiddenWorkDirectories() throws -> [URL] {
        try outputDirectoryEntries().filter {
            $0.lastPathComponent.hasPrefix(".jgv-image-") ||
                $0.lastPathComponent.hasPrefix(".slv-image-")
        }
    }

    func outputPNGNames() throws -> Set<String> {
        Set(try outputDirectoryEntries().filter {
            $0.pathExtension.lowercased() == "png"
        }.map(\.lastPathComponent))
    }

    func recoveryResidue() throws -> [URL] {
        guard FileManager.default.fileExists(atPath: recoveryDirectory.path) else { return [] }
        return try FileManager.default.contentsOfDirectory(
            at: recoveryDirectory,
            includingPropertiesForKeys: nil
        ).filter {
            $0.lastPathComponent == recoveryFile.lastPathComponent ||
                $0.lastPathComponent == recoveryFile.appendingPathExtension("journal").lastPathComponent ||
                $0.lastPathComponent.hasPrefix(".jgv-recovery-clear-")
        }
    }

    do {
        try waitFor("主窗口可访问", application: application) {
            find(root, identifier: "mode.imageUpscale") != nil
        }

        initialMode = modeIdentifiers.first(where: isSelected)
        guard initialMode != nil else {
            throw SmokeFailure.message("四种任务模式均未处于选中状态")
        }

        try require("mode.imageUpscale", label: "图片超分")
        try require("mode.videoInterpolate", label: "视频补帧")
        try require("input.chooseFiles", label: description("input.chooseFiles") == "选择图片" ? "选择图片" : "选择视频")
        try require("input.chooseFolder", label: "选择素材文件夹")
        try require("settings.restoreDefaults", label: "恢复默认处理设置")
        try require("environment.refresh", label: "重新检查本机环境")
        try require("environment.ffmpeg", label: "FFmpeg", role: kAXStaticTextRole as String)
        try require("environment.summary", label: "本机环境状态")
        try require("processing.start", label: "应用设置后开始", enabled: false)

        try press("mode.videoInterpolate")
        try waitFor("视频补帧设置", application: application) {
            isSelected("mode.videoInterpolate") &&
                description("input.dropZone") == "视频导入区" &&
                find(root, identifier: "settings.interpolationFactor") != nil &&
                find(root, identifier: "settings.videoCodec") != nil &&
                find(root, identifier: "settings.videoQuality") != nil
        }
        try require("input.chooseFiles", label: "选择视频")
        try require("processing.start", enabled: false)
        try pressAdvancedDisclosure()
        try waitFor("视频高级质量设置", application: application) {
            find(root, identifier: "settings.preserveMetadata") != nil
        }
        try require(
            "settings.preserveMetadata",
            label: "保留媒体元数据与章节",
            role: kAXCheckBoxRole as String
        )
        try pressAdvancedDisclosure()

        try press("mode.imageUpscale")
        try waitFor("图片超分设置", application: application) {
            isSelected("mode.imageUpscale") &&
                description("input.dropZone") == "图片导入区" &&
                find(root, identifier: "settings.imageEngine") != nil &&
                find(root, identifier: "settings.upscaleModel") != nil &&
                find(root, identifier: "settings.upscaleFactor") != nil
        }
        try require("input.chooseFiles", label: "选择图片")
        try require("processing.start", enabled: false)
        try pressAdvancedDisclosure()
        try waitFor("图片高级质量设置", application: application) {
            find(root, identifier: "settings.useTTA") != nil
        }
        try require("settings.useTTA", label: "TTA 自集成增强", role: kAXCheckBoxRole as String)
        try pressAdvancedDisclosure()

        try openDocuments([goodInput, brokenInput])
        try waitFor("隔离图片进入任务列表", application: application) {
            containsAccessibleText(root, "good.png") &&
                containsAccessibleText(root, "broken.png") &&
                (find(root, identifier: "processing.start").flatMap {
                    (attribute($0, kAXEnabledAttribute as CFString) as? NSNumber)?.boolValue
                } == true)
        }
        try require("processing.start", label: "应用设置后开始", enabled: true)
        try press("processing.start")
        try waitFor("批量部分失败结果", application: application, timeout: 180) {
            description("processing.stage") == "批量处理完成，部分文件失败" &&
                find(root, identifier: "processing.retryFailures") != nil
        }
        try require("processing.stageDetail", label: "成功 1 个，失败 1 个")
        try require("processing.successCount", label: "成功 1 个")
        try require("processing.failureCount", label: "失败 1 个")
        try require("processing.retryFailures", label: "仅重试失败项", enabled: true)
        try require("processing.failure.0.filename", label: "broken.png")
        try require(
            "processing.failure.0.message",
            label: "无法解码质量审计图片：broken.png"
        )
        guard FileManager.default.fileExists(atPath: goodOutput.path),
              !FileManager.default.fileExists(atPath: repairedOutput.path) else {
            throw SmokeFailure.message("部分失败阶段的输出隔离不正确")
        }
        guard try outputPNGNames() == ["good-AI-2x.png"] else {
            throw SmokeFailure.message("部分失败阶段出现重复、编号碰撞或意外图片输出")
        }
        guard imageHasPixelSize(goodOutput, width: 48, height: 40) else {
            throw SmokeFailure.message("首个成功输出无法完整解码或尺寸不正确")
        }
        guard try hiddenWorkDirectories().isEmpty else {
            throw SmokeFailure.message("部分失败后遗留图片暂存目录")
        }
        let firstPassRecoveryResidue = try recoveryResidue()
        guard firstPassRecoveryResidue.isEmpty else {
            throw SmokeFailure.message(
                "部分失败正常结束后遗留任务恢复记录或清理事务目录：" +
                    firstPassRecoveryResidue.map(\.lastPathComponent).joined(separator: "、")
            )
        }

        let firstOutputData = try Data(contentsOf: goodOutput)
        try Data(contentsOf: repairInput).write(to: brokenInput, options: .atomic)
        try press("processing.retryFailures")
        try waitFor("失败项修复后累计成功", application: application, timeout: 180) {
            description("processing.stage") == "全部完成" &&
                description("processing.stageDetail") == "累计完成 2 个文件" &&
                description("processing.successCount") == "成功 2 个" &&
                find(root, identifier: "processing.failureCount") == nil &&
                find(root, identifier: "processing.retryFailures") == nil
        }
        guard FileManager.default.fileExists(atPath: repairedOutput.path),
              imageHasPixelSize(repairedOutput, width: 48, height: 40) else {
            throw SmokeFailure.message("修复后的失败项没有生成可完整解码的 2x 输出")
        }
        guard try outputPNGNames() == ["broken-AI-2x.png", "good-AI-2x.png"] else {
            throw SmokeFailure.message("重试后出现重复、编号碰撞或意外图片输出")
        }
        guard try Data(contentsOf: goodOutput) == firstOutputData else {
            throw SmokeFailure.message("仅重试失败项时改写了此前成功输出")
        }
        guard try hiddenWorkDirectories().isEmpty else {
            throw SmokeFailure.message("重试成功后遗留图片暂存目录")
        }
        let retryRecoveryResidue = try recoveryResidue()
        guard retryRecoveryResidue.isEmpty else {
            throw SmokeFailure.message(
                "重试成功后遗留任务恢复记录或清理事务目录：" +
                    retryRecoveryResidue.map(\.lastPathComponent).joined(separator: "、")
            )
        }
    } catch {
        failure = String(describing: error)
    }

    if let initialMode, !isSelected(initialMode) {
        do {
            try press(initialMode)
            try waitFor("恢复测试前任务模式", application: application) {
                isSelected(initialMode)
            }
        } catch {
            let restorationFailure = "恢复测试前任务模式失败：\(error)"
            failure = failure.map { "\($0)；\(restorationFailure)" } ?? restorationFailure
        }
    }

    if !terminate(application) {
        let terminationFailure = "测试实例无法安全退出"
        failure = failure.map { "\($0)；\(terminationFailure)" } ?? terminationFailure
    }

    if let failure {
        fputs("界面冒烟测试失败：\(failure)\n", stderr)
        return 1
    }
    print("界面冒烟测试通过：隔离用户状态，关键控件可访问，任务与高级设置切换正确，部分失败可原路径修复并仅重试至累计成功")
    return 0
}

exit(runSmokeTest())
SWIFT
