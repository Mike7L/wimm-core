import SwiftUI
import WimmSecretary

struct ExecutionPanel: View {
    let vik: VikAssistant
    @State private var draft = ExecutionDesk.Draft()
    @State private var selection = 0
    @State private var openItems: [SecretaryOpenItems.Item] = []
    @AppStorage("WimmStudio.execution.machine") private var machine = ""
    @AppStorage("WimmStudio.execution.hostFolder") private var hostFolder = ""

    private func item(_ matter: String) -> SecretaryOpenItems.Item? {
        guard let number = SecretaryOpenItems.number(matter) else { return nil }
        return openItems.first { $0.number == number }
    }
    private var desk: ExecutionDesk { vik.tasks.executions }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("Поручения по делам").font(.headline)
                Spacer()
                if desk.busy { ProgressView().controlSize(.small) }
                Button("Папка обмена…") {
                    let panel = NSOpenPanel()
                    panel.canChooseDirectories = true
                    panel.canChooseFiles = false
                    if panel.runModal() == .OK, let url = panel.url {
                        selection = 0
                        desk.discover(url)
                    }
                }
            }
            HStack {
                TextField("Компьютер в Herdr", text: $machine)
                TextField("Папка адаптера на нём", text: $hostFolder)
                Button("Подключить") {
                    do {
                        selection = 0
                        desk.discover(try HerdrPlace(machine: machine, folder: hostFolder).url)
                    } catch { desk.notice = error.localizedDescription }
                }.disabled(machine.isEmpty || hostFolder.isEmpty)
            }
            if let directory = desk.directory {
                Text(verbatim: HerdrPlace(directory).map { $0.machine + " · " + $0.folder } ?? directory.path).font(.caption)
            }
            if desk.routes.indices.contains(selection) { form(desk.routes[selection]) }
            if !desk.notice.isEmpty { Text(desk.notice).foregroundStyle(.secondary) }
            let records = desk.history.filter { $0.workspace == vik.executionWorkspace }
            let groups = Dictionary(grouping: records, by: { $0.request.matter })
            ForEach(groups.keys.sorted(), id: \.self) { matter in
                Divider()
                if let entry = item(matter) {
                    Text(matter + " · Дело открыто").font(.headline)
                    Text(verbatim: entry.text).lineLimit(4)
                } else {
                    Text(matter + " · Нет среди открытых дел").font(.headline)
                }
                ForEach(groups[matter] ?? []) { record in
                    attempt(record)
                }
            }
        }.disabled(!vik.tasks.canExchange || desk.busy)
        .task(id: vik.executionWorkspace) {
            let document = vik.executionDocument()
            let items = await Task.detached(priority: .utility) { SecretaryOpenItems.items(in: document) }.value
            if !Task.isCancelled { openItems = items }
        }
    }

    private func form(_ route: ExecutionRoute) -> some View {
        VStack(alignment: .leading) {
            Picker("Маршрут", selection: $selection) {
                ForEach(desk.routes.indices, id: \.self) { i in Text(desk.routes[i].label).tag(i) }
            }
            Text("Версия · " + route.contextSnapshot).font(.caption)
            HStack {
                TextField("D-номер", text: $draft.number)
                TextField("Ответственный", text: $draft.owner)
            }
            if let entry = item(draft.number) {
                Text(verbatim: entry.text).lineLimit(4).foregroundStyle(.secondary)
            }
            TextField("Кого ждём (если нужно)", text: $draft.waitingFor)
            TextField("Почему ждём", text: $draft.reason)
            Text("Исполнитель получит D-номер, поручение, критерий и контекст. Проект только для чтения.").font(.caption)
            TextField("Поручение", text: $draft.prompt, axis: .vertical)
            TextField("Критерий приёмки", text: $draft.acceptance, axis: .vertical)
            TextField("Разрешённый контекст или протокол", text: $draft.context, axis: .vertical)
            Toggle("Требуется запуск тестов", isOn: $draft.tests)
            Toggle("Продолжение предыдущей попытки", isOn: $draft.continuing)
            if desk.startsRuns {
                Text("Запуск начнётся сразу на \(route.host) и тратит лимит \(route.executor) там. Результат придёт сам.")
                    .font(.caption)
            }
            Button((desk.startsRuns ? "Запустить · " : "Передать поручение · ") + route.host) {
                desk.submit(draft, route: route, workspace: vik.executionWorkspace, document: vik.executionDocument())
            }
            if let checked = desk.checked, let number = SecretaryOpenItems.number(draft.number),
               desk.latest("D\(number)", workspace: vik.executionWorkspace)?.id == checked {
                Button("Запустить новую попытку, даже если предыдущая ещё идёт") {
                    desk.submit(draft, route: route, workspace: vik.executionWorkspace,
                                document: vik.executionDocument(), replacing: checked)
                }
            }
        }
    }

    private func attempt(_ record: ExecutionRecord) -> some View {
        let request = record.request
        let current = desk.latest(request.matter, workspace: record.workspace)?.id == record.id
        return VStack(alignment: .leading, spacing: 5) {
            Text(request.matter + " · " + record.state.rawValue + (current ? "" : " · история")).bold()
            Text(request.route.label)
            DisclosureGroup("Параметры попытки") {
                Text(verbatim: request.route.contextSnapshot)
                Text(verbatim: request.requiredCapabilities.joined(separator: ", "))
                if let parent = request.parentRunID { Text("Продолжение " + parent.uuidString) }
                Text(verbatim: request.context)
            }.font(.caption)
            Text(record.id.uuidString + " · " + record.created.formatted()).font(.caption)
            Text(verbatim: request.prompt)
            Text("Приёмка · " + request.acceptance)
            Text("Ответственный · " + record.owner)
            if !record.waitingFor.isEmpty { Text("Ждём " + record.waitingFor + " · " + record.reason) }
            ForEach(record.events, id: \.sequence) { event in
                Text("#\(event.sequence) · \(event.time) · \(event.state.rawValue)").font(.caption)
                if let text = event.question ?? event.result { Text(verbatim: text) }
                if let session = event.sessionID { Text("Сессия " + session).font(.caption) }
                Text(verbatim: (event.evidence + event.artifacts).joined(separator: "\n")).font(.caption)
            }
            if !record.finished {
                HStack {
                    Button("Проверить статус") { desk.refresh(record) }
                    if current && record.events.isEmpty {
                        Button("Повторить доставку") { desk.redeliver(record) }
                    }
                }
            }
            ForEach(record.reviews.indices, id: \.self) { i in
                Text(record.reviews[i].date.formatted()).font(.caption)
                Text((record.reviews[i].accepted ? "Принято · " : "Отклонено · ") + record.reviews[i].reason)
            }
            if current && record.state == .answered {
                ExecutionReview(desk: desk, record: record)
            }
            if current {
                Button("Заполнить для новой попытки") {
                    draft = .init(number: request.matter, prompt: request.prompt, acceptance: request.acceptance,
                                  owner: record.owner, waitingFor: record.waitingFor, reason: record.reason,
                                  context: request.context, tests: request.requiredCapabilities.contains("tests"))
                }
            }
        }
    }
}

private struct ExecutionReview: View {
    let desk: ExecutionDesk
    let record: ExecutionRecord
    @State private var reason = ""
    var body: some View {
        HStack {
            TextField("Что проверено", text: $reason)
            Button("Принять") { review(true) }
            Button("Отклонить") { review(false) }
        }
    }
    private func review(_ accepted: Bool) {
        desk.review(record, accepted: accepted, reason: reason)
        reason = ""
    }
}
