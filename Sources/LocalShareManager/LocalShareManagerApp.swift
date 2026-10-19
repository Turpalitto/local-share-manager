import SwiftUI
import UniformTypeIdentifiers

@main struct LocalShareManagerApp: App {
    @NSApplicationDelegateAdaptor(LocalShareDelegate.self) private var appDelegate
    @State private var store = ProjectStore()
    var body: some Scene {
        WindowGroup {
            MainView(store: store)
                .frame(minWidth: 700, minHeight: 540)
        }
        .defaultSize(width: 880, height: 720)
        MenuBarExtra("Local Share", systemImage: "network") {
            MenuBarView(store: store)
        }
        .menuBarExtraStyle(.menu)
    }
}

final class LocalShareDelegate: NSObject, NSApplicationDelegate {
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard let data = try? Data(contentsOf: LocalSharePaths.projectsFile), let projects = try? JSONDecoder().decode([Project].self, from: data) else { return .terminateNow }
        let active = projects.filter { LaunchService.loaded(LocalSharePaths.label($0, "server")).0 || LaunchService.loaded(LocalSharePaths.label($0, "tunnel")).0 }
        guard !active.isEmpty else { return .terminateNow }
        let alert = NSAlert()
        alert.messageText = "Projects are still running"
        alert.informativeText = "You can quit Local Share and leave them running in the background, or stop them first."
        alert.addButton(withTitle: "Quit and keep running")
        alert.addButton(withTitle: "Stop everything and quit")
        alert.addButton(withTitle: "Cancel")
        let result = alert.runModal()
        if result == .alertSecondButtonReturn {
            for project in active { LaunchService.stop(label: LocalSharePaths.label(project, "tunnel")); LaunchService.stop(label: LocalSharePaths.label(project, "server")) }
            LaunchService.stop(label: "com.localshare.awake")
            try? FileManager.default.removeItem(at: LocalSharePaths.agents.appendingPathComponent("com.localshare.awake.plist"))
        }
        return result == .alertThirdButtonReturn ? .terminateCancel : .terminateNow
    }
}

struct MainView: View {
    @Bindable var store: ProjectStore
    @State private var folderPicker = false
    @State private var draft: Project?
    @State private var editing: Project?
    @State private var showSettings = false
    @State private var fileError: String?

    var body: some View {
        VStack(spacing: 0) {
            header
            if store.projects.isEmpty { emptyState } else {
                ScrollView {
                    LazyVStack(spacing: 14) {
                        let favorites = store.visibleProjects.filter(\.favorite)
                        let rest = store.visibleProjects.filter { !$0.favorite }
                        if !favorites.isEmpty {
                            sectionTitle("Избранное", icon: "star.fill")
                            ForEach(favorites) { project in ProjectCard(store: store, project: project, onShare: share, onEdit: { editing = project }) }
                        }
                        if !rest.isEmpty {
                            sectionTitle(favorites.isEmpty ? "Проекты" : "Недавние", icon: "clock")
                            ForEach(rest) { project in ProjectCard(store: store, project: project, onShare: share, onEdit: { editing = project }) }
                        }
                    }
                    .padding(.horizontal, 28)
                    .padding(.vertical, 22)
                }
                .searchable(text: $store.search, prompt: "Поиск проектов")
            }
            footer
        }
        .background(Color(nsColor: .windowBackgroundColor))
        .fileImporter(isPresented: $folderPicker, allowedContentTypes: [.folder], allowsMultipleSelection: false) { result in
            switch result {
            case .success(let urls):
                guard let url = urls.first else { return }
                let detected = ProjectDetector.detect(at: url)
                draft = Project(name: detected.name, path: url.path, framework: detected.framework, packageManager: detected.packageManager, command: detected.command, port: detected.port)
            case .failure(let error): fileError = error.localizedDescription
            }
        }
        .sheet(item: $draft) { project in
            ProjectEditor(project: project, title: "Project detected", onSave: { updated in store.addProject(updated); draft = nil }, onCancel: { draft = nil })
        }
        .sheet(item: $editing) { project in
            ProjectEditor(project: project, title: "Project settings", onSave: { updated in store.edit(updated, syncAgents: true); editing = nil }, onCancel: { editing = nil }, isEditing: true)
        }
        .sheet(item: $store.selectedQR) { project in PhoneView(store: store, project: project) }
        .sheet(isPresented: $showSettings) { SettingsView(store: store) }
        .confirmationDialog("Public sharing", isPresented: $store.showShareConsent, titleVisibility: .visible) {
            Button("I understand") { store.approvePublicShare() }
            Button("Cancel", role: .cancel) { store.cancelShare() }
        } message: {
            Text("Anything available through this project's web server may become accessible from the internet. Do not share databases, admin panels, or private debug services.")
        }
        .confirmationDialog("Sensitive port", isPresented: $store.showSensitivePortWarning, titleVisibility: .visible) {
            Button("Continue anyway", role: .destructive) { store.approveSensitivePort() }
            Button("Cancel", role: .cancel) { store.cancelShare() }
        } message: {
            Text("Port \(store.pendingSensitivePort?.1 ?? 0) is commonly used by a database or system service. Only continue if this is the web application you intend to share.")
        }
        .confirmationDialog("Dependencies are not installed", isPresented: $store.showDependenciesPrompt, titleVisibility: .visible) {
            Button("Install") { store.installDependencies() }
            Button("Cancel", role: .cancel) { store.cancelDependencyInstall() }
        } message: {
            Text("Install this project's dependencies with \(store.pendingDependencies?.packageManager ?? "its package manager") before starting? This runs only after you choose Install.")
        }
        .confirmationDialog("Stop all projects and tunnels?", isPresented: $store.showStopAllConfirmation, titleVisibility: .visible) {
            Button("Stop All", role: .destructive) { store.stopAll() }
            Button("Cancel", role: .cancel) {}
        }
        .alert("Local Share", isPresented: Binding(get: { store.error != nil || fileError != nil }, set: { if !$0 { store.error = nil; fileError = nil } })) {
            Button("OK", role: .cancel) { store.error = nil; fileError = nil }
        } message: { Text(store.error ?? fileError ?? "") }
        .overlay(alignment: .top) {
            if let notice = store.notice {
                Label(notice, systemImage: "checkmark.circle.fill")
                    .font(.callout.weight(.medium)).padding(.horizontal, 15).padding(.vertical, 10)
                    .background(.regularMaterial, in: Capsule()).shadow(radius: 8).padding(.top, 10)
                    .transition(.move(edge: .top).combined(with: .opacity))
            }
        }
        .onChange(of: store.notice) { _, message in
            guard let message else { return }
            Task { try? await Task.sleep(for: .seconds(1.8)); if store.notice == message { withAnimation { store.notice = nil } } }
        }
        .task {
            while !Task.isCancelled { await store.refresh(); try? await Task.sleep(for: .seconds(2)) }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in Task { await store.refresh() } }
    }

    private var header: some View {
        HStack(spacing: 13) {
            Image(systemName: "network.badge.shield.half.filled")
                .font(.system(size: 27, weight: .medium)).foregroundStyle(.tint)
                .frame(width: 44, height: 44).background(.tint.opacity(0.1), in: RoundedRectangle(cornerRadius: 13))
            VStack(alignment: .leading, spacing: 2) {
                Text("Local Share").font(.system(size: 23, weight: .semibold))
                Text("Поделитесь локальным проектом по ссылке").font(.subheadline).foregroundStyle(.secondary)
            }
            Spacer()
            if !store.projects.isEmpty {
                Button { showSettings = true } label: { Image(systemName: "gearshape") }.help("Настройки").buttonStyle(.plain).padding(.trailing, 6)
                Menu {
                    Button("Остановить все проекты…", systemImage: "stop.circle") { store.showStopAllConfirmation = true }
                    Toggle("Не давать Mac уснуть при публикации", isOn: Binding(get: { store.keepAwake }, set: { store.setKeepAwake($0) }))
                } label: { Image(systemName: "ellipsis.circle").font(.title3) }.menuStyle(.borderlessButton).fixedSize()
            }
        }
        .padding(.horizontal, 28).padding(.top, 24).padding(.bottom, 16)
    }

    private var emptyState: some View {
        VStack(spacing: 13) {
            Spacer()
            Image(systemName: "folder.badge.plus").font(.system(size: 44)).foregroundStyle(.tertiary)
            Text("Пока нет проектов").font(.title2.weight(.semibold))
            Text("Добавьте проект, чтобы открыть его на телефоне или поделиться ссылкой через интернет.").foregroundStyle(.secondary).multilineTextAlignment(.center).frame(maxWidth: 420)
            Button { folderPicker = true } label: { Label("Добавить проект", systemImage: "plus") }.buttonStyle(.borderedProminent).controlSize(.large).padding(.top, 6)
            Spacer()
        }.frame(maxWidth: .infinity)
    }

    private var footer: some View {
        HStack {
            Button { folderPicker = true } label: { Label("Добавить проект", systemImage: "plus") }.buttonStyle(.borderedProminent)
            Spacer()
            Text("Проекты работают в фоне").font(.caption).foregroundStyle(.tertiary)
        }
        .padding(.horizontal, 28).padding(.vertical, 16)
        .background(.bar)
    }

    private func sectionTitle(_ title: String, icon: String) -> some View {
        HStack(spacing: 7) { Image(systemName: icon).font(.caption); Text(title).font(.headline) }
            .foregroundStyle(.secondary).frame(maxWidth: .infinity, alignment: .leading).padding(.top, 4)
    }

    private func share(_ project: Project) {
        store.requestShare(project)
    }
}

struct ProjectCard: View {
    @Bindable var store: ProjectStore
    let project: Project
    let onShare: (Project) -> Void
    let onEdit: () -> Void
    @State private var showRemove = false
    @State private var relocateFolderPicker = false
    @State private var showLogs = false
    @State private var showWiFiQR = false

    private var runtime: ProjectRuntime { store.runtime[project.id] ?? ProjectRuntime() }
    private var tunnelManaged: Bool { store.tunnelManaged[project.id] ?? false }
    private var running: Bool {
        switch runtime.status { case .starting, .localOnly, .tunnelStarting, .online: return true; default: return false }
    }
    private var localPort: Int? {
        switch runtime.status { case .localOnly(let port), .tunnelStarting(let port), .online(let port, _): return port; default: return nil }
    }
    private var publicURL: String? {
        if case .online(_, let url) = runtime.status { return url }; return nil
    }
    private var wifiURL: String? { localPort.flatMap { store.wifiURL($0) } }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .top, spacing: 12) {
                Image(systemName: project.framework == "Flutter Web" ? "bird" : "shippingbox")
                    .font(.system(size: 18, weight: .medium)).foregroundStyle(.secondary)
                    .frame(width: 40, height: 40).background(.quaternary, in: RoundedRectangle(cornerRadius: 11))
                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 7) { Text(project.name).font(.headline); if project.favorite { Image(systemName: "star.fill").font(.caption).foregroundStyle(.yellow) } }
                    Text("\(project.framework) · \(project.packageManager)").font(.caption).foregroundStyle(.secondary)
                    HStack(spacing: 6) { Circle().fill(projectStatus.1).frame(width: 7, height: 7); Text(projectStatus.0).font(.subheadline.weight(.medium)).foregroundStyle(projectStatus.1) }
                        .padding(.top, 2)
                }
                Spacer()
                Menu {
                    Button("Запустить локально", systemImage: "play") { store.start(project, share: false) }
                    Button("Запустить туннель", systemImage: "network") { onShare(project) }
                    Button("Перезапустить", systemImage: "arrow.clockwise") { let wasOnline = publicURL != nil; store.stop(project); store.start(project, share: wasOnline) }
                    if localPort != nil && tunnelManaged { Button("Остановить проект", systemImage: "stop.fill", role: .destructive) { store.stop(project) } }
                    Divider()
                    if let localPort { Button("Открыть на этом Mac", systemImage: "safari") { store.open("http://localhost:\(localPort)") } }
                    if let localPort, let wifiURL {
                        Button("Скопировать ссылку Wi-Fi", systemImage: "wifi") { store.copyWiFiLink(localPort) }
                        if store.wifiReachable[project.id] == true { Button("Открыть ссылку Wi-Fi", systemImage: "network") { store.open(wifiURL) } }
                    }
                    if let publicURL { Button("Открыть публичную ссылку", systemImage: "globe") { store.open(publicURL) } }
                    Button("Показать логи", systemImage: "doc.text.magnifyingglass") { showLogs = true }
                    Button("Найти папку…", systemImage: "folder.badge.questionmark") { relocateFolderPicker = true }
                    Button("Настройки проекта…", systemImage: "gearshape") { onEdit() }
                    Button("Убрать из Local Share…", systemImage: "minus.circle", role: .destructive) { showRemove = true }
                } label: { Image(systemName: "ellipsis").font(.title3).frame(width: 26, height: 25) }.menuStyle(.borderlessButton).fixedSize()
            }
            if let localPort {
                endpointBlock(title: "На этом Mac", icon: "laptopcomputer", url: "http://localhost:\(localPort)", status: ("Локально", .secondary))
                if let wifiURL {
                    endpointBlock(
                        title: "Эта сеть Wi-Fi",
                        icon: "wifi",
                        url: wifiURL,
                        status: store.wifiReachable[project.id] == true ? ("Доступна", .green) : ("Нет доступа", .orange)
                    )
                    HStack(spacing: 8) {
                        Button { store.copyWiFiLink(localPort) } label: { Label("Скопировать Wi-Fi", systemImage: "doc.on.doc") }
                        Button { showWiFiQR = true } label: { Label("QR-код", systemImage: "qrcode") }
                        if let link = URL(string: wifiURL) {
                            ShareLink(item: link) { Label("Поделиться", systemImage: "square.and.arrow.up") }
                        }
                    }.buttonStyle(.bordered).disabled(store.wifiReachable[project.id] != true)
                    if store.wifiReachable[project.id] == false {
                        Label("Сервер пока доступен только на этом Mac. Остановите его в IDE и запустите здесь, чтобы открыть по Wi-Fi.", systemImage: "wifi.exclamationmark")
                            .font(.caption).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
                    }
                } else {
                    Text("Адрес Wi-Fi сети недоступен").font(.caption).foregroundStyle(.secondary)
                }
                internetEndpoint
            }
            HStack(spacing: 9) {
                if running {
                    if !runtimeIsOnline {
                        Button { onShare(project) } label: { Label("Запустить ссылку в интернете", systemImage: "network") }.buttonStyle(.borderedProminent)
                    }
                    Button(role: .destructive) { if tunnelManaged { store.stopTunnel(project) } else { store.stop(project) } } label: { Label(tunnelManaged ? "Остановить туннель" : "Остановить", systemImage: "stop.fill") }.buttonStyle(.bordered)
                } else {
                    Button { onShare(project) } label: { Label("Поделиться в интернете", systemImage: "paperplane.fill") }.buttonStyle(.borderedProminent).controlSize(.regular)
                    Button { store.start(project, share: false) } label: { Label("Запустить локально", systemImage: "play") }.buttonStyle(.bordered)
                }
                Spacer()
                Toggle(isOn: Binding(get: { project.autoStart }, set: { store.requestAutostart(project, $0) })) { Text("При входе").font(.caption).foregroundStyle(.secondary) }
                    .toggleStyle(.switch).controlSize(.mini).help("Запускать проект и туннель при входе в Mac")
            }
            if let message = runtime.message { Text(message).font(.caption).foregroundStyle(.orange).lineLimit(2) }
            if case .error(let message) = runtime.status { Text(message).font(.caption).foregroundStyle(.red).lineLimit(2) }
        }
        .padding(16)
        .background(.background, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 16).strokeBorder(.quaternary, lineWidth: 1))
        .confirmationDialog("Убрать «\(project.name)» из Local Share?", isPresented: $showRemove, titleVisibility: .visible) {
            Button("Убрать проект", role: .destructive) { store.remove(project) }
            Button("Отмена", role: .cancel) {}
        } message: { Text("Папка проекта и её файлы останутся на месте.") }
        .sheet(isPresented: $showLogs) { ProjectLogsView(store: store, project: project) }
        .sheet(isPresented: $showWiFiQR) { PhoneView(store: store, project: project, overrideURL: wifiURL) }
        .fileImporter(isPresented: $relocateFolderPicker, allowedContentTypes: [.folder], allowsMultipleSelection: false) { result in
            if case .success(let urls) = result, let url = urls.first { var updated = project; updated.path = url.path; store.edit(updated, syncAgents: true) }
        }
    }
    private var projectStatus: (String, Color) { store.statusText(project) }
    private var internetEndpoint: some View {
        VStack(alignment: .leading, spacing: 9) {
            HStack {
                Label("Интернет", systemImage: "globe")
                    .font(.subheadline.weight(.semibold))
                Spacer()
                Label(internetStatus.0, systemImage: internetStatus.2)
                    .font(.caption.weight(.medium))
                    .foregroundStyle(internetStatus.1)
            }
            if let publicURL {
                HStack(spacing: 10) {
                    Text(publicURL)
                        .font(.system(.callout, design: .monospaced))
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .textSelection(.enabled)
                        .help(publicURL)
                    Spacer(minLength: 4)
                    Button { store.copyPublicLink(publicURL, for: project) } label: {
                        Label("Скопировать ссылку", systemImage: "doc.on.doc")
                    }
                    .buttonStyle(.borderedProminent)
                    .help("Скопировать публичную ссылку в интернет")
                }
                HStack(spacing: 8) {
                    Button { store.selectedQR = project } label: { Label("QR-код", systemImage: "qrcode") }
                    if let link = URL(string: publicURL) {
                        ShareLink(item: link) { Label("Поделиться", systemImage: "square.and.arrow.up") }
                    }
                    Button { store.open(publicURL) } label: { Label("Открыть", systemImage: "safari") }
                }
                .buttonStyle(.bordered)
            } else {
                Text(internetDescription)
                    .font(.caption)
                    .foregroundStyle(internetStatus.1)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.accentColor.opacity(0.055), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(Color.accentColor.opacity(0.12), lineWidth: 1))
    }

    private var internetStatus: (String, Color, String) {
        switch runtime.status {
        case .online:
            if runtime.verified { return ("Ссылка доступна", .green, "checkmark.circle.fill") }
            if runtime.healthChecked { return ("Сайт не отвечает", .orange, "exclamationmark.triangle.fill") }
            return ("Проверяем ссылку…", .blue, "arrow.triangle.2.circlepath")
        case .tunnelStarting: return ("Создаём ссылку…", .blue, "arrow.triangle.2.circlepath")
        case .localOnly: return ("Не запущена", .secondary, "minus.circle")
        case .starting: return ("Запускаем проект…", .blue, "arrow.triangle.2.circlepath")
        case .stopped: return ("Остановлена", .secondary, "minus.circle")
        case .error: return ("Ошибка", .red, "exclamationmark.circle.fill")
        }
    }

    private var internetDescription: String {
        if let cooldown = store.cloudflareCooldownMessage { return cooldown }
        switch runtime.status {
        case .localOnly: return "Локальный сайт работает. Запустите туннель, чтобы получить ссылку для интернета."
        case .tunnelStarting: return "Cloudflare выдаёт временную публичную ссылку."
        case .starting: return "Сначала запускаем локальный сайт."
        case .stopped: return "Запустите публикацию, чтобы открыть проект через интернет."
        case .online: return "Публичная ссылка создана, но сайт пока не отвечает."
        case .error(let message): return message
        }
    }

    private func endpointBlock(title: String, icon: String, url: String, status: (String, Color)) -> some View {
        HStack(spacing: 10) {
            Label(title, systemImage: icon)
                .font(.caption.weight(.medium))
                .foregroundStyle(.secondary)
                .frame(width: 138, alignment: .leading)
            Text(url)
                .font(.system(.callout, design: .monospaced))
                .lineLimit(1)
                .truncationMode(.middle)
                .textSelection(.enabled)
            Spacer(minLength: 6)
            Text(status.0)
                .font(.caption.weight(.medium))
                .foregroundStyle(status.1)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.quaternary.opacity(0.32), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
    }

    private var runtimeIsOnline: Bool { if case .online = runtime.status { return true }; return false }
    private var runtimeIsTunnelConnecting: Bool { if case .tunnelStarting = runtime.status { return true }; return false }
}

struct ProjectEditor: View {
    @State var project: Project
    let title: String
    let onSave: (Project) -> Void
    let onCancel: () -> Void
    var isEditing = false
    @State private var validationError: String? = nil
    var body: some View {
        VStack(alignment: .leading, spacing: 15) {
            Text(title).font(.title2.weight(.semibold))
            Text("Detected project details. You can adjust the command if needed.").font(.subheadline).foregroundStyle(.secondary)
            Form {
                TextField("Project name", text: $project.name)
                LabeledContent("Framework", value: project.framework)
                LabeledContent("Package manager", value: project.packageManager)
                TextField("Start command", text: $project.command, axis: .vertical).lineLimit(1...3)
                HStack {
                    Text("Typical port")
                    Spacer()
                    TextField("Port", value: $project.port, format: .number)
                        .frame(width: 90)
                        .multilineTextAlignment(.trailing)
                        .onChange(of: project.port) { _, value in
                            if ProjectPortAllocator.isValid(value) { validationError = nil }
                        }
                }
                LabeledContent("Folder", value: project.path).lineLimit(1)
            }
            if let validationError { Text(validationError).font(.caption).foregroundStyle(.red) }
            HStack {
                Spacer()
                Button("Cancel", action: onCancel).keyboardShortcut(.cancelAction)
                Button(isEditing ? "Save" : "Add Project") {
                    guard ProjectPortAllocator.isValid(project.port) else {
                        validationError = "Port must be between 1 and 65535."
                        return
                    }
                    onSave(project)
                }.keyboardShortcut(.defaultAction).buttonStyle(.borderedProminent)
            }
        }
        .padding(24).frame(width: 500)
    }
}

struct PhoneView: View {
    @Bindable var store: ProjectStore
    let project: Project
    var overrideURL: String? = nil
    @Environment(\.dismiss) private var dismiss
    private var url: String { overrideURL ?? store.url(project) ?? "" }
    var body: some View {
        VStack(spacing: 17) {
            HStack { Spacer(); Button { dismiss() } label: { Image(systemName: "xmark.circle.fill").font(.title2).foregroundStyle(.secondary) }.buttonStyle(.plain) }
            Text(project.name).font(.title2.weight(.semibold))
            if overrideURL != nil { Text("Телефон и Mac должны быть в одной Wi-Fi сети").font(.caption).foregroundStyle(.secondary) }
            if let image = makeQR(url, size: 350) { Image(nsImage: image).interpolation(.none).resizable().frame(width: 310, height: 310).padding(12).background(.white, in: RoundedRectangle(cornerRadius: 18)) }
            Text(url).font(.callout.monospaced()).textSelection(.enabled).lineLimit(2).multilineTextAlignment(.center)
            HStack {
                Button {
                    if overrideURL != nil { store.copyWiFiLink(url) }
                    else { store.copyPublicLink(url, for: project) }
                } label: { Label("Скопировать ссылку", systemImage: "doc.on.doc") }.buttonStyle(.borderedProminent)
                if let shareURL = URL(string: url) { ShareLink(item: shareURL) { Label("Поделиться", systemImage: "square.and.arrow.up") }.buttonStyle(.bordered) }
                Button { store.open(url) } label: { Label("Открыть", systemImage: "safari") }.buttonStyle(.bordered)
            }
            Spacer(minLength: 0)
        }.padding(24).frame(width: 410, height: 520)
    }
}

struct ProjectLogsView: View {
    @Bindable var store: ProjectStore
    let project: Project
    @Environment(\.dismiss) private var dismiss
    @State private var selected = "server"
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack { Text("\(project.name) · Logs").font(.title3.weight(.semibold)); Spacer(); Button("Done") { dismiss() } }
            Picker("Log", selection: $selected) {
                Text("Dev server").tag("server")
                Text("Cloudflare tunnel").tag("tunnel")
            }.pickerStyle(.segmented)
            ScrollView {
                Text(store.logText(project, selected).isEmpty ? "No log output yet." : store.logText(project, selected))
                    .font(.system(.caption, design: .monospaced)).textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading).padding(10)
            }.background(.quaternary.opacity(0.35), in: RoundedRectangle(cornerRadius: 10))
            Text("Full logs are opened as-is and may contain secrets; only this preview and Copy text are redacted.")
                .font(.caption)
                .foregroundStyle(.orange)
            HStack {
                Button("Copy") { NSPasteboard.general.clearContents(); NSPasteboard.general.setString(store.logText(project, selected), forType: .string); store.notice = "Логи скопированы" }
                Button("Clear") { store.clearLogs(project) }
                Button("Open full logs") { store.showLogs(project) }
                Spacer()
            }
        }.padding(20).frame(width: 650, height: 450)
    }
}

struct SettingsView: View {
    @Bindable var store: ProjectStore
    @Environment(\.dismiss) private var dismiss
    @State private var cloudflaredVersion = "Checking…"
    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            HStack { Text("Settings").font(.title2.weight(.semibold)); Spacer(); Button("Done") { dismiss() }.keyboardShortcut(.defaultAction) }
            Toggle("Keep Mac awake while sharing", isOn: Binding(get: { store.keepAwake }, set: { store.setKeepAwake($0) }))
            LabeledContent("cloudflared", value: cloudflaredVersion)
            Text("Projects and settings: \(LocalSharePaths.support.path)").font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
            Text("Logs: \(LocalSharePaths.logs.path)").font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
            Spacer()
        }
        .padding(24)
        .frame(width: 500, height: 240)
        .task {
            let executable = LocalSharePaths.cloudflared
            cloudflaredVersion = await Task.detached(priority: .utility) {
                CloudflaredVersionReader.version(at: executable)
            }.value
        }
    }
}

struct MenuBarView: View {
    @Bindable var store: ProjectStore
    var body: some View {
        if store.projects.isEmpty { Text("Проекты не добавлены") }
        ForEach(store.projects) { project in
            Menu {
                let runtime = store.runtime[project.id] ?? ProjectRuntime()
                switch runtime.status {
                case .stopped, .error: Button("Опубликовать в интернете") { store.requestShare(project) }
                case .starting: Text("Запускается…")
                case .localOnly, .tunnelStarting: Button("Запустить туннель") { store.requestShare(project) }
                case .online:
                    Button("Показать QR-код") { store.selectedQR = project }
                    Button("Скопировать публичную ссылку") { store.copy(project) }
                    if let url = store.url(project) { Button("Открыть публичную ссылку") { store.open(url) } }
                    Button("Остановить") { store.stop(project) }
                }
                Toggle("Запускать при входе", isOn: Binding(get: { project.autoStart }, set: { store.requestAutostart(project, $0) }))
            } label: {
                Label(project.name, systemImage: isOnline(project) ? "circle.fill" : "circle")
            }
        }
        Divider()
        Toggle("Keep Mac Awake", isOn: Binding(get: { store.keepAwake }, set: { store.setKeepAwake($0) }))
        Button("Остановить все…") { NSApp.activate(ignoringOtherApps: true); NSApp.windows.first?.makeKeyAndOrderFront(nil); store.showStopAllConfirmation = true }
        Button("Открыть Local Share Manager") { NSApp.activate(ignoringOtherApps: true); if let w = NSApp.windows.first { w.makeKeyAndOrderFront(nil) } }
    }

    private func isOnline(_ project: Project) -> Bool {
        guard let runtime = store.runtime[project.id] else { return false }
        if case .online = runtime.status { return true }
        return false
    }
}
