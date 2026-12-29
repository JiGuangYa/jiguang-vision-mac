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
    let automaticFaces: Bool
    let featherRadius: Int
    let existing: ImageProtectionSelection?
    let save: (ImageProtectionSelection, Int) -> Bool
    let close: () -> Void
    @State private var loaded: ProtectionEditorMedia?
    @State private var history = ImageProtectionHistory()
    private var regions: [ImageProtectionRectangle] { history.regions }
    private var selected: UUID? { history.selected }
    @State private var dragBox: ImageProtectionRectangle?
    @State private var error: String?
    @State private var notice: String?
    @State private var saving = false
    @State private var loadTask: Task<Void, Never>?
    @State private var saveTask: Task<Void, Never>?

    var body: some View {
        VStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 5) {
                Text("文字、人脸与细节保护").font(.title3.weight(.semibold))
                Text(request.input.lastPathComponent).font(.caption).lineLimit(1).truncationMode(.middle)
                    .help(request.input.path).accessibilityIdentifier("protection.inputName")
                Text("拖动添加手动框，点选实线框后可微调或删除。橙色虚线为文字，绿色点线为人脸。")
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
                    ForEach(loaded.faces) { box in
                        outline(box, size: size, automatic: true, face: true)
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
                                history.put(box)
                            })
                        .simultaneousGesture(SpatialTapGesture().onEnded { value in
                            guard !saving, size.width > 0, size.height > 0 else { return }
                            history.select(at: CGPoint(x: value.location.x / size.width, y: value.location.y / size.height))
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
            ProgressView("加载原图与保护区域…").frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private func outline(_ box: ImageProtectionRectangle, size: CGSize, automatic: Bool, face: Bool = false) -> some View {
        Rectangle().strokeBorder(face ? Color.green : automatic ? Color.orange : Color.accentColor,
            style: StrokeStyle(lineWidth: box.id == selected ? 3 : 2, dash: face ? [2, 3] : automatic ? [5, 3] : []))
            .background(automatic ? Color.clear : Color.accentColor.opacity(0.08))
            .frame(width: size.width * box.width, height: size.height * box.height)
            .offset(x: size.width * box.x, y: size.height * box.y)
            .allowsHitTesting(false).accessibilityHidden(true)
    }

    private var regionControls: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Button("撤销") { history.undo() }
                    .keyboardShortcut("z").disabled(!history.canUndo)
                    .accessibilityIdentifier("protection.undo")
                Button("重做") { history.redo() }
                    .keyboardShortcut("z", modifiers: [.command, .shift]).disabled(!history.canRedo)
                    .accessibilityIdentifier("protection.redo")
                Spacer()
                Stepper("本批次羽化 \(history.radius) 输出像素", value: Binding(
                    get: { history.radius }, set: { history.setRadius($0) }
                ), in: PhotoFidelityProcessor.featherRange)
                .disabled(loaded == nil).fixedSize()
                .accessibilityLabel("本批次保护框外侧羽化半径")
                .accessibilityValue("\(history.radius) 个输出像素")
                .accessibilityIdentifier("protection.feather")
            }
            HStack {
                Button("添加区域") {
                    let box = ImageProtectionRectangle(x: 0.25, y: 0.25, width: 0.5, height: 0.5)
                    history.put(box)
                }.disabled(loaded == nil || regions.count >= 32)
                    .accessibilityIdentifier("protection.add")
                if !regions.isEmpty {
                    Picker("当前区域", selection: $history.selected) {
                        Text("未选择").tag(UUID?.none)
                        ForEach(Array(regions.enumerated()), id: \.element.id) { index, box in
                            Text("区域 \(index + 1)").tag(Optional(box.id))
                        }
                    }.frame(maxWidth: 160).accessibilityIdentifier("protection.selection")
                    Button("删除区域") { history.deleteSelected() }
                        .keyboardShortcut(.delete, modifiers: [])
                        .disabled(selected == nil).accessibilityIdentifier("protection.remove")
                    Button("清空") { history.clear() }
                }
                Spacer()
                Text(automaticProtection || automaticFaces
                     ? "预估文字 \(loaded?.automatic.count ?? 0) · 人脸 \(loaded?.faces.count ?? 0)" : "自动检测未开启")
                    .font(.caption).foregroundStyle(.secondary)
            }
            if let box = regions.first(where: { $0.id == selected }) {
                HStack(spacing: 16) {
                    adjustment("左", field: \.x, box: box)
                    adjustment("上", field: \.y, box: box)
                    adjustment("宽", field: \.width, box: box)
                    adjustment("高", field: \.height, box: box)
                }.id(box.id)
            }
        }.disabled(saving)
    }

    private func adjustment(_ label: String, field: WritableKeyPath<ImageProtectionRectangle, Double>, box target: ImageProtectionRectangle) -> some View {
        Stepper(value: Binding(get: {
            (regions.first(where: { $0.id == target.id }) ?? target)[keyPath: field] * 100
        }, set: { value in
            guard !saving, selected == target.id, var box = regions.first(where: { $0.id == target.id }) else { return }
            box[keyPath: field] = min(1, max(field == \.width || field == \.height ? 0.01 : 0, value / 100))
            box.x = min(box.x, 1 - box.width); box.y = min(box.y, 1 - box.height)
            history.put(box)
        }), in: (field == \.width || field == \.height ? 1 : 0)...100, step: 1) {
            Text("\(label) \(Int((target[keyPath: field] * 100).rounded()))%")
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
                let payload = try await ImageProtectionAnalysisService.shared.load(input, automatic: automatic, faces: automaticFaces)
                try Task.checkCancellation()
                loaded = payload
                if let existing, existing.sourceSHA256 == payload.hash {
                    history = ImageProtectionHistory(regions: existing.rectangles, radius: featherRadius)
                    if history.regions != existing.rectangles {
                        notice = "旧记录含无效或重复区域，请检查保留的保护框后再保存。"
                    }
                } else {
                    history = ImageProtectionHistory(radius: featherRadius)
                    if existing != nil { notice = "源文件已变化，旧保护框未载入。请重新框选。" }
                }
                if payload.detectionFailed { notice = "自动检测暂不可用；仍可手动框选，或关闭自动保护后处理。" }
            } catch { if !Task.isCancelled { self.error = error.localizedDescription } }
        }
    }

    private func commit() {
        guard let loaded, !saving else { return }
        saving = true; error = nil
        let input = request.input, draft = regions, hash = loaded.hash, radius = history.radius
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
                if save(ImageProtectionSelection(input: input, sourceSHA256: hash, rectangles: draft), radius) { close() }
                else { error = "设置已锁定或区域超过保存上限，未保存。" }
            } catch { if !Task.isCancelled { self.error = error.localizedDescription } }
        }
    }
}
