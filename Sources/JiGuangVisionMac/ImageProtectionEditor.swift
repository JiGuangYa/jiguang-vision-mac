import AppKit
import JiGuangVisionCore
import SwiftUI

struct ImageProtectionEditorRequest: Identifiable {
    let id = UUID()
    let input: URL
}

/// Editing is transactional: Cancel never changes the queue's processing recipe.
/// Explicitly main-actor isolated: the macOS 14 SDK isolates only `body`, so
/// the load and save tasks would otherwise capture a non-Sendable view.
@MainActor
struct ImageProtectionEditor: View {
    let request: ImageProtectionEditorRequest
    let parentSize: CGSize
    let automaticProtection: Bool
    let existing: ImageProtectionSelection?
    let save: (ImageProtectionSelection) -> Bool
    let close: () -> Void
    @State private var loaded: ProtectionEditorMedia?
    @State private var regions: [ImageProtectionRectangle] = []
    @State private var selected: UUID?
    @State private var dragBox: ImageProtectionRectangle?
    @State private var error: String?
    @State private var notice: String?
    @State private var saving = false
    @State private var loadTask: Task<Void, Never>?
    @State private var saveTask: Task<Void, Never>?

    var body: some View {
        VStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 5) {
                Text("文字与细节保护").font(.title3.weight(.semibold))
                Text(request.input.lastPathComponent).font(.caption).lineLimit(1).truncationMode(.middle)
                    .help(request.input.path).accessibilityIdentifier("protection.inputName")
                Text("拖动框选要保留原图的区域，也可添加区域后用下方百分比微调。自动文字区为虚线，手动区为实线。")
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                if let notice { Text(notice).font(.caption).foregroundStyle(.orange) }
                if let error { Text(error).font(.caption).foregroundStyle(.red).accessibilityIdentifier("protection.error") }
            }.frame(maxWidth: .infinity, alignment: .leading).padding(16)
            Divider()
            canvas.padding(12).frame(maxWidth: .infinity, maxHeight: .infinity)
            Divider()
            regionControls.padding(12)
            Divider()
            HStack {
                Text("\(regions.count)/32 个手动区域").font(.caption).foregroundStyle(.secondary)
                Spacer()
                Button("取消", action: close).keyboardShortcut(.cancelAction)
                    .accessibilityIdentifier("protection.cancel")
                Button(saving ? "检查源文件…" : "保存区域", action: commit)
                    .keyboardShortcut(.defaultAction)
                    .disabled(loaded == nil || saving)
                    .accessibilityIdentifier("protection.save")
            }.padding(14).background(.bar)
        }
        .frame(width: min(980, max(640, parentSize.width - 80)), height: min(680, max(500, parentSize.height - 100)))
        .background(Color(nsColor: .windowBackgroundColor))
        .onAppear(perform: load)
        .onDisappear { loadTask?.cancel(); saveTask?.cancel() }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("protection.editor")
    }

    @ViewBuilder private var canvas: some View {
        if let loaded {
            GeometryReader { viewport in
                let ratio = CGFloat(loaded.media.image.width) / CGFloat(loaded.media.image.height)
                let width = min(viewport.size.width, viewport.size.height * ratio)
                let size = CGSize(width: width, height: width / ratio)
                ZStack(alignment: .topLeading) {
                    PreviewImageSurface(image: loaded.media.image).frame(width: size.width, height: size.height)
                    ForEach(loaded.automatic) { box in
                        outline(box, size: size, automatic: true)
                    }
                    ForEach(regions) { box in
                        outline(box, size: size, automatic: false)
                    }
                    if let dragBox { outline(dragBox, size: size, automatic: false) }
                    Color.clear.contentShape(Rectangle())
                        .gesture(DragGesture(minimumDistance: 2, coordinateSpace: .local)
                            .onChanged { value in
                                guard !saving, regions.count < 32 else { return }
                                dragBox = rectangle(from: value.startLocation, to: value.location, in: size)
                            }
                            .onEnded { value in
                                defer { dragBox = nil }
                                guard !saving, regions.count < 32,
                                      let box = rectangle(from: value.startLocation, to: value.location, in: size) else { return }
                                regions.append(box); selected = box.id
                            })
                        .accessibilityLabel("素材保护区域画布")
                        .accessibilityHint("可拖动框选，或使用添加区域按钮和百分比微调")
                        .accessibilityIdentifier("protection.canvas")
                }.frame(width: size.width, height: size.height)
                 .position(x: viewport.size.width / 2, y: viewport.size.height / 2)
            }
            .background(Color(nsColor: .underPageBackgroundColor))
        } else if error != nil {
            VStack { Image(systemName: "exclamationmark.triangle"); Button("重新加载", action: load) }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            ProgressView("加载原图与文字位置…").frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private func outline(_ box: ImageProtectionRectangle, size: CGSize, automatic: Bool) -> some View {
        Rectangle().strokeBorder(automatic ? Color.orange : Color.accentColor,
            style: StrokeStyle(lineWidth: box.id == selected ? 3 : 2, dash: automatic ? [5, 3] : []))
            .background(automatic ? Color.clear : Color.accentColor.opacity(0.08))
            .frame(width: size.width * box.width, height: size.height * box.height)
            .offset(x: size.width * box.x, y: size.height * box.y)
            .allowsHitTesting(false).accessibilityHidden(true)
    }

    private var regionControls: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Button("添加区域") {
                    let box = ImageProtectionRectangle(x: 0.25, y: 0.25, width: 0.5, height: 0.5)
                    regions.append(box); selected = box.id
                }.disabled(loaded == nil || regions.count >= 32)
                    .accessibilityIdentifier("protection.add")
                if !regions.isEmpty {
                    Picker("当前区域", selection: $selected) {
                        ForEach(Array(regions.enumerated()), id: \.element.id) { index, box in
                            Text("区域 \(index + 1)").tag(Optional(box.id))
                        }
                    }.frame(maxWidth: 160).accessibilityIdentifier("protection.selection")
                    Button("删除区域") { regions.removeAll { $0.id == selected }; selected = regions.last?.id }
                        .disabled(selected == nil).accessibilityIdentifier("protection.remove")
                    Button("清空") { regions = []; selected = nil }
                }
                Spacer()
                Text(automaticProtection ? "自动检测：\(loaded?.automatic.count ?? 0) 区（预估）" : "自动检测未开启")
                    .font(.caption).foregroundStyle(.secondary)
            }
            if let index = regions.firstIndex(where: { $0.id == selected }) {
                HStack(spacing: 16) {
                    adjustment("左", field: \.x, index: index)
                    adjustment("上", field: \.y, index: index)
                    adjustment("宽", field: \.width, index: index)
                    adjustment("高", field: \.height, index: index)
                }
            }
        }.disabled(saving)
    }

    private func adjustment(_ label: String, field: WritableKeyPath<ImageProtectionRectangle, Double>, index: Int) -> some View {
        Stepper(value: Binding(get: { regions.indices.contains(index) ? regions[index][keyPath: field] * 100 : 0 }, set: { value in
            guard regions.indices.contains(index) else { return }
            var box = regions[index]
            box[keyPath: field] = min(1, max(field == \.width || field == \.height ? 0.01 : 0, value / 100))
            box.x = min(box.x, 1 - box.width); box.y = min(box.y, 1 - box.height)
            if box.isValid { regions[index] = box }
        }), in: (field == \.width || field == \.height ? 1 : 0)...100, step: 1) {
            Text("\(label) \(Int((regions[index][keyPath: field] * 100).rounded()))%")
                .monospacedDigit().font(.caption)
        }.accessibilityLabel("保护区域\(label)百分比")
         .accessibilityIdentifier("protection.adjust.\(label)")
    }

    private func rectangle(from start: CGPoint, to end: CGPoint, in size: CGSize) -> ImageProtectionRectangle? {
        guard size.width > 0, size.height > 0 else { return nil }
        let a = CGPoint(x: min(1, max(0, start.x / size.width)), y: min(1, max(0, start.y / size.height)))
        let b = CGPoint(x: min(1, max(0, end.x / size.width)), y: min(1, max(0, end.y / size.height)))
        let box = ImageProtectionRectangle(x: min(a.x, b.x), y: min(a.y, b.y), width: abs(a.x - b.x), height: abs(a.y - b.y))
        return box.width * size.width >= 3 && box.height * size.height >= 3 && box.isValid ? box : nil
    }

    private func load() {
        loadTask?.cancel(); loaded = nil; error = nil; notice = nil
        let input = request.input, automatic = automaticProtection
        loadTask = Task {
            do {
                let payload = try await ImageProtectionAnalysisService.shared.load(input, automatic: automatic)
                try Task.checkCancellation()
                loaded = payload
                if let existing, existing.sourceSHA256 == payload.hash {
                    regions = existing.rectangles; selected = regions.first?.id
                } else {
                    regions = []; selected = nil
                    if existing != nil { notice = "源文件已变化，旧保护框未载入。请重新框选。" }
                }
                if payload.detectionFailed { notice = "自动检测暂不可用；仍可手动框选，或关闭自动保护后处理。" }
            } catch is CancellationError { } catch { self.error = error.localizedDescription }
        }
    }

    private func commit() {
        guard let loaded, !saving else { return }
        saving = true; error = nil
        let input = request.input, draft = regions, hash = loaded.hash
        saveTask = Task {
            defer { saving = false }
            do {
                let hashTask = Task.detached(priority: .utility) { try PhotoFidelityProcessor.sourceSHA256(input) }
                let current = try await withTaskCancellationHandler { try await hashTask.value } onCancel: { hashTask.cancel() }
                try Task.checkCancellation()
                guard current == hash else {
                    error = "源文件已改变，尚未保存保护区域。请取消并重新打开面板后重新框选。"
                    return
                }
                if save(ImageProtectionSelection(input: input, sourceSHA256: hash, rectangles: draft)) { close() }
                else { error = "设置已锁定或区域超过保存上限，未保存。" }
            } catch is CancellationError { } catch { self.error = error.localizedDescription }
        }
    }
}
