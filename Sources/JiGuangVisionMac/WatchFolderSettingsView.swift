import JiGuangVisionCore
import SwiftUI

struct WatchFolderEntry: View {
    @ObservedObject var service: WatchFolderService
    let open: () -> Void

    var body: some View {
        HStack {
            Label("监视文件夹", systemImage: "folder.badge.gearshape")
            Spacer()
            Text(service.issue != nil || service.scanFailed || (service.heldCount > 0 && service.run == nil)
                 ? "需要检查" : (service.enabled ? "已启用" : "已停用"))
                .foregroundStyle(.secondary)
            Button("设置…", action: open).disabled(service.isLoading)
                .keyboardShortcut("w", modifiers: [.command, .control])
                .accessibilityLabel("设置监视文件夹")
                .accessibilityHint("选择监视目录、处理预设和输出目录，或停止自动处理")
                .accessibilityIdentifier("settings.watchFolder")
        }
    }
}

struct WatchFolderSettingsView: View {
    @ObservedObject var model: AppModel
    @ObservedObject var service: WatchFolderService
    @Environment(\.dismiss) private var dismiss
    @State private var input: URL?
    @State private var output: URL?
    @State private var presetID: UUID?

    private var presets: [ProcessingPreset] {
        var list = model.availablePresets
        if let saved = service.configuration?.preset, !list.contains(where: { $0.id == saved.id }) {
            list.append(saved)
        }
        return list
    }

    private var changedSnapshot: ProcessingPreset? {
        guard let saved = service.configuration?.preset,
              presets.contains(where: { $0.id == saved.id && $0 != saved }) else { return nil }
        return saved
    }

    private var preset: ProcessingPreset? {
        if presetID == nil { return changedSnapshot }
        return presets.first { $0.id == presetID }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("监视文件夹").font(.title2.bold()).accessibilityAddTraits(.isHeader)
            Form {
                Section("本地自动处理") {
                    directoryRow("监视目录", selection: $input, isOutput: false)
                    Picker("处理预设", selection: $presetID) {
                        if let snapshot = changedSnapshot {
                            Text("保存时的\(snapshot.name) · \(snapshot.mode.title)").tag(UUID?.none)
                        } else if presetID == nil {
                            Text("请选择预设").tag(UUID?.none)
                        }
                        ForEach(presets) { item in
                            Text("\(item.name) · \(item.mode.title)").tag(Optional(item.id))
                        }
                    }
                    .accessibilityIdentifier("watch.preset")
                    directoryRow("输出目录", selection: $output, isOutput: true)
                    Text("仅在应用运行时扫描。启用后，已有和新加入的同类素材都会在连续三次检查稳定后排队。输出可放在监视目录的子目录中，原文件保持不变。")
                        .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
                .disabled(service.isSaving)
                Section("监视状态") {
                    Text(service.status).textSelection(.enabled)
                        .accessibilityLabel("监视状态，\(service.status)").accessibilityIdentifier("watch.status")
                    if let issue = service.issue {
                        Label(issue, systemImage: "exclamationmark.triangle").textSelection(.enabled)
                            .accessibilityIdentifier("watch.issue")
                    }
                    if service.heldCount > 0 && service.run == nil {
                        Button("重新检查未完成素材（\(service.heldCount)）") {
                            Task { await service.retry() }
                        }
                        .disabled(!service.canRetry)
                        .accessibilityHint("请先核实输出并处理恢复卡片，避免重复。文件已更改时会自动检查。")
                        .accessibilityIdentifier("watch.retry")
                    }
                    if service.enabled {
                        Button("停用监视") { Task { await service.disable() } }
                            .keyboardShortcut("d", modifiers: [.command, .shift])
                            .accessibilityHint("停止后续扫描，保留当前队列、结果和监视设置")
                            .accessibilityIdentifier("watch.disable")
                    }
                }
            }
            .formStyle(.grouped)
            HStack {
                Button("关闭") { dismiss() }.keyboardShortcut(.cancelAction)
                    .accessibilityIdentifier("watch.close")
                Spacer()
                Button("保存并停用") { save(enabled: false) }
                    .disabled(!canSave).accessibilityIdentifier("watch.save")
                Button("保存并启用") { save(enabled: true) }
                    .keyboardShortcut(.defaultAction)
                    .disabled(!canSave).accessibilityIdentifier("watch.enable")
            }
        }
        .padding(20)
        .frame(width: 510, height: 448)
        .onAppear {
            input = service.configuration?.input
            output = service.configuration?.output
            presetID = changedSnapshot == nil ? (service.configuration?.preset.id ?? presets.first?.id) : nil
        }
    }

    private func directoryRow(_ name: String, selection: Binding<URL?>, isOutput: Bool) -> some View {
        HStack {
            Text(name)
            Spacer()
            Text(selection.wrappedValue?.path ?? "尚未选择")
                .lineLimit(1).truncationMode(.middle).foregroundStyle(.secondary)
                .help(selection.wrappedValue?.path ?? name)
            Button(selection.wrappedValue == nil ? "选择…" : "重新选择…") {
                if let picked = model.chooseWatchFolder(output: isOutput) { selection.wrappedValue = picked }
            }
            .keyboardShortcut(isOutput ? "o" : "i", modifiers: [.command, .option])
            .accessibilityLabel("选择或重新授权\(name)")
            .accessibilityIdentifier(isOutput ? "watch.output" : "watch.input")
        }
    }

    private var canSave: Bool { !service.isSaving && input != nil && output != nil && preset != nil }

    private func save(enabled: Bool) {
        guard let input, let output, let preset else { return }
        Task { await service.configure(input: input, output: output, preset: preset, enabled: enabled) }
    }
}
