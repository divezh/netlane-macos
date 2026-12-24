import SwiftUI
import NetlaneCore

struct RulesView: View {
    @EnvironmentObject var model: AppModel

    var body: some View {
        Page(title: "Правила") {
            Text("Набор решает, какие сайты идут через VPN. Правила программ на iPhone не действуют: система не говорит, какому приложению принадлежит соединение.")
                .font(.footnote).foregroundColor(Theme.muted)
            Card {
                ForEach(Array(model.state.ruleSets.enumerated()), id: \.element.id) { index, set in
                    if index > 0 { Hairline() }
                    NavigationLink { RuleSetView(ruleSet: set) } label: { row(set) }.buttonStyle(.plain)
                }
            }
            Button("Новый набор") {
                let name = model.state.freeRuleSetName("Мои правила")
                model.change { try $0.addRuleSet(name, Routing(mode: "selective", destinations: [])) }
            }
            .buttonStyle(MainButtonStyle(stops: true)).disabled(model.state.ruleSets.count >= ClientState.maxRuleSets)
        }
    }

    private func row(_ set: RuleSet) -> some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text(set.name).font(.subheadline).foregroundColor(Theme.ink)
                Text((set.managed ? "от администратора · " : "") + set.routing.summary).font(.caption).foregroundColor(Theme.faint).lineLimit(1)
            }
            Spacer(minLength: 8)
            if set.id == model.state.selectedRuleSet.id { Image(systemName: "checkmark").font(.footnote.weight(.bold)).foregroundColor(Theme.accent) }
            Image(systemName: "chevron.right").font(.caption).foregroundColor(Theme.faint)
        }
        .padding(.horizontal, 14).frame(minHeight: 54).contentShape(Rectangle())
    }
}

/// One set. The built-in one and the administrator's are read-only.
struct RuleSetView: View {
    @EnvironmentObject var model: AppModel
    @Environment(\.dismiss) private var dismiss
    let ruleSet: RuleSet
    @State private var name: String
    @State private var mode: String
    @State private var addresses: String
    @State private var problem: String?

    init(ruleSet: RuleSet) {
        self.ruleSet = ruleSet
        _name = State(initialValue: ruleSet.name)
        _mode = State(initialValue: ruleSet.routing.mode)
        _addresses = State(initialValue: ruleSet.routing.destinations.joined(separator: "\n"))
    }

    private var readOnly: Bool { ruleSet.builtin || ruleSet.managed }
    private var lines: [String] { addresses.components(separatedBy: .newlines).map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty } }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                if readOnly {
                    Text(ruleSet.builtin ? "Весь трафик идёт через VPN, кроме локальной сети." : "Набор задаёт администратор подписки, изменить его нельзя.")
                        .font(.subheadline).foregroundColor(Theme.muted)
                } else { TextField("Название", text: $name).textFieldStyle(.roundedBorder) }
                if !ruleSet.builtin {
                    Picker("Режим", selection: $mode) {
                        Text("Через VPN только эти").tag("selective")
                        Text("Всё, кроме этих").tag("general")
                    }
                    .pickerStyle(.segmented).disabled(readOnly)
                    Text("Сайты и адреса, по одному в строке: example.com, *.example.com, 203.0.113.0/24. Сейчас: " + Plural.addresses(lines.count) + " из 256.")
                        .font(.footnote).foregroundColor(Theme.faint)
                    TextEditor(text: $addresses)
                        .font(.system(.footnote, design: .monospaced)).scrollContentBackground(.hidden)
                        .textInputAutocapitalization(.never).autocorrectionDisabled().keyboardType(.URL)
                        .padding(8).frame(minHeight: 240)
                        .background(RoundedRectangle(cornerRadius: 10).fill(Theme.card)).overlay(RoundedRectangle(cornerRadius: 10).stroke(Theme.line))
                        .disabled(readOnly)
                }
                if let problem = problem { Text(problem).font(.footnote).foregroundColor(Theme.danger) }
                if ruleSet.id != model.state.selectedRuleSet.id && model.state.availableRuleSets.contains(where: { $0.id == ruleSet.id }) {
                    Button("Использовать этот набор") { model.select(ruleSet: ruleSet.id) }.buttonStyle(MainButtonStyle(stops: false))
                }
                if !readOnly { Button("Удалить набор", role: .destructive) { if model.change({ try $0.removeRuleSet(ruleSet.id) }) { dismiss() } }.font(.subheadline) }
            }
            .padding(16)
        }
        .background(Theme.ground.ignoresSafeArea())
        .navigationTitle(ruleSet.name).navigationBarTitleDisplayMode(.inline)
        .toolbar { if !readOnly { ToolbarItem(placement: .confirmationAction) { Button("Сохранить", action: save) } } }
    }

    private func save() {
        do {
            // The programs stay in the set for the other clients.
            for line in lines {
                do { _ = try Routing.normalizeDestination(line) }
                catch let error as FormatError { throw FormatError("«" + line + "»: " + error.message) }
            }
            var routing = Routing(mode: mode, destinations: lines, applications: ruleSet.routing.applications)
            try routing.validate()
            problem = nil
            if model.save(ruleSet: ruleSet.id, name: name.trimmingCharacters(in: .whitespaces), routing: routing) { dismiss() }
        } catch { problem = (error as? FormatError)?.message ?? error.localizedDescription }
    }
}
