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

cleanup() {
  local candidate_pid=""
  local scanned_pid=""

  if [[ -n "$pid_file" && -f "$pid_file" ]]; then
    candidate_pid="$(tr -d '[:space:]' < "$pid_file")"
  fi
  if [[ -z "$candidate_pid" && -n "$test_token" ]]; then
    for _ in {1..30}; do
      while read -r scanned_pid; do
        if owns_test_process "$scanned_pid"; then
          candidate_pid="$scanned_pid"
          break
        fi
      done < <(pgrep -x -U "$current_uid" JiGuangVisionMac || true)
      [[ -n "$candidate_pid" ]] && break
      sleep 0.1
    done
  fi
  if [[ -n "$candidate_pid" ]] && owns_test_process "$candidate_pid"; then
    kill -TERM "$candidate_pid" 2>/dev/null || true
    for _ in {1..30}; do
      owns_test_process "$candidate_pid" || break
      sleep 0.1
    done
    if owns_test_process "$candidate_pid"; then
      kill -KILL "$candidate_pid" 2>/dev/null || true
    fi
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

JGV_UI_TEST_APP_PATH="$app_path" \
JGV_UI_TEST_HOME="$test_home" \
JGV_UI_TEST_TOKEN="$test_token" \
JGV_UI_TEST_PID_FILE="$pid_file" \
swift - <<'SWIFT'
import AppKit
import ApplicationServices
import Darwin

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

func runSmokeTest() -> Int32 {
    guard AXIsProcessTrusted() else {
        fputs("界面冒烟测试失败：当前终端没有“辅助功能”权限，请在系统设置 → 隐私与安全性 → 辅助功能中授权后重试\n", stderr)
        return 1
    }

    let environment = ProcessInfo.processInfo.environment
    guard let appPath = environment["JGV_UI_TEST_APP_PATH"],
          let testHome = environment["JGV_UI_TEST_HOME"],
          let testToken = environment["JGV_UI_TEST_TOKEN"],
          let pidFile = environment["JGV_UI_TEST_PID_FILE"] else {
        fputs("界面冒烟测试失败：缺少隔离启动参数\n", stderr)
        return 1
    }

    let configuration = NSWorkspace.OpenConfiguration()
    configuration.createsNewApplicationInstance = true
    configuration.environment = [
        "CFFIXED_USER_HOME": testHome,
        "CFPREFERENCES_AVOID_DAEMON": "1",
        "JGV_UI_SMOKE_TEST_ROOT": testHome,
    ]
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
    print("界面冒烟测试通过：隔离用户状态，关键控件可访问，任务与高级设置切换正确")
    return 0
}

exit(runSmokeTest())
SWIFT
