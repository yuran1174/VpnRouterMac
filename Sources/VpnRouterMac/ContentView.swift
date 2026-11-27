import SwiftUI
import AppKit

struct ContentView: View {
    @ObservedObject var core: VpnCore

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("VPN Router").font(.title2).bold()
                Spacer()
                Button("Выход") { NSApplication.shared.terminate(nil) }
                    .buttonStyle(.plain)
                    .foregroundColor(.secondary)
                    .font(.caption)
            }
            Text("Весь трафик по умолчанию идёт туда, что выбрано ниже. Отдельные сайты из списка — всегда через свой VPN, независимо от общей настройки.")
                .font(.caption)
                .foregroundColor(.secondary)

            Picker("Остальной трафик:", selection: $core.defaultRouteTarget) {
                ForEach(core.services) { s in
                    Text(s.name).tag(s.name)
                }
            }
            .onChange(of: core.defaultRouteTarget) { _ in
                core.refreshServices { core.reapplyAll(silent: true) }
            }

            HStack {
                Picker("Для сайтов ниже:", selection: $core.selectedService) {
                    ForEach(core.services) { s in
                        Text(s.connected ? "\(s.name) ✓" : s.name).tag(Optional(s))
                    }
                }
                Button(action: { core.refreshServices() }) {
                    Image(systemName: "arrow.clockwise")
                }
                .help("Обновить список VPN")
            }

            if let original = core.editingOriginalTarget {
                HStack {
                    Text("Редактирование: \(original)")
                        .font(.caption2)
                        .foregroundColor(.secondary)
                    Spacer()
                    Button("Отмена") {
                        core.editingOriginalTarget = nil
                        core.hostText = ""
                    }
                    .buttonStyle(.plain)
                    .font(.caption2)
                }
            }
            HStack {
                TextField("Сайт, IP или подсеть (192.168.10.0/24)", text: $core.hostText)
                    .onSubmit { saveRule() }
                Button("Убрать") {
                    core.removeRule(target: core.hostText)
                    core.hostText = ""
                    core.editingOriginalTarget = nil
                }
                Button("Сохранить") { saveRule() }
            }

            GroupBox("MTU VPN-интерфейса") {
                VStack(alignment: .leading, spacing: 6) {
                    Text("Если сайт через VPN зависает (маршрут есть, а страница не грузится) — попробуй подобрать автоматически.")
                        .font(.caption2)
                        .foregroundColor(.secondary)
                    HStack {
                        TextField("MTU", text: $core.mtuText).frame(width: 70)
                        Button("Применить") {
                            if let value = Int(core.mtuText) { core.applyMtu(value) }
                        }
                        Button("Подобрать автоматически") {
                            core.autoMtu(target: selectedRuleTarget ?? core.hostText)
                        }
                    }
                }
                .padding(.top, 4)
            }

            Text("Настроенные маршруты").bold()
            List(core.rules, id: \.id, selection: $core.selectedRuleID) { rule in
                Text("\(rule.target) → \(rule.serviceName)\(rule.mtu.map { " · MTU \($0)" } ?? "")")
                    .contentShape(Rectangle())
                    .onTapGesture(count: 2) { startEditing(rule) }
                    .help("Двойной клик — редактировать")
            }
            .frame(minHeight: 110, maxHeight: 150)

            HStack {
                Button("Переприменить всё") { core.reapplyAll() }
                Spacer()
                Button("Удалить выбранное") {
                    if let id = core.selectedRuleID { core.removeRule(target: id) }
                }
            }

            Text("Журнал").bold()
            ScrollView {
                Text(core.log)
                    .font(.system(size: 10, design: .monospaced))
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .textSelection(.enabled)
            }
            .frame(height: 110)
            .background(Color(nsColor: .textBackgroundColor))
        }
        .padding(16)
        .frame(width: 440)
        .onAppear { core.refreshServices() }
        .onReceive(NotificationCenter.default.publisher(for: .mtuAutoDetected)) { note in
            if let mtu = note.object as? Int {
                core.mtuText = String(mtu)
            }
        }
    }

    private var selectedRuleTarget: String? {
        core.rules.first(where: { $0.id == core.selectedRuleID })?.target
    }

    private func startEditing(_ rule: RuleEntry) {
        core.editingOriginalTarget = rule.target
        core.hostText = rule.target
        core.selectedRuleID = rule.id
        if let match = core.services.first(where: { $0.name == rule.serviceName }) {
            core.selectedService = match
        }
    }

    private func saveRule() {
        let newTarget = core.hostText.trimmingCharacters(in: .whitespaces)
        if let original = core.editingOriginalTarget, original != newTarget, !newTarget.isEmpty {
            core.removeRule(target: original)
        }
        core.addRule(target: core.hostText)
        core.hostText = ""
        core.editingOriginalTarget = nil
    }
}
