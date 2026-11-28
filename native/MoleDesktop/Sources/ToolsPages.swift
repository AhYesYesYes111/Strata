import AppKit
import SwiftUI

enum ApplicationLocation: CaseIterable, Identifiable {
    case shared, system, personal

    var title: String {
        switch self {
        case .shared: return tr("应用程序", "Applications")
        case .system: return tr("系统应用", "System apps")
        case .personal: return tr("个人应用", "User apps")
        }
    }

    var id: Self { self }

    var folder: URL {
        switch self {
        case .system: return URL(fileURLWithPath: "/System/Applications", isDirectory: true)
        case .shared: return URL(fileURLWithPath: "/Applications", isDirectory: true)
        case .personal: return FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Applications", isDirectory: true)
        }
    }
}

struct InstalledApplication: Identifiable {
    let url: URL
    let name: String
    let version: String?
    let location: ApplicationLocation
    let bundleIdentifier: String?
    var id: URL { url }

    static func namePrecedes(_ lhs: Self, _ rhs: Self) -> Bool {
        let comparison = lhs.name.localizedStandardCompare(rhs.name)
        return comparison == .orderedSame ? lhs.url.path < rhs.url.path : comparison == .orderedAscending
    }

    var canUninstall: Bool {
        location != .system && url.standardizedFileURL != Bundle.main.bundleURL.standardizedFileURL
            && (bundleIdentifier == nil || bundleIdentifier != Bundle.main.bundleIdentifier)
    }
}

enum ApplicationSize: Equatable, Sendable {
    case measured(Int64), unavailable

    var bytes: Int64? {
        if case .measured(let bytes) = self { return bytes }
        return nil
    }

    var text: String {
        switch self {
        case .measured(let bytes): return storageSize(bytes)
        case .unavailable: return "—"
        }
    }
}

enum ApplicationOrder: String {
    case name, size

    // The inventory is already in name/path order. Use the same tie-breaker
    // for equal sizes and for every app whose size is still unknown.
    func sorted(_ apps: [InstalledApplication], sizes: [URL: ApplicationSize]) -> [InstalledApplication] {
        guard self == .size else { return apps }
        return apps.sorted { lhs, rhs in
            let left = sizes[lhs.url]?.bytes
            let right = sizes[rhs.url]?.bytes
            switch (left, right) {
            case let (a?, b?) where a != b: return a > b
            case (_?, nil): return true
            case (nil, _?): return false
            default: return InstalledApplication.namePrecedes(lhs, rhs)
            }
        }
    }
}

// A list refresh gets a fresh cache. Limit concurrent walks even while scrolling
// quickly through the lazy stack, and share completed measurements across filters.
@MainActor final class ApplicationSizes: ObservableObject {
    @Published private(set) var measured: [URL: ApplicationSize] = [:]
    private var measuring: [URL: Task<Void, Never>] = [:]
    private var waiting: [URL] = []
    private var visible: Set<URL> = []
    private var sortingTargets: Set<URL> = []
    private var closed = false
    private let measure: @Sendable (URL) async throws -> Int64?

    init(measure: @escaping @Sendable (URL) async throws -> Int64? = { try await DiskScanner.allocatedDirectorySize($0) }) {
        self.measure = measure
    }

    func request(_ url: URL) {
        guard !closed else { return }
        visible.insert(url)
        guard measured[url] == nil, measuring[url] == nil, !waiting.contains(url) else { return }
        waiting.append(url)
        fillSlots()
    }

    func hide(_ url: URL) {
        // Finish a walk already in progress so a quick return shares that work.
        visible.remove(url)
        if !sortingTargets.contains(url) { waiting.removeAll { $0 == url } }
    }

    func setSortingTargets(_ urls: [URL]) {
        guard !closed else { return }
        sortingTargets = Set(urls)
        waiting.removeAll { !sortingTargets.contains($0) && !visible.contains($0) }
        var queued = Set(waiting)
        for url in urls where measured[url] == nil && measuring[url] == nil && queued.insert(url).inserted {
            waiting.append(url)
        }
        fillSlots()
    }

    private func fillSlots() {
        while measuring.count < 3, !waiting.isEmpty {
            let url = waiting.removeFirst()
            measuring[url] = Task {
                guard !Task.isCancelled else { return }
                let bytes = try? await measure(url)
                guard !Task.isCancelled else { return }
                measured[url] = bytes.map(ApplicationSize.measured) ?? .unavailable
                measuring[url] = nil
                fillSlots()
            }
        }
    }

    func close() {
        closed = true
        waiting.removeAll()
        sortingTargets.removeAll()
        visible.removeAll()
        for job in measuring.values { job.cancel() }
        measuring.removeAll()
    }
}

private struct AppInventory {
    var apps: [InstalledApplication] = []
    var partial = false

    static func scan() async throws -> Self {
        var inventory = AppInventory()
        let fm = FileManager.default
        let deadline = ContinuousClock.now.advanced(by: .seconds(10))
        let keys: Set<URLResourceKey> = [.isDirectoryKey, .isPackageKey, .isSymbolicLinkKey]
        for location in ApplicationLocation.allCases {
            let folder = location.folder
            if location == .personal && !fm.fileExists(atPath: folder.path) { continue }
            guard let walker = fm.enumerator(at: folder, includingPropertiesForKeys: Array(keys), options: [.skipsHiddenFiles], errorHandler: { _, _ in
                inventory.partial = true
                return true
            }) else {
                inventory.partial = true
                continue
            }
            while let url = walker.nextObject() as? URL {
                try Task.checkCancellation()
                guard ContinuousClock.now < deadline else {
                    inventory.partial = true
                    break
                }
                guard let values = try? url.resourceValues(forKeys: keys) else {
                    walker.skipDescendants()
                    inventory.partial = true
                    continue
                }
                if values.isSymbolicLink == true {
                    walker.skipDescendants()
                    continue
                }
                guard values.isDirectory == true else { continue }
                if url.pathExtension.lowercased() == "app" {
                    walker.skipDescendants()
                    let appBundle = Bundle(url: url)
                    let name = appBundle?.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String
                        ?? appBundle?.object(forInfoDictionaryKey: "CFBundleName") as? String
                        ?? url.deletingPathExtension().lastPathComponent
                    let version = appBundle?.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String
                    inventory.apps.append(InstalledApplication(url: url, name: name, version: version, location: location,
                                                               bundleIdentifier: appBundle?.bundleIdentifier))
                } else if values.isPackage == true {
                    walker.skipDescendants()
                }
            }
        }
        inventory.apps.sort(by: InstalledApplication.namePrecedes)
        return inventory
    }
}

@MainActor struct SoftwarePage: View {
    let reviewUninstall: (InstalledApplication) -> Void
    @Environment(\.locale) private var locale
    @State private var inventory: AppInventory?
    @State private var sizes = ApplicationSizes()
    @SceneStorage("strata.apps.order") private var order: ApplicationOrder = .name
    @State private var search = ""
    @State private var location: ApplicationLocation?
    @State private var generation = 0

    private var matches: [InstalledApplication] {
        (inventory?.apps ?? []).filter { app in
            (location == nil || location == app.location) && (search.isEmpty || app.name.localizedStandardContains(search) || app.url.lastPathComponent.localizedStandardContains(search))
        }
    }

    var body: some View {
        let _ = locale
        ScrollView {
            VStack(alignment: .leading, spacing: 22) {
                PageTitle(tr("应用软件", "Applications"), detail: tr("查看已安装的应用，卸载前可核对关联文件。", "Browse installed apps and review their files before uninstalling."))
                HStack(spacing: 14) {
                    HStack(spacing: 8) {
                        Image(systemName: "magnifyingglass").foregroundStyle(StrataColor.muted)
                        TextField(tr("搜索应用", "Search apps"), text: $search).textFieldStyle(.plain)
                        if !search.isEmpty {
                            Button { search = "" } label: { Image(systemName: "xmark.circle.fill") }
                                .buttonStyle(.plain).accessibilityLabel(tr("清除搜索", "Clear search"))
                        }
                    }
                    .padding(.vertical, 7).padding(.horizontal, 10)
                    .background(StrataColor.panel, in: RoundedRectangle(cornerRadius: 9))
                    .overlay(RoundedRectangle(cornerRadius: 9).strokeBorder(StrataColor.border))
                    Picker(tr("位置", "Location"), selection: $location) {
                        Text(tr("全部位置", "All locations")).tag(nil as ApplicationLocation?)
                        ForEach(ApplicationLocation.allCases) { place in Text(place.title).tag(Optional(place)) }
                    }.labelsHidden().fixedSize()
                    Button { generation += 1 } label: { Image(systemName: "arrow.clockwise") }
                        .help(tr("重新读取应用列表", "Refresh apps")).accessibilityLabel(tr("重新读取应用列表", "Refresh apps"))
                }
                if let inventory {
                    ApplicationTable(apps: matches, partial: inventory.partial, searching: !search.isEmpty,
                                     sizes: sizes, order: $order, reviewUninstall: reviewUninstall)
                        .id(ObjectIdentifier(sizes))
                } else {
                    ProgressView(tr("正在读取应用…", "Reading apps…")).frame(maxWidth: .infinity).padding()
                }
            }.padding(.horizontal, 26).padding(.vertical, 21)
        }
        .task(id: generation) {
            inventory = nil
            sizes.close()
            sizes = ApplicationSizes()
            guard let result = try? await AppInventory.scan(), !Task.isCancelled else { return }
            inventory = result
        }
        .onDisappear { sizes.close() }
        .onReceive(NotificationCenter.default.publisher(for: .strataAppInventoryChanged)) { _ in generation += 1 }
    }
}

@MainActor private struct ApplicationTable: View {
    let apps: [InstalledApplication]
    let partial: Bool
    let searching: Bool
    @ObservedObject var sizes: ApplicationSizes
    @Binding var order: ApplicationOrder
    let reviewUninstall: (InstalledApplication) -> Void

    var body: some View {
        let visible = order.sorted(apps, sizes: sizes.measured)
        let sortTargets = order == .size ? apps.map(\.url) : []
        let pending = sortTargets.lazy.filter { sizes.measured[$0] == nil }.count
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text(tr("\(visible.count) 个应用", visible.count == 1 ? "1 app" : "\(visible.count) apps")).font(.headline)
                if pending > 0 {
                    Text(tr("待测量 \(pending) 个", "Measuring · \(pending) pending")).font(.caption).foregroundStyle(StrataColor.muted)
                }
                Spacer()
                if partial { Text(tr("仅显示已读取的应用", "Some locations could not be read")).font(.caption).foregroundStyle(StrataColor.muted) }
            }
            if visible.isEmpty {
                Panel { Text(!searching ? tr("此位置没有可显示的应用。", "No apps in this location.") : tr("没有找到匹配的应用。", "No matching apps.")).foregroundStyle(StrataColor.muted).frame(maxWidth: .infinity) }
            } else {
                LazyVStack(spacing: 0) {
                    HStack(spacing: 14) {
                        sortButton(.name)
                        Spacer()
                        Text(tr("版本", "Version")).frame(width: 100, alignment: .leading)
                        sortButton(.size).frame(width: 78, alignment: .trailing)
                        Color.clear.frame(width: 22, height: 1)
                        Color.clear.frame(width: 90, height: 1)
                    }
                    .font(.caption.weight(.medium)).foregroundStyle(StrataColor.muted)
                    .padding(.horizontal, 16).padding(.vertical, 8)
                    .background(.white.opacity(0.025))
                    ForEach(visible) { app in
                        HStack(spacing: 14) {
                            Image(nsImage: NSWorkspace.shared.icon(forFile: app.url.path))
                                .resizable().frame(width: 36, height: 36).accessibilityHidden(true)
                            VStack(alignment: .leading, spacing: 3) {
                                Text(app.name).font(.system(size: 14, weight: .medium)).lineLimit(1).foregroundStyle(StrataColor.ink)
                                Text(app.url.path).font(.caption).lineLimit(1).truncationMode(.middle).foregroundStyle(StrataColor.muted)
                            }
                            Spacer(minLength: 8)
                            Text(verbatim: app.version ?? "—").font(.caption.monospacedDigit())
                                .lineLimit(1).truncationMode(.middle).foregroundStyle(StrataColor.muted)
                                .frame(width: 100, alignment: .leading)
                            Text(verbatim: sizes.measured[app.url]?.text ?? "…")
                                .onAppear { sizes.request(app.url) }
                                .onDisappear { sizes.hide(app.url) }
                                .font(.caption.monospacedDigit()).foregroundStyle(StrataColor.muted)
                                .frame(width: 78, alignment: .trailing)
                                .help(tr("应用包占用的磁盘空间", "Disk space used by the app bundle"))
                            Button {
                                NSWorkspace.shared.activateFileViewerSelecting([app.url])
                            } label: { Image(systemName: "folder").frame(width: 22, height: 22) }
                            .buttonStyle(.borderless).help(tr("在访达中显示", "Show in Finder")).accessibilityLabel(tr("在访达中显示 \(app.name)", "Show \(app.name) in Finder"))
                            Group {
                                if app.canUninstall {
                                    Button(tr("卸载", "Uninstall")) { reviewUninstall(app) }
                                        .fixedSize()
                                        .accessibilityLabel(tr("查看 \(app.name) 的卸载清单", "Review uninstall for \(app.name)"))
                                } else {
                                    Text(tr("受保护", "Protected")).font(.caption).foregroundStyle(StrataColor.muted)
                                }
                            }.frame(width: 90, alignment: .trailing)
                        }
                        .padding(.horizontal, 16).padding(.vertical, 9)
                        if app.id != visible.last?.id { Divider().padding(.leading, 66) }
                    }
                }
                .background(StrataColor.panel).clipShape(RoundedRectangle(cornerRadius: 14))
                .overlay(RoundedRectangle(cornerRadius: 14).strokeBorder(StrataColor.border))
            }
        }
        .onAppear { sizes.setSortingTargets(sortTargets) }
        .onChange(of: sortTargets) { sizes.setSortingTargets($0) }
    }

    private func sortButton(_ option: ApplicationOrder) -> some View {
        let active = order == option
        let name = option == .name ? tr("名称", "Name") : tr("大小", "Size")
        let hint = option == .name ? tr("按名称排序", "Sort by name") : tr("按大小从大到小排序", "Sort by size, largest first")
        return Button { order = option } label: {
            HStack(spacing: 4) {
                Text(name)
                Image(systemName: active ? (option == .name ? "arrow.up" : "arrow.down") : "arrow.up.arrow.down")
                    .imageScale(.small)
            }.fixedSize()
        }
        .buttonStyle(.borderless)
        .help(hint).accessibilityLabel(hint)
        .accessibilityAddTraits(active ? [.isSelected] : [])
    }
}
