import SwiftUI
import AppKit
import PelicanCore

@MainActor final class HistoryComparison: ObservableObject {
    let records: [ResultRecord]
    @Published var left: UUID?
    @Published var right: UUID?

    init(_ history: [ResultRecord]) {
        let candidates = history.filter { $0.status == .success }.sorted { $0.startedAt > $1.startedAt }
        records = candidates
        for (index, latest) in candidates.enumerated() {
            if let previous = candidates.dropFirst(index + 1).first(where: { Self.sameConditions(latest, $0) }) {
                left = latest.id
                right = previous.id
                return
            }
        }
        left = candidates.first?.id
    }

    static func sameConditions(_ lhs: ResultRecord, _ rhs: ResultRecord) -> Bool {
        guard lhs.configurationKnown, rhs.configurationKnown, lhs.seriesID == rhs.seriesID,
              lhs.returnedModel == rhs.returnedModel else { return false }
        if lhs.providerId == .compatible {
            guard let a = lhs.requestConfiguration, let b = rhs.requestConfiguration else { return false }
            return a.baseURL == b.baseURL && a.tokenLimitField == b.tokenLimitField
        }
        return true
    }
}

@MainActor final class ComparisonWindow {
    static let shared = ComparisonWindow()
    private var window: NSWindow?

    func show(_ model: AppModel) {
        let view = HistoryComparisonView(model: model, comparison: HistoryComparison(model.records))
        if let window {
            window.contentViewController = NSHostingController(rootView: view)
        } else {
            let created = NSWindow(contentViewController: NSHostingController(rootView: view))
            created.isReleasedWhenClosed = false
            created.setContentSize(NSSize(width: 920, height: 470))
            created.center()
            window = created
        }
        window?.title = model.l("历史对照", "Compare history")
        window?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }
}

struct HistoryComparisonView: View {
    @ObservedObject var model: AppModel
    @ObservedObject var comparison: HistoryComparison

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text(model.l("历史双图对照", "Compare two drawings")).font(.title2.bold())
            if comparison.records.isEmpty {
                Text(model.l("还没有成功作品。生成图片后，可以在这里按日期对照。", "Successful drawings will appear here for comparison."))
                Spacer()
            } else {
                Text(notice).font(.callout).foregroundStyle(.secondary)
                HStack(spacing: 16) {
                    column(model.l("作品 A", "Drawing A"), selection: $comparison.left, excluding: comparison.right)
                    Divider()
                    column(model.l("作品 B", "Drawing B"), selection: $comparison.right, excluding: comparison.left)
                }
            }
        }
        .padding(22).frame(minWidth: 760, minHeight: 400, alignment: .topLeading)
        .background(Color(nsColor: .windowBackgroundColor))
    }

    private var notice: String {
        if comparison.records.count == 1 {
            return model.l("目前只有一张成功作品。下一张成功作品出现后可进行双图对照。", "Only one successful drawing so far. A second drawing is needed for comparison.")
        }
        guard let a = comparison.records.first(where: { $0.id == comparison.left }),
              let b = comparison.records.first(where: { $0.id == comparison.right }) else {
            return model.l("请选择另一张成功作品进行对照。", "Select another successful drawing to compare.")
        }
        if !a.configurationKnown || !b.configurationKnown {
            return model.l("配置记录不完整，无法确认两次条件相同。", "Incomplete history: matching conditions cannot be confirmed.")
        }
        return HistoryComparison.sameConditions(a, b)
            ? model.l("两次生成的配置相同。可从两侧菜单改选其他日期。", "Matching generation settings. Use either menu to select another date.")
            : model.l("两次生成条件不同，请对照图下的记录。", "Generation conditions differ. See the details below each drawing.")
    }

    private func column(_ title: String, selection: Binding<UUID?>, excluding other: UUID?) -> some View {
        let record = comparison.records.first { $0.id == selection.wrappedValue }
        return VStack(alignment: .leading, spacing: 10) {
            Picker(title, selection: selection) {
                Text(model.l("选择作品", "Select a drawing")).tag(nil as UUID?)
                ForEach(comparison.records.filter { $0.id != other }) { choice in
                    Text("\(date(choice)) · \(choice.requestedModel)").tag(Optional(choice.id))
                }
            }
            .pickerStyle(.menu)
            ZStack {
                RoundedRectangle(cornerRadius: 8).fill(.white)
                if let record, let image = originalImage(record) {
                    Image(nsImage: image).resizable().scaledToFit().padding(6)
                } else {
                    Text(record == nil ? model.l("等待选择", "Select a drawing") : model.l("图片无法读取", "Image unavailable"))
                        .foregroundStyle(.gray)
                }
            }.frame(maxWidth: .infinity, maxHeight: .infinity)
            if let record {
                Text("\(record.providerId.shortTitle) · \(record.requestedModel)").font(.headline)
                Text(details(record)).font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
            }
        }.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    private func date(_ record: ResultRecord) -> String {
        record.startedAt.formatted(.dateTime.year().month().day().hour().minute().second().locale(model.settings.language.locale))
    }

    private func originalImage(_ record: ResultRecord) -> NSImage? {
        if let svg = try? model.sourceSVG(for: record), let image = NSImage(data: Data(svg.utf8)), image.isValid { return image }
        return model.image(for: record)
    }

    private func details(_ record: ResultRecord) -> String {
        var values = [model.l("推理 ", "Reasoning ") + record.reasoningConfig]
        if record.providerId == .codex {
            let version = record.executionProfile?.components(separatedBy: ";").first { $0.hasPrefix("cli-version=") }
            values.append("CLI " + (version.map { String($0.dropFirst("cli-version=".count)) } ?? model.l("未知", "unknown")))
        } else {
            values.append(model.l("输出上限 ", "Output limit ") + String(record.outputLimit))
        }
        if let name = record.returnedModel, name != record.requestedModel { values.append(model.l("返回模型 ", "Returned model ") + name) }
        return values.joined(separator: " · ")
    }
}
