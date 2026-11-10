#!/bin/bash
set -euo pipefail

script_dir="$(cd "$(dirname "$0")" && pwd)"
project_dir="$(cd "$script_dir/.." && pwd)"
app_path="${JGV_UI_TEST_APP:-${1:-$project_dir/dist/JiGuang Vision.app}}"
source_app_path=""
temporary_app_path=""
app_executable=""
current_uid="$(id -u)"
lsregister_path="/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister"
test_home=""
test_token=""
pid_file=""
fixture_good=""
fixture_broken=""
fixture_repair=""
fixture_cancel_fast=""
fixture_cancel_slow=""
fixture_shutdown_stubborn=""
fixture_scan_root=""
fixture_scan_input=""
slow_ready_file=""
slow_release_file=""
stubborn_pid_file=""
isolated_home=""
isolated_tmp=""
isolated_cache=""
isolated_config=""
isolated_data=""

fail() {
  echo "界面冒烟测试失败：$1" >&2
  exit 1
}

unregister_temporary_app() {
  local attempt

  [[ -n "$test_home" ]] || return 0
  [[ "$temporary_app_path" == "$test_home/JiGuang Vision.app" ]] || return 0
  [[ -d "$temporary_app_path" && -x "$lsregister_path" ]] || return 0
  for attempt in 1 2 3; do
    if "$lsregister_path" -u "$temporary_app_path" >/dev/null 2>&1; then
      if [[ -d "$source_app_path" ]]; then
        "$lsregister_path" -f "$source_app_path" >/dev/null 2>&1 || true
      fi
      return 0
    fi
    sleep 0.1
  done
  echo "警告：未能注销临时应用的 LaunchServices 记录：$temporary_app_path" >&2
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

  unregister_temporary_app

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

[[ -d "$app_path" ]] || fail "找不到应用：${app_path}（请先运行 ./scripts/build-app.sh）"
source_app_path="$(cd "$app_path" && pwd -P)"
app_executable="$source_app_path/Contents/MacOS/JiGuangVisionMac"
[[ -x "$app_executable" ]] || fail "应用主程序不可执行：$source_app_path"

if pgrep -x -U "$current_uid" JiGuangVisionMac >/dev/null; then
  fail "检测到 JiGuang Vision 已在运行；为避免干扰当前任务，请退出应用后重试"
fi

test_home="$(mktemp -d /tmp/jgv-ui-smoke-home.XXXXXX)"
test_token="$(uuidgen)"
pid_file="$test_home/test-app.pid"
temporary_app_path="$test_home/JiGuang Vision.app"
app_path="$temporary_app_path"
ditto --noextattr "$source_app_path" "$app_path"
mv \
  "$app_path/Contents/Resources/tools/realesrgan-ncnn-vulkan" \
  "$app_path/Contents/Resources/tools/realesrgan-ncnn-vulkan.real"
install -m 755 \
  "$project_dir/scripts/fixtures/realesrgan-ui-smoke-wrapper.sh" \
  "$app_path/Contents/Resources/tools/realesrgan-ncnn-vulkan"
xattr -cr "$app_path"
codesign --force --deep --sign - "$app_path" >/dev/null
codesign --verify --deep --strict "$app_path"
app_executable="$app_path/Contents/MacOS/JiGuangVisionMac"
fixture_dir="$test_home/fixtures"
fixture_good="$fixture_dir/good.png"
fixture_broken="$fixture_dir/broken.png"
fixture_repair="$fixture_dir/repaired-source.png"
fixture_cancel_fast="$fixture_dir/cancel-fast/fast.png"
fixture_cancel_slow="$fixture_dir/cancel-slow/slow.png"
fixture_shutdown_stubborn="$fixture_dir/shutdown-stubborn/stubborn.png"
fixture_scan_root="$fixture_dir/folder-rescan"
fixture_scan_input="$fixture_scan_root/rescan-source.png"
slow_ready_file="$test_home/cancel-slow.ready"
slow_release_file="$test_home/cancel-slow.release"
stubborn_pid_file="$test_home/shutdown-stubborn.pid"
fixture_ffmpeg="$app_path/Contents/Resources/tools/ffmpeg"
isolated_home="$test_home/home"
isolated_tmp="$test_home/tmp"
isolated_cache="$test_home/cache"
isolated_config="$test_home/config"
isolated_data="$test_home/data"

[[ -x "$fixture_ffmpeg" ]] || fail "打包应用缺少可执行 FFmpeg，无法创建隔离 GUI 回归夹具"
mkdir -p \
  "$fixture_dir" \
  "$(dirname "$fixture_cancel_fast")" \
  "$(dirname "$fixture_cancel_slow")" \
  "$(dirname "$fixture_shutdown_stubborn")" \
  "$fixture_scan_root" \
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
cp "$fixture_good" "$fixture_cancel_fast"
cp "$fixture_good" "$fixture_cancel_slow"
cp "$fixture_good" "$fixture_shutdown_stubborn"
cp "$fixture_good" "$fixture_scan_input"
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
JGV_UI_TEST_CANCEL_FAST_INPUT="$fixture_cancel_fast" \
JGV_UI_TEST_CANCEL_SLOW_INPUT="$fixture_cancel_slow" \
JGV_UI_TEST_SHUTDOWN_STUBBORN_INPUT="$fixture_shutdown_stubborn" \
JGV_UI_TEST_SCAN_ROOT="$fixture_scan_root" \
JGV_UI_TEST_SCAN_INPUT="$fixture_scan_input" \
JGV_UI_TEST_SLOW_READY="$slow_ready_file" \
JGV_UI_TEST_SLOW_RELEASE="$slow_release_file" \
JGV_UI_TEST_STUBBORN_PID="$stubborn_pid_file" \
JGV_UI_TEST_ISOLATED_HOME="$isolated_home" \
JGV_UI_TEST_TMP_DIR="$isolated_tmp" \
JGV_UI_TEST_CACHE_DIR="$isolated_cache" \
JGV_UI_TEST_CONFIG_DIR="$isolated_config" \
JGV_UI_TEST_DATA_DIR="$isolated_data" \
JGV_UI_TEST_APPEARANCE="${JGV_UI_SMOKE_APPEARANCE:-}" \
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

func elementSize(_ element: AXUIElement) -> CGSize? {
    guard let rawValue = attribute(element, kAXSizeAttribute as CFString) else { return nil }
    let value = rawValue as! AXValue
    guard AXValueGetType(value) == .cgSize else { return nil }
    var size = CGSize.zero
    guard AXValueGetValue(value, .cgSize, &size) else { return nil }
    return size
}

func setElementSize(_ element: AXUIElement, _ requestedSize: CGSize) -> Bool {
    var size = requestedSize
    guard let value = AXValueCreate(.cgSize, &size) else { return false }
    return AXUIElementSetAttributeValue(
        element,
        kAXSizeAttribute as CFString,
        value
    ) == .success
}

func elementFrame(_ element: AXUIElement) -> CGRect? {
    guard let size = elementSize(element), let rawOrigin = attribute(element, kAXPositionAttribute as CFString) else { return nil }
    let origin = rawOrigin as! AXValue
    var point = CGPoint.zero
    guard AXValueGetType(origin) == .cgPoint, AXValueGetValue(origin, .cgPoint, &point) else { return nil }
    return CGRect(origin: point, size: size)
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

func firstVerticalScrollBar(_ element: AXUIElement) -> AXUIElement? {
    if let actualRole = attribute(element, kAXRoleAttribute as CFString) as? String,
       actualRole == kAXScrollAreaRole as String,
       let value = attribute(element, kAXVerticalScrollBarAttribute as CFString) {
        return (value as! AXUIElement)
    }
    guard let children = attribute(element, kAXChildrenAttribute as CFString) as? [AXUIElement] else {
        return nil
    }
    for child in children {
        if let match = firstVerticalScrollBar(child) { return match }
    }
    return nil
}

func pumpRunLoop(_ interval: TimeInterval) {
    let deadline = Date().addingTimeInterval(interval)
    RunLoop.current.run(until: deadline)
    let remaining = deadline.timeIntervalSinceNow
    if remaining > 0 {
        usleep(useconds_t(remaining * 1_000_000))
    }
}

func waitForActivity(
    _ description: String,
    application: NSRunningApplication,
    active: Bool,
    timeout: TimeInterval = 3
) throws -> Bool {
    let deadline = Date().addingTimeInterval(timeout)
    while true {
        guard !application.isTerminated else {
            throw SmokeFailure.message("应用在等待\(description)时意外退出")
        }
        if application.isActive == active { return true }
        let remaining = deadline.timeIntervalSinceNow
        guard remaining > 0 else { return false }
        pumpRunLoop(min(0.1, remaining))
    }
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
        pumpRunLoop(0.1)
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

func snapshotGeneralPasteboard() -> [[NSPasteboard.PasteboardType: Data]] {
    (NSPasteboard.general.pasteboardItems ?? []).map { item in
        Dictionary(uniqueKeysWithValues: item.types.compactMap { type in
            item.data(forType: type).map { (type, $0) }
        })
    }
}

func restoreGeneralPasteboard(_ snapshot: [[NSPasteboard.PasteboardType: Data]]) {
    _ = NSPasteboard.general.clearContents()
    let items = snapshot.map { values -> NSPasteboardItem in
        let item = NSPasteboardItem()
        for (type, data) in values { item.setData(data, forType: type) }
        return item
    }
    if !items.isEmpty { _ = NSPasteboard.general.writeObjects(items) }
}

func sendKey(
    _ keyCode: CGKeyCode,
    flags: CGEventFlags = [],
    application: NSRunningApplication
) throws {
    guard let keyDown = CGEvent(
        keyboardEventSource: nil,
        virtualKey: keyCode,
        keyDown: true
    ), let keyUp = CGEvent(
        keyboardEventSource: nil,
        virtualKey: keyCode,
        keyDown: false
    ) else {
        throw SmokeFailure.message("无法创建键盘回归事件")
    }
    keyDown.flags = flags
    keyUp.flags = flags
    // Keep synthetic keys within the test-owned app even if another window
    // becomes foreground while a long regression is running.
    keyDown.postToPid(application.processIdentifier)
    usleep(35_000)
    keyUp.postToPid(application.processIdentifier)
    usleep(150_000)
}

func runSmokeTest() -> Int32 {
    guard AXIsProcessTrusted() else {
        fputs("界面冒烟测试失败：当前终端没有“辅助功能”权限，请在系统设置 → 隐私与安全性 → 辅助功能中授权后重试\n", stderr)
        return 1
    }
    let originalPasteboard = snapshotGeneralPasteboard()
    defer { restoreGeneralPasteboard(originalPasteboard) }

    let environment = ProcessInfo.processInfo.environment
    guard let appPath = environment["JGV_UI_TEST_APP_PATH"],
          let testHome = environment["JGV_UI_TEST_HOME"],
          let testToken = environment["JGV_UI_TEST_TOKEN"],
          let pidFile = environment["JGV_UI_TEST_PID_FILE"],
          let goodInputPath = environment["JGV_UI_TEST_GOOD_INPUT"],
          let brokenInputPath = environment["JGV_UI_TEST_BROKEN_INPUT"],
          let repairInputPath = environment["JGV_UI_TEST_REPAIR_INPUT"],
          let cancelFastInputPath = environment["JGV_UI_TEST_CANCEL_FAST_INPUT"],
          let cancelSlowInputPath = environment["JGV_UI_TEST_CANCEL_SLOW_INPUT"],
          let shutdownStubbornInputPath = environment["JGV_UI_TEST_SHUTDOWN_STUBBORN_INPUT"],
          let scanRootPath = environment["JGV_UI_TEST_SCAN_ROOT"],
          let scanInputPath = environment["JGV_UI_TEST_SCAN_INPUT"],
          let slowReadyPath = environment["JGV_UI_TEST_SLOW_READY"],
          let slowReleasePath = environment["JGV_UI_TEST_SLOW_RELEASE"],
          let stubbornPIDPath = environment["JGV_UI_TEST_STUBBORN_PID"],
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
        "JGV_UI_SMOKE_COMPLETION_GATE": testHome + "/completion-gate",
        "JGV_UI_SMOKE_SLOW_READY": slowReadyPath,
        "JGV_UI_SMOKE_SLOW_RELEASE": slowReleasePath,
        "JGV_UI_SMOKE_STUBBORN_PID": stubbornPIDPath,
        "JGV_UI_TEST_APPEARANCE": environment["JGV_UI_TEST_APPEARANCE"] ?? "",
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
        fputs("界面冒烟测试失败：启动测试实例时检测到另一个 JiGuang Vision 进程\n", stderr)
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
    var applicationTerminatedByRecoveryTest = false
    let goodInput = URL(fileURLWithPath: goodInputPath).standardizedFileURL
    let brokenInput = URL(fileURLWithPath: brokenInputPath).standardizedFileURL
    let repairInput = URL(fileURLWithPath: repairInputPath).standardizedFileURL
    let cancelFastInput = URL(fileURLWithPath: cancelFastInputPath).standardizedFileURL
    let cancelSlowInput = URL(fileURLWithPath: cancelSlowInputPath).standardizedFileURL
    let shutdownStubbornInput = URL(fileURLWithPath: shutdownStubbornInputPath).standardizedFileURL
    let scanRoot = URL(fileURLWithPath: scanRootPath, isDirectory: true).standardizedFileURL
    let scanInput = URL(fileURLWithPath: scanInputPath).standardizedFileURL
    let slowReadyFile = URL(fileURLWithPath: slowReadyPath).standardizedFileURL
    let slowReleaseFile = URL(fileURLWithPath: slowReleasePath).standardizedFileURL
    let stubbornPIDFile = URL(fileURLWithPath: stubbornPIDPath).standardizedFileURL
    let outputDirectory = goodInput.deletingLastPathComponent()
        .appendingPathComponent("JiGuang Vision Output", isDirectory: true)
    let goodOutput = outputDirectory.appendingPathComponent("good-AI-2x.png")
    let repairedOutput = outputDirectory.appendingPathComponent("broken-AI-2x.png")
    let cancelFastOutput = cancelFastInput.deletingLastPathComponent()
        .appendingPathComponent("JiGuang Vision Output/fast-AI-2x.png")
    let cancelSlowOutput = cancelSlowInput.deletingLastPathComponent()
        .appendingPathComponent("JiGuang Vision Output/slow-AI-2x.png")
    let scanOutput = scanRoot.appendingPathComponent("JiGuang Vision Output/rescan-source-AI-2x.png")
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

    func requireRemoval(_ filename: String, enabled: Bool) throws {
        try waitFor("队列行 \(filename) 的移除状态为 \(enabled)", application: application) {
            guard let queue = find(root, identifier: "queue.list"),
                  let button = find(queue, role: kAXButtonRole as String, name: "移除 \(filename)") else { return false }
            return (attribute(button, kAXEnabledAttribute as CFString) as? NSNumber)?.boolValue == enabled
        }
        print("队列行移除状态通过：\(filename)，enabled=\(enabled)")
    }

    func press(_ target: AXUIElement, description: String) throws {
        let result = AXUIElementPerformAction(target, kAXPressAction as CFString)
        guard result == .success || result == .cannotComplete else {
            throw SmokeFailure.message("无法点击\(description)")
        }
    }

    func press(_ identifier: String) throws {
        try press(element(identifier), description: "控件 \(identifier)")
    }

    func pressAdvancedDisclosure() throws {
        // Earlier builds kept these options in a disclosure group. The native
        // grouped inspector shows them as a permanent section near its end.
        if let disclosure = find(
            root,
            role: kAXDisclosureTriangleRole as String,
            name: "高级质量与保真设置"
        ) {
            try press(disclosure, description: "高级质量与保真设置")
        } else {
            try scrollMainContent(to: 1)
        }
    }

    func scrollMainContent(to value: Double) throws {
        let scrollRoot = find(root, identifier: "workspace.inspector") ?? root
        guard let scrollBar = firstVerticalScrollBar(scrollRoot) else {
            throw SmokeFailure.message("找不到主内容滚动条")
        }
        guard AXUIElementSetAttributeValue(
            scrollBar,
            kAXValueAttribute as CFString,
            NSNumber(value: min(max(value, 0), 1))
        ) == .success else {
            throw SmokeFailure.message("无法滚动主内容")
        }
        RunLoop.current.run(until: Date().addingTimeInterval(0.25))
    }

    func scrollMainContentToTop() throws {
        try scrollMainContent(to: 0)
    }

    func isSelected(_ identifier: String) -> Bool {
        guard let target = find(root, identifier: identifier) else { return false }
        if (attribute(target, kAXSelectedAttribute as CFString) as? NSNumber)?.boolValue == true {
            return true
        }
        let role = attribute(target, kAXRoleAttribute as CFString) as? String
        return role == kAXRadioButtonRole as String &&
            (attribute(target, kAXValueAttribute as CFString) as? NSNumber)?.boolValue == true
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

        guard let mainWindow = (attribute(root, kAXWindowsAttribute as CFString) as? [AXUIElement])?.first,
              setElementSize(mainWindow, CGSize(width: 760, height: 620)) else {
            throw SmokeFailure.message("无法将主窗口调整为 760×620 紧凑验收尺寸")
        }
        try waitFor("主窗口进入 760×620 紧凑布局", application: application) {
            guard let size = elementSize(mainWindow) else { return false }
            return abs(size.width - 760) <= 1 && abs(size.height - 620) <= 1
                && find(root, identifier: "toolbar.inspector") != nil
        }

        try require("toolbar.inspector", label: "处理设置")
        try press("toolbar.inspector")
        try waitFor("紧凑窗口显示设置面板", application: application) {
            find(root, identifier: "workspace.inspector.close") != nil
                && find(root, identifier: "settings.restoreDefaults") != nil
        }
        try press("workspace.inspector.close")
        try waitFor("点击完成后设置面板已关闭", application: application) {
            find(root, identifier: "workspace.inspector.close") == nil
        }
        RunLoop.current.run(until: Date().addingTimeInterval(0.3))
        try sendKey(34, flags: [.maskCommand, .maskAlternate], application: application)
        try waitFor("设置快捷键打开紧凑面板", application: application) {
            find(root, identifier: "workspace.inspector.close") != nil
        }
        try sendKey(53, application: application)
        try waitFor("Escape 关闭紧凑面板", application: application) {
            find(root, identifier: "workspace.inspector.close") == nil
        }
        RunLoop.current.run(until: Date().addingTimeInterval(0.3))
        guard setElementSize(mainWindow, CGSize(width: 1180, height: 820)) else {
            throw SmokeFailure.message("无法调整为预览工作台尺寸")
        }
        try waitFor("宽窗口显示右侧检查器", application: application) {
            find(root, identifier: "workspace.inspector") != nil
                && find(root, identifier: "settings.restoreDefaults") != nil
        }
        RunLoop.current.run(until: Date().addingTimeInterval(0.3))
        try press("toolbar.inspector")
        try waitFor("用户可主动隐藏检查器", application: application) {
            find(root, identifier: "workspace.inspector") == nil
        }
        guard setElementSize(mainWindow, CGSize(width: 760, height: 620)) else {
            throw SmokeFailure.message("无法缩小已隐藏检查器的窗口")
        }
        try waitFor("隐藏检查器后进入窄窗口", application: application) {
            elementSize(mainWindow)?.width == 760
        }
        guard setElementSize(mainWindow, CGSize(width: 1180, height: 820)) else {
            throw SmokeFailure.message("无法恢复已隐藏检查器的窗口宽度")
        }
        try waitFor("恢复宽窗口保留用户隐藏选择", application: application) {
            elementSize(mainWindow)?.width == 1180
                && find(root, identifier: "workspace.inspector") == nil
        }
        try press("toolbar.inspector")
        try waitFor("用户可重新显示检查器", application: application) {
            find(root, identifier: "workspace.inspector") != nil
        }

        initialMode = modeIdentifiers.first(where: isSelected)
        guard initialMode != nil else {
            throw SmokeFailure.message("四种任务模式均未处于选中状态")
        }

        try require("mode.group", label: "任务模式", role: kAXRadioGroupRole as String)
        guard let modeGroup = find(root, identifier: "mode.group"),
              let groupValue = attribute(modeGroup, kAXValueAttribute as CFString) as? String,
              groupValue.contains("已选择"),
              groupValue.contains("共 4 项") else {
            throw SmokeFailure.message("任务模式组没有暴露当前选择与总项数")
        }
        for identifier in modeIdentifiers {
            let target = try element(identifier)
            guard attribute(target, kAXRoleAttribute as CFString) as? String == kAXRadioButtonRole as String else {
                throw SmokeFailure.message("任务控件 \(identifier) 不是原生单选按钮")
            }
        }

        for identifier in modeIdentifiers {
            try press(identifier)
            try waitFor("切换任务控件 \(identifier)", application: application) {
                modeIdentifiers.filter(isSelected).count == 1 && isSelected(identifier)
            }
        }
        if let initialMode {
            try press(initialMode)
            try waitFor("恢复初始任务模式", application: application) {
                modeIdentifiers.filter(isSelected).count == 1 && isSelected(initialMode)
            }
        }

        try press("mode.imageUpscale")
        try openDocuments([goodInput])
        try waitFor("图片队列进入主界面", application: application) {
            guard let queue = find(root, identifier: "queue.list") else { return false }
            return containsAccessibleText(queue, "good.png")
                && find(root, identifier: "workspace.preview.dimensions") != nil
        }
        try requireRemoval("good.png", enabled: true)
        try require("workspace.queue.resize", label: "队列高度")
        let queueResize = try element("workspace.queue.resize")
        guard AXUIElementSetAttributeValue(queueResize, kAXFocusedAttribute as CFString, kCFBooleanTrue) == .success else {
            throw SmokeFailure.message("队列高度无法获得键盘焦点")
        }
        // AX accepts a focus request before SwiftUI has applied it. Do not
        // send the first key into the preceding control during that transition.
        try waitFor("队列分隔条实际获得键盘焦点", application: application) {
            attribute(queueResize, kAXFocusedAttribute as CFString) as? Bool == true
        }
        RunLoop.current.run(until: Date().addingTimeInterval(0.15))
        try sendKey(126, application: application)
        try waitFor("方向键增加队列高度", application: application) {
            attribute(queueResize, kAXValueDescriptionAttribute as CFString) as? String == "200"
        }
        try sendKey(125, application: application)
        try waitFor("方向键恢复队列高度且不改变浏览素材", application: application) {
            attribute(queueResize, kAXValueDescriptionAttribute as CFString) as? String == "180"
                && (find(root, identifier: "workspace.preview.filename").flatMap {
                    attribute($0, kAXValueAttribute as CFString) as? String
                } == "good.png")
        }
        try press("mode.videoInterpolate")
        try waitFor("切换视频模式后图片队列安全停放", application: application) {
            isSelected("mode.videoInterpolate") && find(root, identifier: "queue.list") == nil
        }
        try press("mode.imageUpscale")
        try waitFor("返回图片模式后恢复队列", application: application) {
            guard isSelected("mode.imageUpscale"),
                  let queue = find(root, identifier: "queue.list") else { return false }
            return containsAccessibleText(queue, "good.png")
        }
        try press("settings.restoreDefaults")
        try waitFor("恢复默认参数不清空队列", application: application) {
            guard isSelected("mode.imageUpscale"),
                  let queue = find(root, identifier: "queue.list") else { return false }
            return containsAccessibleText(queue, "good.png")
        }
        try press("queue.clear")
        try waitFor("清空队列测试现场", application: application) {
            find(root, identifier: "queue.list") == nil
                && find(root, identifier: "input.chooseFiles") != nil
        }

        try require("mode.imageUpscale", label: "图片超分")
        try require("mode.videoInterpolate", label: "视频补帧")
        try require("input.chooseFiles", label: description("input.chooseFiles") == "选择图片" ? "选择图片" : "选择视频")
        try require("input.chooseFolder", label: "选择素材文件夹")
        try require("settings.restoreDefaults", label: "恢复默认处理设置")
        if let environmentDisclosure = find(root, role: kAXDisclosureTriangleRole as String, name: "本机环境") {
            try press(environmentDisclosure, description: "展开环境详情")
        } else {
            // The native grouped inspector keeps the environment as its last section.
            try scrollMainContent(to: 1)
        }
        try require("environment.refresh", label: "重新检查本机环境")
        try require("environment.ffmpeg", label: "FFmpeg", role: kAXStaticTextRole as String)
        try require("environment.summary", label: "本机环境状态")
        try require("processing.start", label: "应用设置后开始", enabled: false)

        try press("environment.exportDiagnostics")
        try waitFor("诊断导出隐私选择", application: application) {
            find(root, role: kAXButtonRole as String, name: "导出脱敏报告（推荐）") != nil
                && find(root, role: kAXButtonRole as String, name: "导出完整报告…") != nil
                && find(root, role: kAXButtonRole as String, name: "取消") != nil
        }
        guard let cancelDisclosureChoice = find(root, role: kAXButtonRole as String, name: "取消") else {
            throw SmokeFailure.message("找不到诊断隐私选择取消按钮")
        }
        try press(cancelDisclosureChoice, description: "取消诊断导出")

        try press("environment.exportDiagnostics")
        try waitFor("再次打开诊断隐私选择", application: application) {
            find(root, role: kAXButtonRole as String, name: "导出完整报告…") != nil
        }
        guard let chooseFullReport = find(
            root,
            role: kAXButtonRole as String,
            name: "导出完整报告…"
        ) else {
            throw SmokeFailure.message("找不到完整诊断报告入口")
        }
        try press(chooseFullReport, description: "选择完整诊断报告")
        try waitFor("完整诊断报告二次确认", application: application) {
            find(root, role: kAXButtonRole as String, name: "继续导出完整报告") != nil
                && find(root, role: kAXButtonRole as String, name: "返回") != nil
        }
        guard let returnFromFullReport = find(root, role: kAXButtonRole as String, name: "返回") else {
            throw SmokeFailure.message("找不到完整诊断报告返回按钮")
        }
        try press(returnFromFullReport, description: "返回脱敏诊断")

        try press("environment.exportDiagnostics")
        try waitFor("完整报告保存路径测试入口", application: application) {
            find(root, role: kAXButtonRole as String, name: "导出完整报告…") != nil
        }
        guard let chooseFullReportAgain = find(
            root,
            role: kAXButtonRole as String,
            name: "导出完整报告…"
        ) else {
            throw SmokeFailure.message("找不到第二次完整报告入口")
        }
        try press(chooseFullReportAgain, description: "再次选择完整诊断报告")
        try waitFor("再次确认完整诊断报告", application: application) {
            find(root, role: kAXButtonRole as String, name: "继续导出完整报告") != nil
        }
        guard let continueFullReport = find(
            root,
            role: kAXButtonRole as String,
            name: "继续导出完整报告"
        ) else {
            throw SmokeFailure.message("找不到继续导出完整报告按钮")
        }
        try press(continueFullReport, description: "确认完整诊断报告")
        try waitFor("完整诊断保存面板", application: application) {
            containsAccessibleText(root, "JiGuang-Vision-Diagnostics-Full-")
                && find(root, role: kAXButtonRole as String, name: "取消") != nil
        }
        guard let cancelFullSave = find(root, role: kAXButtonRole as String, name: "取消") else {
            throw SmokeFailure.message("找不到完整诊断保存面板取消按钮")
        }
        try press(cancelFullSave, description: "取消保存完整诊断")

        try press("environment.exportDiagnostics")
        try waitFor("打开脱敏诊断选择", application: application) {
            find(root, role: kAXButtonRole as String, name: "导出脱敏报告（推荐）") != nil
        }
        guard let chooseRedactedReport = find(
            root,
            role: kAXButtonRole as String,
            name: "导出脱敏报告（推荐）"
        ) else {
            throw SmokeFailure.message("找不到推荐的脱敏诊断入口")
        }
        try press(chooseRedactedReport, description: "选择脱敏诊断报告")
        try waitFor("脱敏诊断保存面板", application: application) {
            containsAccessibleText(root, "JiGuang-Vision-Diagnostics-Redacted-")
                && find(root, role: kAXButtonRole as String, name: "取消") != nil
        }
        guard let cancelRedactedSave = find(root, role: kAXButtonRole as String, name: "取消") else {
            throw SmokeFailure.message("找不到脱敏诊断保存面板取消按钮")
        }
        try press(cancelRedactedSave, description: "取消保存脱敏诊断")

        try scrollMainContentToTop()
        try press("mode.videoInterpolate")
        try waitFor("视频补帧模式", application: application) {
            isSelected("mode.videoInterpolate") &&
                description("input.dropZone") == "视频导入区"
        }
        try scrollMainContentToTop()
        try waitFor("视频补帧主设置", application: application) {
            find(root, identifier: "settings.interpolationFactor") != nil &&
                find(root, identifier: "settings.videoCodec") != nil
        }
        try scrollMainContent(to: 0.35)
        try waitFor("视频质量设置", application: application) {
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

        try scrollMainContentToTop()
        try press("mode.imageUpscale")
        try waitFor("图片超分模式", application: application) {
            isSelected("mode.imageUpscale") &&
                description("input.dropZone") == "图片导入区"
        }
        try scrollMainContentToTop()
        try waitFor("图片超分主设置", application: application) {
            find(root, identifier: "settings.imageEngine") != nil &&
                find(root, identifier: "settings.upscaleModel") != nil
        }
        try scrollMainContent(to: 0.35)
        try waitFor("图片放大倍率设置", application: application) {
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
        // Hold the existing engine wrapper until the real app is in the
        // background; a tiny fixture must not finish before hide takes effect.
        let completionGate = URL(fileURLWithPath: testHome).appendingPathComponent("completion-gate")
        try Data().write(to: completionGate)
        try press("processing.start")
        try waitFor("完成提醒夹具就绪", application: application) {
            FileManager.default.fileExists(atPath: completionGate.path + ".ready")
        }
        // On macOS 27.3 hide() can return false even when it takes effect, so
        // judge by the observed activation state and fall back to Finder.
        _ = application.hide()
        if try !waitForActivity("应用进入后台", application: application, active: false) {
            guard let finder = NSRunningApplication.runningApplications(
                withBundleIdentifier: "com.apple.finder"
            ).first else {
                throw SmokeFailure.message("找不到正在运行的 Finder，无法通过激活 Finder 将测试应用切到后台")
            }
            print("测试应用 3 秒后仍处于活跃状态，回退到激活 Finder 以切到后台")
            _ = finder.activate(options: [])
        }
        try waitFor("应用进入后台", application: application) { !application.isActive }
        try FileManager.default.removeItem(at: completionGate)
        let badgeLog = URL(fileURLWithPath: testHome).appendingPathComponent("completion-badge.log")
        try waitFor("后台部分失败 Dock 角标", application: application, timeout: 180) {
            guard let log = try? String(contentsOf: badgeLog, encoding: .utf8) else { return false }
            return log.contains("finished:!\n")
        }
        let badgeEvents = try String(contentsOf: badgeLog, encoding: .utf8)
        guard badgeEvents.contains("progress:2\n"), badgeEvents.contains("progress:1\n"),
              badgeEvents.contains("progress:none\n") else {
            throw SmokeFailure.message("Dock 没有按文件完成/失败递减到零")
        }
        _ = application.unhide()
        _ = application.activate(options: [])
        if try !waitForActivity("应用回到前台", application: application, active: true) {
            print("测试应用 3 秒后仍未激活，回退到 AX 将应用切到前台")
            _ = AXUIElementSetAttributeValue(root, kAXFrontmostAttribute as CFString, kCFBooleanTrue)
        }
        try waitFor("回到应用清除结果角标", application: application) {
            guard application.isActive, let log = try? String(contentsOf: badgeLog, encoding: .utf8) else { return false }
            return log.hasSuffix("active:none\n")
        }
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
            label: "无法读取媒体信息。请确认文件完整且能正常打开。"
        )
        guard let logDisclosure = find(
            root,
            role: kAXDisclosureTriangleRole as String,
            name: "处理日志"
        ) else {
            throw SmokeFailure.message("找不到处理日志折叠按钮")
        }
        try press(logDisclosure, description: "处理日志")
        try waitFor("脱敏与完整复制入口", application: application) {
            find(root, identifier: "processing.copyLog") != nil
                && find(root, identifier: "processing.copyFullLog") != nil
        }
        NSPasteboard.general.clearContents()
        try press("processing.copyLog")
        try waitFor("脱敏摘要复制完成", application: application) {
            find(root, role: kAXButtonRole as String, name: "好") != nil
        }
        let redactedClipboard = NSPasteboard.general.string(forType: .string) ?? ""
        guard redactedClipboard.contains("JiGuang Vision 脱敏诊断报告"),
              redactedClipboard.contains("隐私级别：脱敏（默认）"),
              !redactedClipboard.contains(testHome),
              !redactedClipboard.contains("broken.png"),
              !redactedClipboard.contains("无法解码质量审计图片") else {
            throw SmokeFailure.message("默认复制通道泄漏了文件名、路径或原始日志")
        }
        guard let dismissCopiedAlert = find(root, role: kAXButtonRole as String, name: "好") else {
            throw SmokeFailure.message("找不到脱敏复制完成提示")
        }
        try press(dismissCopiedAlert, description: "关闭脱敏复制提示")
        try press("processing.copyFullLog")
        try waitFor("完整日志复制二次确认", application: application) {
            find(root, role: kAXButtonRole as String, name: "复制完整日志") != nil
                && find(root, role: kAXButtonRole as String, name: "取消") != nil
        }
        guard let cancelFullCopy = find(root, role: kAXButtonRole as String, name: "取消") else {
            throw SmokeFailure.message("找不到完整日志复制取消按钮")
        }
        try press(cancelFullCopy, description: "取消完整日志复制")
        guard NSPasteboard.general.string(forType: .string) == redactedClipboard else {
            throw SmokeFailure.message("取消完整日志复制后仍改写了系统剪贴板")
        }
        try require("processing.start", label: "仅重试失败 1 项", enabled: true)
        try requireRemoval("broken.png", enabled: true)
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
        try require("workspace.queueResultsToggle")
        try require("result.count", label: "结果（2）")
        let resultList = try element("result.list")
        func resultRows(_ node: AXUIElement) -> [AXUIElement] {
            if attribute(node, kAXRoleAttribute as CFString) as? String == kAXRowRole as String { return [node] }
            let children = attribute(node, kAXChildrenAttribute as CFString) as? [AXUIElement] ?? []
            return children.flatMap(resultRows)
        }
        guard let resultRow = resultRows(resultList).last else {
            throw SmokeFailure.message("结果列表没有可选择的行")
        }
        let selectionStatus = AXUIElementSetAttributeValue(resultRow, kAXSelectedAttribute as CFString, kCFBooleanTrue)
        guard selectionStatus == .success else { throw SmokeFailure.message("无法选择结果行") }
        try waitFor("选中结果后显示对比控件", application: application) {
            find(root, identifier: "result.compare.mode") != nil
                && find(root, identifier: "result.setWallpaper") != nil
        }
        try require("result.compare.mode")
        // Verify availability without changing the window fullscreen state.
        try require("result.compare.fullscreen", enabled: true)
        try require("result.compare.originalLabel", label: "原图")
        try require("result.compare.resultLabel", label: "结果")
        try require("result.setWallpaper")
        // Never press the wallpaper action. The isolated app also injects a
        // no-op workspace as a second guard against changing the real desktop.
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
        try require("processing.start", label: "应用设置后开始", enabled: false)

        guard FileManager.default.fileExists(atPath: scanInput.path) else {
            throw SmokeFailure.message("文件夹回扫夹具源图不存在")
        }
        try openDocuments([scanRoot])
        try waitFor("首次文件夹扫描只加入源素材", application: application) {
            guard let queue = find(root, identifier: "queue.list") else { return false }
            return containsAccessibleText(queue, "rescan-source.png")
                && description("workspace.queue.count") == "1 个文件"
                && description("processing.start") == "应用设置后开始"
        }
        try press("processing.start")
        try waitFor("文件夹素材完成处理", application: application, timeout: 180) {
            description("processing.stage") == "全部完成"
                && FileManager.default.fileExists(atPath: scanOutput.path)
                && find(root, identifier: "queue.list") == nil
        }
        guard imageHasPixelSize(scanOutput, width: 48, height: 40) else {
            throw SmokeFailure.message("文件夹扫描素材没有生成可完整解码的 2x 输出")
        }

        try openDocuments([scanRoot])
        try waitFor("再次扫描时排除软件自身输出", application: application) {
            guard let queue = find(root, identifier: "queue.list") else { return false }
            return containsAccessibleText(queue, "rescan-source.png")
                && description("workspace.queue.count") == "1 个文件"
                && !containsAccessibleText(queue, "rescan-source-AI-2x.png")
        }
        let nestedGeneratedOutput = scanOutput.deletingLastPathComponent()
            .appendingPathComponent("JiGuang Vision Output/rescan-source-AI-2x-AI-2x.png")
        guard !FileManager.default.fileExists(atPath: nestedGeneratedOutput.path) else {
            throw SmokeFailure.message("再次扫描错误生成了二次 AI 输出")
        }
        try press("queue.clear")
        try waitFor("回扫队列已清空", application: application) {
            find(root, identifier: "queue.list") == nil
                && description("processing.start") == "应用设置后开始"
        }

        try openDocuments([cancelFastInput, cancelSlowInput])
        try waitFor("取消续跑素材进入任务列表", application: application) {
            containsAccessibleText(root, "fast.png") &&
                containsAccessibleText(root, "slow.png") &&
                description("processing.start") == "应用设置后开始"
        }
        try requireRemoval("slow.png", enabled: true)
        try press("processing.start")
        try waitFor("首项提交且次项进入可控阻塞", application: application, timeout: 180) {
            FileManager.default.fileExists(atPath: cancelFastOutput.path) &&
                FileManager.default.fileExists(atPath: slowReadyFile.path) &&
                find(root, identifier: "processing.cancel") != nil
        }
        try requireRemoval("slow.png", enabled: false)
        try require("processing.actionStage")
        try require("processing.actionProgress")
        guard let compactProgress = find(root, identifier: "processing.actionProgress"),
              let compactProgressValue = attribute(
                compactProgress,
                kAXValueAttribute as CFString
              ) as? NSNumber,
              compactProgressValue.doubleValue > 0,
              compactProgressValue.doubleValue < 1 else {
            throw SmokeFailure.message("固定操作栏没有暴露正在进行的可读进度")
        }
        try sendKey(53, application: application)
        guard find(root, identifier: "processing.cancel") != nil,
              find(root, identifier: "recovery.dismiss") == nil else {
            throw SmokeFailure.message("Escape 不应取消长时间处理任务")
        }
        let cancelFastOutputData = try Data(contentsOf: cancelFastOutput)
        try sendKey(47, flags: .maskCommand, application: application)
        try waitFor("取消后生成安全续跑点", application: application, timeout: 30) {
            description("processing.stage") == "任务已取消" &&
                description("processing.start") == "继续处理剩余 1 项" &&
                find(root, identifier: "recovery.dismiss") != nil
        }
        try require("processing.stageDetail", label: "已完成 1 个，剩余 1 个已安全保存；继续时不会重复处理")
        try require("processing.successCount", label: "成功 1 个")
        try require("processing.start", label: "继续处理剩余 1 项", enabled: true)
        try require("mode.videoInterpolate", enabled: false)
        try require("toolbar.addFiles", enabled: false)
        try require("settings.lockedState", label: "续跑配置已锁定")
        try require("settings.restoreDefaults", enabled: false)
        try require("settings.naturalPhotoPreset", enabled: false)
        try require("settings.imageAIStrength", enabled: false)
        try require("settings.protectImageText", enabled: false)
        try require("settings.editImageProtection", enabled: false)
        try require("queue.clear", enabled: false)
        try requireRemoval("slow.png", enabled: false)
        try require(
            "recovery.dismiss",
            label: "放弃剩余任务并保留已完成输出",
            enabled: true
        )
        let continuationQueue = try element("queue.list")
        guard !containsAccessibleText(continuationQueue, "fast.png"),
              containsAccessibleText(continuationQueue, "slow.png") else {
            throw SmokeFailure.message("取消后的队列没有精确缩减到未完成素材")
        }
        guard !(try recoveryResidue()).isEmpty else {
            throw SmokeFailure.message("取消后没有保留可跨启动恢复的安全续跑点")
        }

        // Display-only refresh must not unlock or consume the paused task.
        try waitFor("暂停任务允许重新加载素材预览", application: application) {
            guard let reload = find(root, identifier: "workspace.preview.reload") else { return false }
            return attribute(reload, kAXEnabledAttribute as CFString) as? Bool == true
        }
        try press("workspace.preview.reload")
        RunLoop.current.run(until: Date().addingTimeInterval(0.3))
        try waitFor("刷新预览保留精确剩余队列与续跑入口", application: application) {
            find(root, identifier: "workspace.preview.dimensions") != nil &&
                description("processing.start") == "继续处理剩余 1 项"
        }
        try require("settings.lockedState", label: "续跑配置已锁定")
        try require("mode.videoInterpolate", enabled: false)
        try require("queue.clear", enabled: false)
        try requireRemoval("slow.png", enabled: false)

        // Recovery banner + completed-output details + queue must still leave
        // both the preview and the fixed continuation action reachable.
        guard let recoveryWindow = (attribute(root, kAXWindowsAttribute as CFString) as? [AXUIElement])?.first,
              let previousSize = elementSize(recoveryWindow),
              setElementSize(recoveryWindow, CGSize(width: 760, height: 620)) else {
            throw SmokeFailure.message("无法切换到紧凑续跑布局")
        }
        try waitFor("紧凑续跑布局完成", application: application) {
            find(root, identifier: "workspace.inspector") == nil &&
                description("processing.start") == "继续处理剩余 1 项"
        }
        RunLoop.current.run(until: Date().addingTimeInterval(0.4))
        guard let currentWindow = (attribute(root, kAXWindowsAttribute as CFString) as? [AXUIElement])?.first,
              let windowBounds = elementFrame(currentWindow) else { throw SmokeFailure.message("无法读取续跑窗口边界") }
        var recoveryGeometry = ["window": NSStringFromRect(windowBounds)]
        var recoveryFrames: [String: CGRect] = [:]
        for id in ["workspace.preview", "workspace.preview.reload", "queue.list", "processing.start", "recovery.dismiss"] {
            guard let control = find(root, identifier: id), let bounds = elementFrame(control),
                  bounds.width > 0, bounds.height > 0, windowBounds.contains(bounds) else {
                throw SmokeFailure.message("紧凑续跑布局裁切了 \(id)")
            }
            recoveryGeometry[id] = NSStringFromRect(bounds)
            recoveryFrames[id] = bounds
        }
        guard let previewBounds = recoveryFrames["workspace.preview"], let queueBounds = recoveryFrames["queue.list"],
              let startBounds = recoveryFrames["processing.start"], let dismissBounds = recoveryFrames["recovery.dismiss"],
              !previewBounds.intersects(queueBounds), !queueBounds.intersects(startBounds),
              !previewBounds.intersects(dismissBounds) else { throw SmokeFailure.message("紧凑续跑区域相互重叠") }
        print("紧凑续跑布局边界通过：\(recoveryGeometry)")
        if let evidencePath = ProcessInfo.processInfo.environment["JGV_UI_SMOKE_EVIDENCE_DIR"], !evidencePath.isEmpty {
            let evidence = URL(fileURLWithPath: evidencePath, isDirectory: true)
            try FileManager.default.createDirectory(at: evidence, withIntermediateDirectories: true)
            try JSONSerialization.data(withJSONObject: recoveryGeometry, options: [.prettyPrinted, .sortedKeys])
                .write(to: evidence.appendingPathComponent("compact-recovery-geometry.json"))
            let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], 0) as? [[String: Any]] ?? []
            if let number = windows.first(where: {
                ($0[kCGWindowOwnerPID as String] as? Int32) == application.processIdentifier && ($0[kCGWindowLayer as String] as? Int) == 0
            })?[kCGWindowNumber as String] as? UInt32 {
                let capture = Process(); capture.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
                capture.arguments = ["-x", "-o", "-l", String(number), evidence.appendingPathComponent("compact-recovery.png").path]
                try capture.run(); capture.waitUntilExit()
            }
        }
        guard setElementSize(currentWindow, previousSize) else { throw SmokeFailure.message("无法恢复宽屏续跑布局") }
        try waitFor("宽屏续跑设置恢复", application: application) {
            find(root, identifier: "settings.lockedState") != nil
        }

        try scrollMainContentToTop()
        try press("recovery.dismiss")
        try waitFor("放弃续跑二次确认", application: application) {
            find(root, role: kAXButtonRole as String, name: "继续保留") != nil &&
                find(root, role: kAXButtonRole as String, name: "放弃剩余任务") != nil
        }
        guard let keepContinuation = find(
            root,
            role: kAXButtonRole as String,
            name: "继续保留"
        ) else {
            throw SmokeFailure.message("找不到续跑放弃确认的保留按钮")
        }
        try press(keepContinuation, description: "继续保留安全续跑点")
        try waitFor("取消放弃后续跑点保持不变", application: application) {
            description("processing.start") == "继续处理剩余 1 项" &&
                find(root, identifier: "recovery.dismiss") != nil
        }
        try requireRemoval("slow.png", enabled: false)
        guard !(try recoveryResidue()).isEmpty else {
            throw SmokeFailure.message("取消放弃操作意外删除了续跑恢复记录")
        }

        try Data().write(to: slowReleaseFile, options: .atomic)
        try press("processing.start")
        try waitFor("续跑只完成剩余素材", application: application, timeout: 180) {
            description("processing.stage") == "全部完成" &&
                description("processing.stageDetail") == "累计完成 2 个文件" &&
                description("processing.successCount") == "成功 2 个" &&
                find(root, identifier: "recovery.dismiss") == nil
        }
        guard try Data(contentsOf: cancelFastOutput) == cancelFastOutputData else {
            throw SmokeFailure.message("续跑改写了取消前已经提交的输出")
        }
        guard FileManager.default.fileExists(atPath: cancelSlowOutput.path),
              imageHasPixelSize(cancelSlowOutput, width: 48, height: 40) else {
            throw SmokeFailure.message("续跑没有生成可完整解码的剩余输出")
        }
        let duplicateFastOutput = cancelFastOutput.deletingLastPathComponent()
            .appendingPathComponent("fast-AI-2x-2.png")
        let duplicateSlowOutput = cancelSlowOutput.deletingLastPathComponent()
            .appendingPathComponent("slow-AI-2x-2.png")
        guard !FileManager.default.fileExists(atPath: duplicateFastOutput.path),
              !FileManager.default.fileExists(atPath: duplicateSlowOutput.path) else {
            throw SmokeFailure.message("安全续跑仍生成了 -2 重复输出")
        }
        guard try recoveryResidue().isEmpty else {
            throw SmokeFailure.message("安全续跑完成后遗留恢复记录或清理事务")
        }
        try require("processing.start", label: "应用设置后开始", enabled: false)

        try openDocuments([shutdownStubbornInput])
        try waitFor("退出等待夹具进入任务列表", application: application) {
            containsAccessibleText(root, "stubborn.png") &&
                description("processing.start") == "应用设置后开始"
        }
        try press("processing.start")
        try waitFor("忽略 TERM 的外部进程已启动", application: application, timeout: 30) {
            FileManager.default.fileExists(atPath: stubbornPIDFile.path) &&
                find(root, identifier: "processing.cancel") != nil
        }

        guard let processingWindow = (attribute(root, kAXWindowsAttribute as CFString) as? [AXUIElement])?
            .first(where: { find($0, identifier: "processing.cancel") != nil })
            ?? attribute(root, kAXMainWindowAttribute as CFString).map({ $0 as! AXUIElement }) else {
            throw SmokeFailure.message("找不到处理期间的主窗口")
        }
        guard let closeButtonValue = attribute(processingWindow, kAXCloseButtonAttribute as CFString) else {
            throw SmokeFailure.message("找不到主窗口关闭按钮")
        }
        let closeButton = closeButtonValue as! AXUIElement
        try press(closeButton, description: "主窗口关闭按钮")
        try waitFor("处理期间关闭窗口确认", application: application) {
            find(root, role: kAXButtonRole as String, name: "继续处理") != nil &&
                find(root, role: kAXButtonRole as String, name: "退出并稍后恢复") != nil
        }
        guard let continueProcessing = find(root, role: kAXButtonRole as String, name: "继续处理") else {
            throw SmokeFailure.message("找不到继续处理按钮")
        }
        try press(continueProcessing, description: "继续处理")
        try waitFor("继续处理后主窗口保留", application: application) {
            find(root, role: kAXButtonRole as String, name: "退出并稍后恢复") == nil &&
                find(root, identifier: "processing.cancel") != nil &&
                (attribute(root, kAXWindowsAttribute as CFString) as? [AXUIElement])?.isEmpty == false
        }
        print("处理期间关闭窗口确认通过：继续处理后主窗口保留")

        guard let stubbornPID = try? String(contentsOf: stubbornPIDFile, encoding: .utf8)
            .trimmingCharacters(in: .whitespacesAndNewlines),
              let stubbornProcessIdentifier = pid_t(stubbornPID),
              stubbornProcessIdentifier > 1 else {
            throw SmokeFailure.message("无法读取退出等待夹具的外部进程 PID")
        }

        _ = application.terminate()
        try waitFor("处理期间退出确认", application: application) {
            find(root, role: kAXButtonRole as String, name: "退出并稍后恢复") != nil
        }
        guard let terminateAndRecover = find(
            root,
            role: kAXButtonRole as String,
            name: "退出并稍后恢复"
        ) else {
            throw SmokeFailure.message("找不到退出并稍后恢复按钮")
        }
        let shutdownStarted = Date()
        try press(terminateAndRecover, description: "退出并稍后恢复")
        let shutdownDeadline = Date().addingTimeInterval(10)
        while !application.isTerminated && Date() < shutdownDeadline {
            RunLoop.current.run(until: Date().addingTimeInterval(0.05))
        }
        guard application.isTerminated else {
            throw SmokeFailure.message("应用没有在有界时间内完成外部进程清理并退出")
        }
        applicationTerminatedByRecoveryTest = true
        errno = 0
        guard Darwin.kill(stubbornProcessIdentifier, 0) == -1, errno == ESRCH else {
            throw SmokeFailure.message("应用退出后仍残留忽略 TERM 的外部孤儿进程")
        }
        guard Date().timeIntervalSince(shutdownStarted) < 8 else {
            throw SmokeFailure.message("等待外部进程确认退出超过有界宽限期")
        }
        guard !(try recoveryResidue()).isEmpty else {
            throw SmokeFailure.message("处理期间退出没有保留剩余队列恢复点")
        }
    } catch {
        failure = String(describing: error)
        if let window = (attribute(root, kAXWindowsAttribute as CFString) as? [AXUIElement])?.first {
            print("失败现场窗口尺寸：\(String(describing: elementSize(window)))")
        }
        for identifier in ["toolbar.inspector", "mode.group", "workspace.inspector", "workspace.inspector.close", "workspace.queue.resize", "queue.list"] {
            if let target = find(root, identifier: identifier) {
                print("失败现场 \(identifier)：focused=\(String(describing: attribute(target, kAXFocusedAttribute as CFString))) value=\(String(describing: attribute(target, kAXValueAttribute as CFString))) description=\(String(describing: attribute(target, kAXValueDescriptionAttribute as CFString)))")
            } else { print("失败现场 \(identifier)：不存在") }
        }
        let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], 0) as? [[String: Any]] ?? []
        if let window = windows.first(where: { ($0[kCGWindowOwnerPID as String] as? Int32) == application.processIdentifier }),
           let number = window[kCGWindowNumber as String] as? UInt32 {
            let capture = Process()
            capture.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
            capture.arguments = ["-x", "-o", "-l", String(number), URL(fileURLWithPath: testHome).appendingPathComponent("failure.png").path]
            try? capture.run(); capture.waitUntilExit()
        }
    }

    if !applicationTerminatedByRecoveryTest, let initialMode, !isSelected(initialMode) {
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

    if !applicationTerminatedByRecoveryTest, !terminate(application) {
        let terminationFailure = "测试实例无法安全退出"
        failure = failure.map { "\($0)；\(terminationFailure)" } ?? terminationFailure
    }

    if let failure {
        fputs("界面冒烟测试失败：\(failure)\n", stderr)
        return 1
    }
    print("界面冒烟测试通过：隔离用户状态，失败项与取消队列不会重复处理，续跑配置锁定且放弃需确认，退出前会确认忽略 TERM 的外部进程已结束")
    return 0
}

exit(runSmokeTest())
SWIFT
