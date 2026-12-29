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
test_parent="$(cd "$(getconf DARWIN_USER_TEMP_DIR)" && pwd -P)"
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
  process_command="$(ps -ww -p "$candidate_pid" -o command= 2>/dev/null || true)"
  [[ "$process_uid" == "$current_uid" ]] || return 1
  [[ "$process_command" == "$app_executable "* || "$process_command" == "/private$app_executable "* ]] || return 1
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

  # Only a failed shutdown test can leave this deliberately TERM-resistant
  # child behind. Require its unique argv marker as well as the recorded PID.
  if [[ -n "$test_token" && -f "$stubborn_pid_file" ]]; then
    candidate_pid="$(cat "$stubborn_pid_file")"
    if [[ "$candidate_pid" =~ ^[0-9]+$ ]] && (( candidate_pid > 1 )) &&
       [[ "$(ps -p "$candidate_pid" -o command= 2>/dev/null || true)" == "jgv-stubborn-$test_token 60" ]]; then
      kill -KILL "$candidate_pid" 2>/dev/null || true
    fi
  fi

  unregister_temporary_app
  if [[ -n "$test_token" ]]; then
    rmdir "$test_parent/com.jiguang.visionmac.smoke-$test_token.savedState" 2>/dev/null || true
  fi

  if [[ "$exit_status" != "0" && "${JGV_UI_SMOKE_KEEP_FAILURE:-0}" == "1" ]]; then
    echo "已保留失败现场：$test_home" >&2
    return
  fi

  case "$test_home" in
    "$test_parent"/jgv-ui-smoke-home.*)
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

source "$script_dir/coreml-upscale-models.sh"
check_coreml_upscale_models "$source_app_path/Contents/Resources/models/coreml" || fail "缺少打包的 Core ML 模型"
ncnn_models="${JGV_UI_NCNN_MODELS:-$project_dir/vendor/models/realesrgan}"
for suffix in param bin; do
  [[ -s "$ncnn_models/realesrgan-x4plus.$suffix" ]] || fail "确定性慢任务需要本地 ncnn 权重：$ncnn_models/realesrgan-x4plus.$suffix"
done

test_home="$(mktemp -d "$test_parent/jgv-ui-smoke-home.XXXXXX")"
test_token="$(uuidgen)"
pid_file="$test_home/test-app.pid"
temporary_app_path="$test_home/JiGuang Vision.app"
app_path="$temporary_app_path"
ditto --noextattr "$source_app_path" "$app_path"
# Release bundles contain only the compiled built-ins. The second launch uses
# an actual ncnn model and executable behind the cancellation gates.
/usr/libexec/PlistBuddy -c "Set :CFBundleIdentifier com.jiguang.visionmac.smoke-$test_token" "$app_path/Contents/Info.plist"
mkdir -p "$app_path/Contents/Resources/models/realesrgan"
for suffix in param bin; do
  install -m 644 "$ncnn_models/realesrgan-x4plus.$suffix" "$app_path/Contents/Resources/models/realesrgan/"
done
mv \
  "$app_path/Contents/Resources/tools/realesrgan-ncnn-vulkan" \
  "$app_path/Contents/Resources/tools/realesrgan-ncnn-vulkan.real"
install -m 755 \
  "$project_dir/scripts/fixtures/realesrgan-ui-smoke-wrapper.sh" \
  "$app_path/Contents/Resources/tools/realesrgan-ncnn-vulkan"
mv "$app_path/Contents/Resources/tools/ffprobe" "$app_path/Contents/Resources/tools/ffprobe.real"
install -m 755 "$script_dir/fixtures/ffprobe-ui-smoke-wrapper.sh" "$app_path/Contents/Resources/tools/ffprobe"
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
  "$fixture_dir/coreml" \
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
"$fixture_ffmpeg" -nostdin -hide_banner -loglevel error -y \
  -f lavfi -i "testsrc2=size=24x20:rate=1" -frames:v 1 "$fixture_good" </dev/null
HOME="$isolated_home" CFFIXED_USER_HOME="$isolated_home" TMPDIR="$isolated_tmp/" \
"$fixture_ffmpeg" -nostdin -hide_banner -loglevel error -y \
  -f lavfi -i "testsrc2=size=6048x4032:rate=1" -frames:v 1 -threads 2 "$fixture_dir/coreml/camera.png" </dev/null
for frames in 10 20; do
  HOME="$isolated_home" CFFIXED_USER_HOME="$isolated_home" TMPDIR="$isolated_tmp/" \
  "$fixture_ffmpeg" -nostdin -hide_banner -loglevel error -y \
    -f lavfi -i "testsrc2=size=160x90:rate=10" -frames:v "$frames" -threads 2 \
    -c:v libx264 -pix_fmt yuv420p "$fixture_dir/coreml/$frames.mp4" </dev/null
done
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
import os

// NSWorkspace may deliver completion off the polling thread.
struct OpenResult: Sendable {
    let application: NSRunningApplication?
    let error: Error?
}

func waitForOpen(_ result: OSAllocatedUnfairLock<OpenResult?>, timeout: TimeInterval) -> OpenResult? {
    let deadline = Date().addingTimeInterval(timeout)
    while Date() < deadline {
        if let outcome = result.withLock({ $0 }) { return outcome }
        RunLoop.current.run(until: Date().addingTimeInterval(0.05))
    }
    return result.withLock { $0 }
}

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

func runSmokeTest(coreML: Bool) -> Int32 {
    guard AXIsProcessTrusted() else {
        fputs("界面冒烟测试失败：当前终端没有“辅助功能”权限，请在系统设置 → 隐私与安全性 → 辅助功能中授权后重试\n", stderr)
        return 1
    }
    let environment = ProcessInfo.processInfo.environment
    guard let appPath = environment["JGV_UI_TEST_APP_PATH"],
          let testHome = environment["JGV_UI_TEST_HOME"], !testHome.isEmpty,
          let testToken = environment["JGV_UI_TEST_TOKEN"],
          let token = UUID(uuidString: testToken), token.uuid.6 >> 4 == 4, token.uuid.8 >> 6 == 2,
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

    let stateRoot = testHome + (coreML ? "/coreml-state" : "/ncnn-state")
    for kind: FileManager.SearchPathDirectory in [.applicationSupportDirectory, .cachesDirectory] {
        guard let directory = FileManager.default.urls(for: kind, in: .userDomainMask).first,
              directory.resolvingSymlinksInPath().path.hasPrefix(
                URL(fileURLWithPath: isolatedHome).resolvingSymlinksInPath().path + "/"
              ) else {
            fputs("界面冒烟测试失败：系统未使用隔离家目录\n", stderr)
            return 1
        }
    }
    let isolatedEnvironment = [
        "PATH": "/usr/bin:/bin:/usr/sbin:/sbin",
        "HOME": isolatedHome,
        "TMPDIR": isolatedTmp + "/",
        "XDG_CACHE_HOME": isolatedCache,
        "XDG_CONFIG_HOME": isolatedConfig,
        "XDG_DATA_HOME": isolatedData,
        "CFFIXED_USER_HOME": isolatedHome,
        "CFPREFERENCES_AVOID_DAEMON": "1",
        "JGV_UI_SMOKE_TEST_ROOT": stateRoot,
        "JGV_UI_SMOKE_TOKEN": testToken,
        "JGV_DISABLE_COREML_UPSCALE": coreML ? "0" : "1",
        "JGV_UI_SMOKE_NCNN_LOG": testHome + "/ncnn-calls",
        "JGV_UI_SMOKE_PROBE_LOG": testHome + "/probe-calls",
        "JGV_UI_SMOKE_COMPLETION_GATE": testHome + "/completion-gate",
        "JGV_UI_SMOKE_SLOW_READY": slowReadyPath,
        "JGV_UI_SMOKE_SLOW_RELEASE": slowReleasePath,
        "JGV_UI_SMOKE_STUBBORN_PID": stubbornPIDPath,
        "JGV_UI_TEST_APPEARANCE": environment["JGV_UI_TEST_APPEARANCE"] ?? "",
    ]
    // A direct child gives us the actual app PID before LaunchServices can
    // route anything to a registered copy, and keeps both streams in a file.
    let executable = URL(fileURLWithPath: appPath).appendingPathComponent("Contents/MacOS/JiGuangVisionMac")
    let arguments = ["-ApplePersistenceIgnoreState", "YES", "--jgv-ui-smoke-token=\(testToken)"]
    let process = Process()
    process.executableURL = executable
    process.currentDirectoryURL = URL(fileURLWithPath: testHome)
    process.environment = isolatedEnvironment
    process.arguments = arguments
    process.standardInput = FileHandle.nullDevice
    let appLog = URL(fileURLWithPath: testHome).appendingPathComponent(coreML ? "coreml.log" : "ncnn.log")
    do {
        try Data().write(to: appLog)
        let output = try FileHandle(forWritingTo: appLog)
        process.standardOutput = output
        process.standardError = output
        try process.run()
    } catch {
        fputs("界面冒烟测试失败：无法启动测试副本 \(error)\n", stderr)
        return 1
    }
    defer {
        if process.isRunning { _ = Darwin.kill(process.processIdentifier, SIGKILL) }
        process.waitUntilExit()
        if process.terminationStatus != 0, let log = try? String(contentsOf: appLog, encoding: .utf8) {
            print("测试进程退出码 \(process.terminationStatus)：\(log.suffix(1200))")
        }
    }
    func requireNormalExit() throws {
        let deadline = ContinuousClock.now + .seconds(2)
        while process.isRunning && ContinuousClock.now < deadline { pumpRunLoop(0.05) }
        guard !process.isRunning, process.terminationReason == .exit, process.terminationStatus == 0 else {
            throw SmokeFailure.message("隔离应用退出超时、异常退出或被强制终止")
        }
        print("\(coreML ? "Core ML" : "ncnn") 测试进程正常退出，退出码 0")
    }
    let launchDeadline = Date().addingTimeInterval(15)
    var child: NSRunningApplication?
    while process.isRunning && Date() < launchDeadline {
        if let app = NSRunningApplication(processIdentifier: process.processIdentifier),
           app.isFinishedLaunching, app.bundleIdentifier == "com.jiguang.visionmac.smoke-" + testToken {
            child = app
            break
        }
        pumpRunLoop(0.05)
    }
    guard let application = child else {
        fputs("界面冒烟测试失败：测试副本没有按隔离标识完成启动\n", stderr)
        return 1
    }
    _ = application.activate(options: [])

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
    let recoveryFile = URL(fileURLWithPath: stateRoot, isDirectory: true)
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

    // The processing panel has its own scroll view. Its result and failure
    // rows are lazy, so they have no AX elements until scrolled into view.
    func scrollProcessingDetails(to position: Double) throws {
        var node = try element("processing.failureCount")
        for _ in 0..<24 {
            if attribute(node, kAXRoleAttribute as CFString) as? String == kAXScrollAreaRole as String,
               let value = attribute(node, kAXVerticalScrollBarAttribute as CFString) {
                guard AXUIElementSetAttributeValue(value as! AXUIElement, kAXValueAttribute as CFString,
                                                   NSNumber(value: position)) == .success else {
                    throw SmokeFailure.message("无法滚动处理详情")
                }
                pumpRunLoop(0.25)
                return
            }
            guard let parent = attribute(node, kAXParentAttribute as CFString) else { break }
            node = parent as! AXUIElement
        }
        throw SmokeFailure.message("找不到处理详情滚动条")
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
        openConfiguration.addsToRecentItems = false
        openConfiguration.environment = isolatedEnvironment
        openConfiguration.arguments = arguments
        let opened = OSAllocatedUnfairLock<OpenResult?>(initialState: nil)
        NSWorkspace.shared.open(
            urls,
            withApplicationAt: URL(fileURLWithPath: appPath),
            configuration: openConfiguration
        ) { result, error in
            opened.withLock { $0 = OpenResult(application: result, error: error) }
        }
        guard let result = waitForOpen(opened, timeout: 10) else {
            throw SmokeFailure.message("无法向测试实例发送素材：打开文稿超时")
        }
        let openedApplication = result.application
        if let openedApplication,
           openedApplication.processIdentifier != application.processIdentifier {
            guard openedApplication.bundleURL?.resolvingSymlinksInPath() == application.bundleURL?.resolvingSymlinksInPath(),
                  openedApplication.bundleIdentifier == application.bundleIdentifier else {
                throw SmokeFailure.message("素材没有路由到隔离应用，已停止操作")
            }
            let terminated = terminate(openedApplication)
            throw SmokeFailure.message(
                terminated
                    ? "素材被发送到意外的新实例，已安全终止该实例"
                    : "素材被发送到意外的新实例，且该实例无法安全终止"
            )
        }
        if let error = result.error {
            throw SmokeFailure.message("无法向测试实例发送素材：\(error)")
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

    func verifyProbeCache() throws {
        let directory = goodInput.deletingLastPathComponent().appendingPathComponent("coreml")
        let video = directory.appendingPathComponent("cache-probe.mp4")
        func probes() -> Int {
            let log = try? String(contentsOfFile: testHome + "/probe-calls", encoding: .utf8)
            return log?.split(separator: "\n").count ?? 0
        }
        func showsFrames(_ frames: Int) -> Bool {
            guard let estimate = find(root, identifier: "settings.videoUpscaleEstimate") else { return false }
            return containsAccessibleText(estimate, "\(frames) 帧")
        }
        try press("mode.videoUpscale")
        try waitFor("视频超分模式", application: application) { isSelected("mode.videoUpscale") }
        try Data(contentsOf: directory.appendingPathComponent("10.mp4")).write(to: video, options: .atomic)
        try openDocuments([video])
        try waitFor("视频检查与估时共享探测", application: application) { showsFrames(10) && probes() == 1 }
        try press("mode.videoInterpolate")
        try waitFor("切出视频估时", application: application) {
            isSelected("mode.videoInterpolate") && find(root, identifier: "settings.videoUpscaleEstimate") == nil
        }
        try press("mode.videoUpscale")
        try waitFor("切回后从缓存恢复 10 帧估时", application: application) { showsFrames(10) }
        guard probes() == 1 else { throw SmokeFailure.message("同一版本视频被重复探测") }
        try press("queue.clear")
        try waitFor("移除旧视频", application: application) { find(root, identifier: "queue.list") == nil }
        try Data(contentsOf: directory.appendingPathComponent("20.mp4")).write(to: video, options: .atomic)
        try openDocuments([video])
        try waitFor("同路径新版本重新探测为 20 帧", application: application) { showsFrames(20) && probes() == 2 }
        print("视频元数据缓存通过：切换模式仍只探测 1 次，原路径 10 → 20 帧后探测共 \(probes()) 次")
    }

    func verifyCoreML() throws {
        let camera = goodInput.deletingLastPathComponent().appendingPathComponent("coreml/camera.png")
        let output = camera.deletingLastPathComponent().appendingPathComponent("JiGuang Vision Output/camera-AI-2x.png")
        let counts = URL(fileURLWithPath: stateRoot).appendingPathComponent("image-cache-counts-\(token.uuidString)")
        func cache() -> (reads: Int, hits: Int) {
            let values = (try? String(contentsOf: counts, encoding: .utf8))?.split(separator: " ").compactMap { Int($0) }
            guard let values, values.count == 2 else { return (-1, -1) }
            return (values[0], values[1])
        }
        func estimate() -> String {
            guard let target = find(root, identifier: "settings.imageUpscaleEstimate") else { return "" }
            return attribute(target, kAXValueAttribute as CFString) as? String ?? ""
        }
        guard let window = (attribute(root, kAXWindowsAttribute as CFString) as? [AXUIElement])?.first,
              setElementSize(window, CGSize(width: 1180, height: 820)) else {
            throw SmokeFailure.message("无法显示大图估时检查器")
        }
        try waitFor("图片检查器", application: application) {
            find(root, identifier: "settings.presets") != nil
        }
        try openDocuments([camera])
        try waitFor("大图按参考速度估时及轻量模型建议", application: application) {
            let value = estimate()
            return value.contains("24.4 MP") && value.contains("1 张图片") && value.contains("参考速度")
                && find(root, identifier: "settings.useFastImageModel") != nil
        }
        let initial = estimate()
        try require("settings.imageUpscaleEstimate", label: "预计 AI 超分耗时", role: kAXStaticTextRole as String)
        try require("settings.useFastImageModel", label: "改用照片快速（轻量）模型", enabled: true)
        try waitFor("预览与估时复用一次动图头读取", application: application) {
            cache().reads == 1 && cache().hits > 0
        }
        let hits = cache().hits
        try press("settings.useFastImageModel")
        try waitFor("改用原生 2× 轻量模型并更新耗时", application: application) {
            estimate().contains("24.4 MP") && estimate() != initial
                && find(root, identifier: "settings.useFastImageModel") == nil
                && cache().reads == 1 && cache().hits > hits
        }
        let fast = estimate()
        try press("settings.restoreDefaults")
        try waitFor("恢复默认估时和提速建议", application: application) {
            estimate() == initial && find(root, identifier: "settings.useFastImageModel") != nil
        }
        try press("settings.presets")
        let name = "照片 2× 极速"
        try waitFor("内置极速预设", application: application) {
            find(root, role: kAXMenuItemRole as String, name: name) != nil
        }
        guard let item = find(root, role: kAXMenuItemRole as String, name: name) else {
            throw SmokeFailure.message("找不到极速预设菜单项")
        }
        try press(item, description: name)
        try waitFor("预设与改用按钮的模型、耗时一致", application: application) {
            guard let presets = find(root, identifier: "settings.presets"),
                  let model = find(root, identifier: "settings.upscaleModel") else { return false }
            return containsAccessibleText(presets, name) && containsAccessibleText(model, "照片快速（轻量）")
                && estimate() == fast && cache().reads == 1
        }
        print("大图估时通过：\(initial) → \(fast)，读取/命中 \(cache())")
        try press("processing.start")
        try waitFor("Core ML 实际完成大图超分", application: application, timeout: 180) {
            description("processing.stage") == "全部完成" && FileManager.default.fileExists(atPath: output.path)
                && find(root, identifier: "queue.list") == nil
        }
        guard imageHasPixelSize(output, width: 12096, height: 8064),
              !FileManager.default.fileExists(atPath: testHome + "/ncnn-calls") else {
            throw SmokeFailure.message("极速预设未使用 Core ML 或输出非 12096×8064")
        }
        let reads = cache().reads
        try Data(contentsOf: goodInput).write(to: camera, options: .atomic)
        try openDocuments([camera])
        try waitFor("同路径源文件替换后刷新缓存和估时", application: application) {
            guard let dimensions = find(root, identifier: "workspace.preview.dimensions") else { return false }
            return containsAccessibleText(dimensions, "24 × 20") && cache().reads == reads + 1
                && estimate().contains("0.0 MP") && find(root, identifier: "settings.useFastImageModel") == nil
        }
        print("默认 Core ML 极速预设通过：6048×4032 → 12096×8064，同路径改写后为 24×20，读取/命中 \(cache())")
        try press("queue.clear")
        try waitFor("清空极速预设现场", application: application) { find(root, identifier: "queue.list") == nil }
    }

    do {
        // AppKit sometimes finishes launching with an empty window list.
        // Deliver the ordinary reopen event to the same disposable bundle.
        let firstWindowDeadline = Date().addingTimeInterval(2)
        while (attribute(root, kAXWindowsAttribute as CFString) as? [AXUIElement] ?? []).isEmpty,
              Date() < firstWindowDeadline {
            pumpRunLoop(0.05)
        }
        if (attribute(root, kAXWindowsAttribute as CFString) as? [AXUIElement] ?? []).isEmpty {
            let reopen = NSWorkspace.OpenConfiguration()
            reopen.createsNewApplicationInstance = false
            reopen.addsToRecentItems = false
            reopen.environment = isolatedEnvironment
            reopen.arguments = arguments
            let result = OSAllocatedUnfairLock<OpenResult?>(initialState: nil)
            NSWorkspace.shared.openApplication(at: URL(fileURLWithPath: appPath), configuration: reopen) { app, error in
                result.withLock { $0 = OpenResult(application: app, error: error) }
            }
            guard waitForOpen(result, timeout: 10)?.application?.processIdentifier == application.processIdentifier else {
                throw SmokeFailure.message("重新打开未返回同一隔离实例")
            }
            print("已向同一测试实例发送重新打开事件")
        }
        try waitFor("主窗口可访问", application: application) {
            find(root, identifier: "mode.imageUpscale") != nil
        }
        if coreML {
            try verifyCoreML()
            try verifyProbeCache()
            guard terminate(application) else { throw SmokeFailure.message("Core ML 测试实例无法退出") }
            try requireNormalExit()
            return 0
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
        guard try String(contentsOfFile: testHome + "/ncnn-calls", encoding: .utf8).hasPrefix("ncnn\n") else {
            throw SmokeFailure.message("慢任务未经过受控 ncnn 路径")
        }
        // Judge hide() by the observed state. Never activate another app.
        _ = application.hide()
        try waitFor("应用进入后台", application: application) { !application.isActive }
        try FileManager.default.removeItem(at: completionGate)
        let badgeLog = URL(fileURLWithPath: stateRoot).appendingPathComponent("completion-badge.log")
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
        try scrollProcessingDetails(to: 1)
        try waitFor("失败明细行进入可见区域", application: application) {
            find(root, identifier: "processing.failure.0.filename") != nil
                && find(root, identifier: "processing.failure.0.message") != nil
        }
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
        try scrollProcessingDetails(to: 1)
        try waitFor("脱敏与完整复制入口", application: application) {
            find(root, identifier: "processing.copyLog") != nil
                && find(root, identifier: "processing.copyFullLog") != nil
        }
        guard FileManager.default.fileExists(atPath: stateRoot + "/image-cache-counts-" + token.uuidString) else {
            throw SmokeFailure.message("测试应用未确认本轮专属剪贴板，已停止复制")
        }
        let pasteboard = NSPasteboard(name: .init("com.jiguang.visionmac.diagnostics.\(token.uuidString)"))
        defer { pasteboard.releaseGlobally() }
        try press("processing.copyLog")
        try waitFor("脱敏摘要复制完成", application: application) {
            find(root, role: kAXButtonRole as String, name: "好") != nil
        }
        let redactedClipboard = pasteboard.string(forType: .string) ?? ""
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
        guard pasteboard.string(forType: .string) == redactedClipboard else {
            throw SmokeFailure.message("取消完整日志复制后仍改写了测试剪贴板")
        }
        try press("processing.copyFullLog")
        try waitFor("再次显示完整日志确认框", application: application) {
            find(root, role: kAXButtonRole as String, name: "复制完整日志") != nil
        }
        guard let confirmCopy = find(root, role: kAXButtonRole as String, name: "复制完整日志") else {
            throw SmokeFailure.message("找不到完整日志确认按钮")
        }
        try press(confirmCopy, description: "确认复制测试日志")
        try waitFor("完整日志仅写入本轮专属剪贴板", application: application) {
            guard let raw = pasteboard.string(forType: .string) else { return false }
            return raw != redactedClipboard && raw.contains("broken.png")
                && find(root, role: kAXButtonRole as String, name: "好") != nil
        }
        guard let dismissFullCopy = find(root, role: kAXButtonRole as String, name: "好") else {
            throw SmokeFailure.message("找不到完整复制完成提示")
        }
        try press(dismissFullCopy, description: "关闭完整复制提示")
        print("专属剪贴板通过：脱敏、取消确认后保持原值、确认后写入夹具原始日志")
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
        try scrollProcessingDetails(to: 0)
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
            if CGPreflightScreenCaptureAccess(), let number = windows.first(where: {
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
        try requireNormalExit()
    } catch {
        failure = String(describing: error)
        var rawWindows: CFTypeRef?
        let status = AXUIElementCopyAttributeValue(root, kAXWindowsAttribute as CFString, &rawWindows)
        let windowCount = (rawWindows as? [AXUIElement])?.count ?? 0
        print("失败现场：\(coreML ? "Core ML" : "ncnn")，进程 \(application.processIdentifier)，前台 \(application.isActive)，窗口数 \(windowCount)，AX \(status.rawValue)")
        let ownedWindows = (CGWindowListCopyWindowInfo(.optionAll, 0) as? [[String: Any]] ?? []).filter {
            ($0[kCGWindowOwnerPID as String] as? Int32) == application.processIdentifier
                && ($0[kCGWindowLayer as String] as? Int) == 0
        }
        print("测试进程的普通窗口数：\(ownedWindows.count)")
        if let log = try? String(contentsOf: appLog, encoding: .utf8) {
            print("隔离应用日志：\(log.suffix(1200))")
        }
        if let window = (attribute(root, kAXWindowsAttribute as CFString) as? [AXUIElement])?.first {
            print("失败现场窗口尺寸：\(String(describing: elementSize(window)))")
        }
        for identifier in [
            "toolbar.inspector", "mode.group", "workspace.inspector", "workspace.inspector.close",
            "workspace.queue.resize", "queue.list", "workspace.preview.dimensions", "settings.presets",
            "settings.upscaleModel", "settings.imageUpscaleEstimate", "settings.useFastImageModel",
            "settings.videoUpscaleEstimate", "processing.stage", "processing.stageDetail",
        ] {
            if let target = find(root, identifier: identifier) {
                print("失败现场 \(identifier)：focused=\(String(describing: attribute(target, kAXFocusedAttribute as CFString))) value=\(String(describing: attribute(target, kAXValueAttribute as CFString))) description=\(String(describing: attribute(target, kAXValueDescriptionAttribute as CFString)))")
            } else { print("失败现场 \(identifier)：不存在") }
        }
        let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], 0) as? [[String: Any]] ?? []
        if CGPreflightScreenCaptureAccess(),
           let window = windows.first(where: { ($0[kCGWindowOwnerPID as String] as? Int32) == application.processIdentifier }),
           let number = window[kCGWindowNumber as String] as? UInt32 {
            let capture = Process()
            capture.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
            capture.arguments = ["-x", "-o", "-l", String(number), URL(fileURLWithPath: testHome).appendingPathComponent("failure.png").path]
            if (try? capture.run()) != nil { capture.waitUntilExit() }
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

alarm(600)
let coreMLResult = runSmokeTest(coreML: true)
let ncnnResult = runSmokeTest(coreML: false)
exit(coreMLResult == 0 && ncnnResult == 0 ? 0 : 1)
SWIFT

"$script_dir/update-local-test.sh" "$source_app_path" </dev/null
