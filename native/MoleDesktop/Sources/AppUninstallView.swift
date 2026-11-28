import AppKit
import Darwin
import SwiftUI

extension Notification.Name {
    static let strataAppInventoryChanged = Notification.Name("StrataAppInventoryChanged")
}

@MainActor struct AppUninstallView: View {
    let appURL: URL
    let name: String

    private enum Phase {
        case scanning, reviewing(AppUninstallPlan), applying, finished
        case failed(ReportText, canRescan: Bool)
    }

    @Environment(\.dismiss) private var dismiss
    @Environment(\.locale) private var locale
    @State private var phase = Phase.scanning
    @State private var scanNumber = 0
    @State private var selectedPersonal: Set<String> = []
    @State private var confirming = false

    private var applying: Bool {
        if case .applying = phase { return true }
        return false
    }

    var body: some View {
        let _ = locale
        VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 12) {
                Image(nsImage: NSWorkspace.shared.icon(forFile: appURL.path))
                    .resizable().frame(width: 40, height: 40).accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 4) {
                    Text(tr("卸载 \(name)", "Uninstall \(name)")).font(.title2.weight(.semibold))
                        .lineLimit(2).accessibilityAddTraits(.isHeader)
                    Text(verbatim: appURL.path).font(.callout).lineLimit(2).truncationMode(.middle)
                        .foregroundStyle(StrataColor.muted).textSelection(.enabled).help(appURL.path)
                }
            }
            Divider()
            switch phase {
            case .scanning:
                progress(tr("正在查找关联文件…", "Finding related files…"))
            case .reviewing(let plan):
                review(plan)
            case .applying:
                progress(tr("正在卸载…", "Uninstalling…"))
            case .finished:
                result(tr("卸载完成", "Uninstall complete"), icon: "checkmark.circle")
            case .failed(let message, _):
                result(message.value, icon: "exclamationmark.triangle")
            }
            Divider()
            HStack {
                Spacer()
                switch phase {
                case .applying:
                    EmptyView()
                case .scanning:
                    Button(tr("取消", "Cancel")) { dismiss() }.keyboardShortcut(.cancelAction)
                case .reviewing:
                    Button(tr("取消", "Cancel")) { dismiss() }.keyboardShortcut(.cancelAction)
                    Button(tr("继续卸载", "Continue uninstall")) { confirming = true }
                        .fixedSize()
                        .buttonStyle(ActionStyle(isPrimary: true))
                case .failed(_, let canRescan):
                    if canRescan {
                        Button(tr("重新扫描", "Scan again")) {
                            phase = .scanning
                            scanNumber += 1
                        }
                    }
                    Button(tr("关闭", "Close")) { dismiss() }.keyboardShortcut(.cancelAction)
                case .finished:
                    Button(tr("完成", "Done")) { dismiss() }.keyboardShortcut(.defaultAction)
                }
            }
        }
        .padding(24)
        .frame(minWidth: 520, idealWidth: 640, minHeight: 340, idealHeight: 450)
        .foregroundStyle(StrataColor.ink).background(StrataColor.paper)
        .interactiveDismissDisabled(applying)
        .task(id: scanNumber) { await scan() }
        .onReceive(NotificationCenter.default.publisher(for: .strataAppInventoryChanged)) { change in
            guard let url = change.object as? URL, url == appURL, targetIsMissing else { return }
            switch phase {
            case .scanning, .reviewing, .failed(_, canRescan: true):
                confirming = false
                phase = .failed(Self.missingApp, canRescan: false)
            default: break
            }
        }
        .alert(tr("确认卸载 \(name)？", "Uninstall \(name)?"), isPresented: $confirming) {
            Button(tr("取消", "Cancel"), role: .cancel) {}.keyboardShortcut(.defaultAction)
            Button(tr("移到废纸篓", "Move to Trash"), role: .destructive) { apply() }
        } message: {
            if case .reviewing(let plan) = phase {
                let count = 1 + plan.relatedPaths.count + selectedPersonal.count
                if selectedPersonal.isEmpty {
                    Text(tr("将把清单中的 \(count) 项移到废纸篓。",
                            count == 1 ? "The app will move to the Trash." : "\(count) items will move to the Trash."))
                } else {
                    Text(tr("将把清单中的 \(count) 项移到废纸篓，其中包含 \(selectedPersonal.count) 项勾选的个人数据。",
                            "\(count) items will move to the Trash, including the personal data you selected."))
                }
            }
        }
    }

    private func progress(_ label: String) -> some View {
        ProgressView(label).frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func result(_ message: String, icon: String) -> some View {
        ScrollView {
            Label(message, systemImage: icon).textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading).padding(.vertical, 6)
        }.frame(maxHeight: .infinity)
    }

    private func review(_ plan: AppUninstallPlan) -> some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 9) {
                Text(tr("将移到废纸篓", "Move to Trash")).font(.headline).accessibilityAddTraits(.isHeader)
                pathRow(plan.appURL.path)
                ForEach(plan.relatedPaths, id: \.self) { path in pathRow(path) }
                if !plan.personalPaths.isEmpty {
                    Text(tr("个人数据", "Personal data")).font(.headline).accessibilityAddTraits(.isHeader).padding(.top, 8)
                    Text(tr("仅勾选想一并移除的设置、插件或其他数据。", "Select any settings, plug-ins, or other data you also want to remove."))
                        .font(.callout).foregroundStyle(StrataColor.muted)
                    ForEach(plan.personalPaths, id: \.self) { path in
                        Toggle(isOn: Binding(
                            get: { selectedPersonal.contains(path) },
                            set: { enabled in
                                if enabled { selectedPersonal.insert(path) }
                                else { selectedPersonal.remove(path) }
                            }
                        )) {
                            Text(verbatim: path).font(.callout).fixedSize(horizontal: false, vertical: true)
                        }.toggleStyle(.checkbox)
                    }
                }
                if !plan.reviewOnlyPaths.isEmpty {
                    Text(tr("保留的项目", "Items kept")).font(.headline).accessibilityAddTraits(.isHeader).padding(.top, 8)
                    ForEach(plan.reviewOnlyPaths, id: \.self) { path in pathRow(path) }
                }
                ForEach(plan.notes, id: \.self) { note in
                    Label(note, systemImage: "info.circle").font(.callout).foregroundStyle(StrataColor.muted).textSelection(.enabled)
                }
            }.frame(maxWidth: .infinity, alignment: .leading).padding(14)
        }
        .background(StrataColor.panel, in: RoundedRectangle(cornerRadius: 10))
    }

    private func pathRow(_ path: String) -> some View {
        Text(verbatim: path).font(.callout).fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
    }

    private func scan() async {
        guard case .scanning = phase else { return }
        selectedPersonal.removeAll()
        do {
            let plan = try await AppUninstaller.preview(appURL)
            guard !Task.isCancelled, case .scanning = phase else { return }
            phase = .reviewing(plan)
        } catch {
            guard !Task.isCancelled, case .scanning = phase else { return }
            let missing = targetIsMissing
            phase = .failed(missing ? Self.missingApp : ReportText(error), canRescan: !missing)
            if missing { notifyInventoryChanged() }
        }
    }

    private func apply() {
        guard case .reviewing(let plan) = phase else { return }
        phase = .applying
        let personal = selectedPersonal
        Task {
            do {
                try await AppUninstaller.apply(plan, personalPaths: personal)
                phase = .finished
            } catch {
                phase = .failed(ReportText(error), canRescan: !targetIsMissing)
            }
            notifyInventoryChanged()
        }
    }

    private static let missingApp = ReportText("应用已不在原安装位置。", "This app is no longer at its original location.")

    private var targetIsMissing: Bool {
        var attributes = stat()
        return lstat(appURL.path, &attributes) != 0 && (errno == ENOENT || errno == ENOTDIR)
    }

    private func notifyInventoryChanged() {
        NotificationCenter.default.post(name: .strataAppInventoryChanged, object: appURL)
    }
}
