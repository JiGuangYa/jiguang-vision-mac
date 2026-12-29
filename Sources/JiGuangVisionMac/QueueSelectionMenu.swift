import JiGuangVisionCore
import SwiftUI

struct QueueSelectionMenu: View {
    @ObservedObject var model: AppModel

    var body: some View {
        Menu {
            Menu("将预设锁定到选中项") {
                ForEach(model.availablePresets.filter { $0.mode.expectsImages == model.mode.expectsImages }) { preset in
                    Button(preset.name) { model.lockQueueSelection(to: preset) }
                        .accessibilityLabel("将\(preset.name)锁定到选中项")
                        .accessibilityIdentifier("queue.lock.\(preset.id)")
                }
            }
            .disabled(!model.canEditQueueSelection)
            Button("解除锁定，跟随当前设置") { model.lockQueueSelection(to: nil) }
                .disabled(!model.canEditQueueSelection || !model.queueSelection.contains { model.queuePresetLocks[$0] != nil })
                .accessibilityIdentifier("queue.unlock")
            Divider()
            Button("重置选中项的失败状态", action: model.resetQueueSelection)
                .disabled(model.isProcessing || !model.canEditQueueSelection
                          || !model.failedItems.contains { model.queueSelection.contains($0.input) })
                .accessibilityIdentifier("queue.resetSelected")
            Button("从队列移除选中项") { model.removeQueueItems(model.selectedQueueItems) }
                .disabled(!model.canEditQueueSelection)
                .accessibilityIdentifier("queue.removeSelected")
        } label: {
            Label("已选 \(model.queueSelection.count)", systemImage: "checklist")
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
        .accessibilityLabel("批量操作，已选 \(model.queueSelection.count) 个素材")
        .accessibilityHint("锁定预设、重置失败状态或移除选中项")
        .accessibilityIdentifier("queue.selectionMenu")
        .help("按住 ⌘ 或 ⇧ 可多选。已锁定项保留预设参数，输出目录、命名和单文件选区仍沿用当前设置。")
    }
}
