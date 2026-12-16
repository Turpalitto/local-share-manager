import AppKit
import SwiftUI
import UniformTypeIdentifiers

@main struct LocalShareManagerApp: App {
    @NSApplicationDelegateAdaptor(LocalShareDelegate.self) private var appDelegate
    @State private var store = ProjectStore()
    var body: some Scene {
        Window("Local Share Manager", id: "main") {
            MainView(store: store)
                .frame(minWidth: 700, minHeight: 540)
        }
        .defaultSize(width: 880, height: 720)
        MenuBarExtra {
            MenuBarView(store: store)
        } label: {
            // Reflects the worst state: a dead tunnel used to be invisible
            // while the window was closed.
            Label("Local Share", systemImage: store.menuBarSymbol)
        }
        .menuBarExtraStyle(.menu)
    }
}

final class LocalShareDelegate: NSObject, NSApplicationDelegate {
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        let directActive = DirectJobRegistry.shared.hasRunningJobs()
        let projects = (try? Data(contentsOf: LocalSharePaths.projectsFile))
            .flatMap { try? JSONDecoder().decode([Project].self, from: $0) } ?? []
        let active = projects.filter { LaunchService.loaded(LocalSharePaths.label($0, "server")).0 || LaunchService.loaded(LocalSharePaths.label($0, "tunnel")).0 }
        guard !active.isEmpty || directActive else { return .terminateNow }
        let alert = NSAlert()
        alert.messageText = "Проекты ещё работают"
        alert.informativeText = "Можно выйти и оставить их в фоне или сначала остановить."
        alert.addButton(withTitle: "Выйти, оставив в фоне")
        alert.addButton(withTitle: "Остановить всё и выйти")
        alert.addButton(withTitle: "Отмена")
        let result = alert.runModal()
        if result == .alertThirdButtonReturn { return .terminateCancel }
        if result == .alertSecondButtonReturn {
            for project in active { LaunchService.stop(label: LocalSharePaths.label(project, "tunnel")); LaunchService.stop(label: LocalSharePaths.label(project, "server")) }
            LaunchService.stop(label: "com.localshare.awake")
            try? FileManager.default.removeItem(at: LocalSharePaths.agents.appendingPathComponent("com.localshare.awake.plist"))
        }
        // Processes started in the direct fallback mode are children of this
        // app and are not tracked by launchd, so they always stop with it.
        DirectJobRegistry.shared.stopAll()
        return .terminateNow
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
            ProjectEditor(project: project, title: "Проект найден", initialToken: "", onSave: { updated, token in
                store.addProject(updated)
                if !token.isEmpty { store.setTunnelToken(token, for: updated.id) }
                draft = nil
            }, onCancel: { draft = nil })
        }
        .sheet(item: $editing) { project in
            ProjectEditor(project: project, title: "Настройки проекта", initialToken: store.tunnelToken(for: project), onSave: { updated, token in
                store.setTunnelToken(token, for: updated.id)
                store.edit(updated, syncAgents: true)
                editing = nil
            }, onCancel: { editing = nil }, isEditing: true)
        }
        .sheet(item: $store.selectedQR) { project in PhoneView(store: store, project: project) }
        .sheet(isPresented: $showSettings) { SettingsView(store: store) }
        .confirmationDialog("Публикация в интернете", isPresented: $store.showShareConsent, titleVisibility: .visible) {
            Button("Понимаю") { store.approvePublicShare() }
            Button("Отмена", role: .cancel) { store.cancelShare() }
        } message: {
            Text("Всё, что отдаёт веб-сервер проекта, может стать доступно из интернета. Не публикуйте базы данных, админ-панели и приватные debug-сервисы.")
        }
        .confirmationDialog("Порт системного сервиса", isPresented: $store.showSensitivePortWarning, titleVisibility: .visible) {
            Button("Всё равно продолжить", role: .destructive) { store.approveSensitivePort() }
            Button("Отмена", role: .cancel) { store.cancelShare() }
        } message: {
            Text("Порт \(store.pendingSensitivePort?.1 ?? 0) обычно занят базой данных или системным сервисом. Продолжайте, только если это то веб-приложение, которое вы хотите опубликовать.")
        }
        .confirmationDialog("Зависимости не установлены", isPresented: $store.showDependenciesPrompt, titleVisibility: .visible) {
            Button("Установить") { store.installDependencies() }
            Button("Отмена", role: .cancel) { store.cancelDependencyInstall() }
        } message: {
            Text("Установить зависимости через \(store.pendingDependencies?.packageManager ?? "пакетный менеджер") перед запуском? Установка начнётся только после нажатия «Установить».")
        }
        .confirmationDialog("Остановить все проекты и туннели?", isPresented: $store.showStopAllConfirmation, titleVisibility: .visible) {
            Button("Остановить все", role: .destructive) { Task { await store.stopAll() } }
            Button("Отмена", role: .cancel) {}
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
                    HStack(spacing: 6) {
                        Text("\(project.framework) · \(project.packageManager)").font(.caption).foregroundStyle(.secondary)
                        if project.production && ProductionMode.supports(framework: project.framework) {
                            Text("production").font(.caption2.weight(.semibold))
                                .padding(.horizontal, 6).padding(.vertical, 1)
                                .background(Color.accentColor.opacity(0.14), in: Capsule())
                                .foregroundStyle(Color.accentColor)
                                .help("Публикуется собранная версия — она открывается заметно быстрее")
                        }
                    }
                    HStack(spacing: 6) { Circle().fill(projectStatus.1).frame(width: 7, height: 7); Text(projectStatus.0).font(.subheadline.weight(.medium)).foregroundStyle(projectStatus.1) }
                        .padding(.top, 2)
                }
                Spacer()
                Menu {
                    Button("Запустить локально", systemImage: "play") { store.start(project, share: false) }
                    Button("Запустить туннель", systemImage: "network") { onShare(project) }
                    Button(project.production ? "Пересобрать и перезапустить" : "Перезапустить", systemImage: "arrow.clockwise") {
                        store.restart(project, share: publicURL != nil)
                    }
                    if localPort != nil && tunnelManaged {
                        Button("Остановить проект", systemImage: "stop.fill", role: .destructive) { Task { await store.stop(project) } }
                    }
                    Divider()
                    if let localPort { Button("Открыть на этом Mac", systemImage: "safari") { store.open("http://localhost:\(localPort)") } }
                    if let localPort, let wifiURL {
                        Button("Скопировать ссылку Wi-Fi", systemImage: "wifi") { store.copyWiFiLink(localPort) }
                        if store.wifiReachable[project.id] == true { Button("Открыть ссылку Wi-Fi", systemImage: "network") { store.open(wifiURL) } }
                    }
                    if let publicURL { Button("Открыть публичную ссылку", systemImage: "globe") { store.open(publicURL) } }
                    let history = historyLinks
                    if !history.isEmpty {
                        Menu("Прошлые ссылки", systemImage: "clock.arrow.circlepath") {
                            ForEach(history, id: \.url) { item in
                                Button(item.label) { store.open(item.url) }
                            }
                        }
                    }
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
                if !store.cloudflaredInstalled {
                    Label("cloudflared не найден — публикация в интернете недоступна. Установите: brew install cloudflared", systemImage: "exclamationmark.triangle.fill")
                        .font(.caption).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
                }
            }
            HStack(spacing: 9) {
                if running {
                    if !runtimeIsOnline {
                        Button { onShare(project) } label: { Label("Запустить ссылку в интернете", systemImage: "network") }.buttonStyle(.borderedProminent)
                    }
                    Button(role: .destructive) {
                        Task { if tunnelManaged { await store.stopTunnel(project) } else { await store.stop(project) } }
                    } label: { Label(tunnelManaged ? "Остановить туннель" : "Остановить", systemImage: "stop.fill") }.buttonStyle(.bordered)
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
            Button("Убрать проект", role: .destructive) { Task { await store.remove(project) } }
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
                if runtime.publicHealthFailed {
                    HStack {
                        Button("Проверить снова") { Task { await store.recheckPublicLink(project) } }
                        Button("Создать новую ссылку") { Task { await store.recreatePublicLink(project) } }
                            .help("Остановить текущий туннель и получить другой адрес; старая ссылка перестанет работать")
                    }
                    .buttonStyle(.bordered)
                }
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
        case .localOnly:
            if project.isCustomTunnel, let stable = project.customPublicURL {
                return "Локальный сайт работает. Запустите туннель, чтобы открыть проект по постоянному адресу \(stable)."
            }
            // Quick Tunnel links die with the process, so a link the user
            // saved earlier is already gone — say it instead of leaving them
            // to discover it in a browser.
            if !historyLinks.isEmpty {
                return "Локальный сайт работает. Прошлая ссылка уже не действует: Quick Tunnel выдаёт новую при каждом запуске."
            }
            return "Локальный сайт работает. Запустите туннель, чтобы получить ссылку для интернета."
        case .tunnelStarting: return "Cloudflare выдаёт временную публичную ссылку."
        case .starting: return "Сначала запускаем локальный сайт."
        case .stopped:
            if project.isCustomTunnel, let stable = project.customPublicURL {
                return "Запустите публикацию, чтобы открыть проект по постоянному адресу \(stable)."
            }
            if !historyLinks.isEmpty {
                return "Прошлая ссылка уже не действует. Запустите публикацию, чтобы получить новую."
            }
            return "Запустите публикацию, чтобы открыть проект через интернет."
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

    /// History lines look like `19.10.2026, 20:00:00 Expired  https://…`.
    private var historyLinks: [(label: String, url: String)] {
        store.urlHistory(project).compactMap { line in
            guard let range = line.range(of: "https://") else { return nil }
            let url = String(line[range.lowerBound...])
            let label = String(line[..<range.lowerBound]).replacingOccurrences(of: "Expired", with: "").trimmingCharacters(in: .whitespaces)
            return (label.isEmpty ? url : label, url)
        }
    }
}

struct ProjectEditor: View {
    @State var project: Project
    let title: String
    var initialToken: String = ""
    let onSave: (Project, String) -> Void
    let onCancel: () -> Void
    var isEditing = false
    @State private var validationError: String? = nil
    @State private var tunnelToken = ""
    var body: some View {
        VStack(alignment: .leading, spacing: 15) {
            Text(title).font(.title2.weight(.semibold))
            Text("Параметры определены автоматически. Команду и порт можно изменить.").font(.subheadline).foregroundStyle(.secondary)
            Form {
                TextField("Название проекта", text: $project.name)
                Picker("Фреймворк", selection: $project.framework) {
                    ForEach(ProjectCatalog.frameworks(including: project.framework), id: \.self) { Text($0).tag($0) }
                }
                Picker("Пакетный менеджер", selection: $project.packageManager) {
                    ForEach(ProjectCatalog.packageManagers(including: project.packageManager), id: \.self) { Text($0).tag($0) }
                }
                TextField("Команда запуска", text: $project.command, axis: .vertical).lineLimit(1...3)
                HStack {
                    Text("Порт")
                    Spacer()
                    TextField("Порт", value: $project.port, format: .number)
                        .frame(width: 90)
                        .multilineTextAlignment(.trailing)
                        .onChange(of: project.port) { _, value in
                            if ProjectPortAllocator.isValid(value) { validationError = nil }
                        }
                }
                LabeledContent("Папка", value: project.path).lineLimit(1)
            }
            if ProductionMode.supports(framework: project.framework) {
                Toggle("Публиковать production-сборку", isOn: $project.production)
                if project.production {
                    LabeledContent("Команда публикации", value: ProductionMode.serveCommand(framework: project.framework, packageManager: project.packageManager, port: project.port))
                        .lineLimit(1)
                        .font(.caption)
                }
                Text("Зрители получат собранную версию: один бандл вместо десятков модулей, первый экран появляется в несколько раз быстрее. Перед запуском проект собирается заново, если исходники изменились.")
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            VStack(alignment: .leading, spacing: 8) {
                Picker("Ссылка в интернете", selection: Binding(get: { TunnelMode.normalized(project.tunnelMode) }, set: { project.tunnelMode = $0 })) {
                    Text("Быстрая (trycloudflare.com)").tag(TunnelMode.quick)
                    Text("Свой домен (Cloudflare Tunnel)").tag(TunnelMode.custom)
                }
                if project.isCustomTunnel {
                    SecureField("Токен туннеля", text: $tunnelToken)
                    TextField("Доменное имя, например app.example.com", text: $project.publicHostname)
                    Text("Создайте туннель в Cloudflare Zero Trust → Networks → Tunnels, скопируйте токен и добавьте Public hostname на http://localhost:\(project.port). Адрес не меняется при перезапуске.")
                        .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                } else {
                    Text("Бесплатная временная ссылка. Адрес меняется при каждом запуске туннеля.")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            Text("Фреймворк определяет, как менеджер подставит порт в команду запуска.")
                .font(.caption).foregroundStyle(.secondary)
            if let validationError { Text(validationError).font(.caption).foregroundStyle(.red) }
            HStack {
                Spacer()
                Button("Отмена", action: onCancel).keyboardShortcut(.cancelAction)
                Button(isEditing ? "Сохранить" : "Добавить проект") {
                    guard ProjectPortAllocator.isValid(project.port) else {
                        validationError = "Порт должен быть в диапазоне 1–65535."
                        return
                    }
                    if project.isCustomTunnel {
                        if tunnelToken.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                            validationError = "Укажите токен Cloudflare Tunnel."
                            return
                        }
                        guard let host = TunnelPlanner.normalizeHostname(project.publicHostname) else {
                            validationError = "Укажите корректное доменное имя, например app.example.com."
                            return
                        }
                        project.publicHostname = host
                    }
                    onSave(project, tunnelToken)
                }.keyboardShortcut(.defaultAction).buttonStyle(.borderedProminent)
            }
        }
        .padding(24).frame(width: 520)
        .onAppear { tunnelToken = initialToken }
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
    @State private var text = ""
    @State private var loading = false
    @State private var hasInstallLog = false
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack { Text("\(project.name) · Логи").font(.title3.weight(.semibold)); Spacer(); Button("Готово") { dismiss() } }
            Picker("Лог", selection: $selected) {
                Text(project.production ? "Сервер сборки" : "Dev-сервер").tag("server")
                if project.production, ProductionMode.supports(framework: project.framework) {
                    Text("Сборка").tag("build")
                }
                if hasInstallLog { Text("Установка").tag("install") }
                Text("Туннель Cloudflare").tag("tunnel")
            }.pickerStyle(.segmented)
            ScrollView {
                Text(loading ? "Загрузка…" : (text.isEmpty ? "Лог пока пуст." : text))
                    .font(.system(.caption, design: .monospaced)).textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading).padding(10)
            }.background(.quaternary.opacity(0.35), in: RoundedRectangle(cornerRadius: 10))
            Text("Полные файлы логов открываются как есть и могут содержать секреты; здесь текст редактирован.")
                .font(.caption)
                .foregroundStyle(.orange)
            HStack {
                Button("Обновить") { Task { await reload() } }
                Button("Копировать") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(text, forType: .string)
                    store.notice = "Логи скопированы"
                }
                Button("Очистить") { store.clearLogs(project); Task { await reload() } }
                Button("Экспорт…") { Task { await exportLogs() } }
                Button("Открыть файлы логов") { store.showLogs(project) }
                Spacer()
            }
        }
        .padding(20).frame(width: 650, height: 450)
        // Read once per selection instead of twice per SwiftUI body evaluation.
        .task(id: selected) { await reload() }
    }

    private func reload() async {
        loading = true
        let path = LocalSharePaths.log(project, "install").path
        hasInstallLog = await Task.detached(priority: .utility) { FileManager.default.fileExists(atPath: path) }.value
        text = await store.logTextAsync(project, selected)
        loading = false
    }

    /// Redacted copy of both logs, safe to attach to a bug report.
    private func exportLogs() async {
        let text = await store.redactedLogExport(project)
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "\(project.name)-logs.txt"
        panel.allowedContentTypes = [.plainText]
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            try text.write(to: url, atomically: true, encoding: .utf8)
            store.notice = "Логи экспортированы"
        } catch {
            store.error = "Не удалось сохранить логи: \(error.localizedDescription)"
        }
    }
}

struct SettingsView: View {
    @Bindable var store: ProjectStore
    @Environment(\.dismiss) private var dismiss
    @State private var cloudflaredVersion = "Проверяем…"
    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack { Text("Настройки").font(.title2.weight(.semibold)); Spacer(); Button("Готово") { dismiss() }.keyboardShortcut(.defaultAction) }
            LabeledContent("Local Share Manager", value: Self.appVersion)
            Toggle("Не давать Mac уснуть, пока идёт публикация", isOn: Binding(get: { store.keepAwake }, set: { store.setKeepAwake($0) }))
            LabeledContent("cloudflared") {
                HStack(spacing: 8) {
                    Text(cloudflaredVersion).font(.callout.monospaced())
                    if !store.cloudflaredInstalled {
                        Text("не найден").font(.caption.weight(.medium)).foregroundStyle(.orange)
                    }
                }
            }
            Text(LocalSharePaths.cloudflared)
                .font(.caption2.monospaced()).foregroundStyle(.secondary).textSelection(.enabled).lineLimit(1).truncationMode(.middle)
            if !store.cloudflaredInstalled {
                Text("Установите: brew install cloudflared. Приложение ищет cloudflared в PATH, ~/.local/bin и Homebrew; можно задать свой путь переменной LOCALSHARE_CLOUDFLARED.")
                    .font(.caption).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
            }
            Text("Проекты и настройки: \(LocalSharePaths.support.path)").font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
            Text("Логи: \(LocalSharePaths.logs.path)").font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
            HStack(spacing: 8) {
                Button("Открыть папку данных") { store.open(LocalSharePaths.support.path) }
                Button("Открыть логи") { store.open(LocalSharePaths.logs.path) }
                Spacer()
            }
            .buttonStyle(.bordered)
            Spacer()
        }
        .padding(24)
        .frame(width: 540, height: 340)
        .task {
            let executable = LocalSharePaths.cloudflared
            cloudflaredVersion = await Task.detached(priority: .utility) {
                CloudflaredVersionReader.version(at: executable)
            }.value
        }
    }

    /// Read from the bundle so the user can confirm which build is running.
    /// `swift run` has no Info.plist, hence the "dev" fallback.
    static var appVersion: String {
        let info = Bundle.main.infoDictionary
        let short = info?["CFBundleShortVersionString"] as? String ?? "dev"
        guard let build = info?["CFBundleVersion"] as? String, !build.isEmpty else { return short }
        return "\(short) (\(build))"
    }
}

struct MenuBarView: View {
    @Bindable var store: ProjectStore
    @Environment(\.openWindow) private var openWindow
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
                    if runtime.publicHealthFailed {
                        Text("Публичный сайт не отвечает")
                        Button("Проверить снова") { Task { await store.recheckPublicLink(project) } }
                        Button("Создать новую ссылку") { Task { await store.recreatePublicLink(project) } }
                    }
                    Button("Показать QR-код") { showMainWindow(); store.selectedQR = project }
                    Button("Скопировать публичную ссылку") { store.copy(project) }
                    if let url = store.url(project) { Button("Открыть публичную ссылку") { store.open(url) } }
                    Button("Остановить") { Task { await store.stop(project) } }
                }
                Toggle("Запускать при входе", isOn: Binding(get: { project.autoStart }, set: { store.requestAutostart(project, $0) }))
            } label: {
                Label(project.name, systemImage: store.runtime[project.id]?.needsAttention == true ? "exclamationmark.triangle.fill" : isOnline(project) ? "circle.fill" : "circle")
            }
        }
        Divider()
        Toggle("Не давать Mac уснуть", isOn: Binding(get: { store.keepAwake }, set: { store.setKeepAwake($0) }))
        Button("Остановить все…") { showMainWindow(); store.showStopAllConfirmation = true }
        Button("Открыть Local Share Manager") { showMainWindow() }
    }

    private func showMainWindow() {
        NSApp.activate(ignoringOtherApps: true)
        openWindow(id: "main")
    }

    private func isOnline(_ project: Project) -> Bool {
        guard let runtime = store.runtime[project.id] else { return false }
        if case .online = runtime.status { return true }
        return false
    }
}
