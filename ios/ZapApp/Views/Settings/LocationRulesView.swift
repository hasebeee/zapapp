import SwiftUI
import CoreLocation

/// 「場所でZap」の設定画面（コンビニ自動検出・登録した場所・除外エリア）
struct LocationRulesView: View {
    @State private var rules: [LocationRule] = []
    @State private var exclusions: [LocationExclusion] = []
    @State private var isLoading = false
    @State private var isTogglingConvenience = false
    @State private var errorMessage: String? = nil
    @State private var showAddRule = false
    @State private var showAddExclusion = false
    @State private var editingRule: LocationRule? = nil
    @State private var authorizationStatus = LocationMonitor.shared.authorizationStatus

    private var convenienceRule: LocationRule? {
        rules.first { $0.kind == .convenienceStore }
    }

    private var places: [LocationRule] {
        rules.filter { $0.kind == .place }
    }

    var body: some View {
        List {
            if authorizationStatus != .authorizedAlways {
                Section {
                    VStack(alignment: .leading, spacing: 8) {
                        Label("位置情報を「常に」許可してください", systemImage: "location.slash")
                            .font(.subheadline.bold())
                            .foregroundStyle(.orange)
                        Text("アプリを閉じている間も場所への出入りを検知するために必要です。")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Button(authorizationStatus == .notDetermined ? "許可する" : "設定を開く") {
                            if authorizationStatus == .notDetermined {
                                LocationMonitor.shared.requestAlwaysAuthorization()
                            } else if let url = URL(string: UIApplication.openSettingsURLString) {
                                UIApplication.shared.open(url)
                            }
                        }
                        .font(.subheadline)
                    }
                    .padding(.vertical, 4)
                }
            }

            OwnerPauseSection()

            // コンビニ・快活CLUB 自動検出
            Section {
                Toggle(isOn: Binding(
                    get: { convenienceRule != nil },
                    set: { setConvenienceEnabled($0) }
                )) {
                    Label("コンビニ・快活CLUBで自動Zap", systemImage: "storefront")
                }
                .disabled(isTogglingConvenience)

                if let convenienceRule {
                    Button {
                        editingRule = convenienceRule
                    } label: {
                        HStack {
                            Text(convenienceRule.timingLabel)
                                .foregroundStyle(.primary)
                            Spacer()
                            Image(systemName: "chevron.right")
                                .font(.caption)
                                .foregroundStyle(.tertiary)
                        }
                    }
                }
            } header: {
                Text("コンビニ・快活CLUB")
            } footer: {
                Text("立ち止まった場所がコンビニか快活CLUBなら、指定の時間いると自動でZapされます。パチンコ店から150m以内のコンビニと、下の除外エリア内のお店は対象外です。")
            }

            // 登録した場所
            Section {
                if places.isEmpty && !isLoading {
                    Text("登録した場所はありません")
                        .foregroundStyle(.secondary)
                }
                ForEach(places) { rule in
                    Button {
                        editingRule = rule
                    } label: {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(rule.title)
                                .font(.body.bold())
                                .foregroundStyle(.primary)
                            Text("半径\(rule.radiusMeters ?? 0)m・\(rule.timingLabel)")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        .padding(.vertical, 2)
                    }
                }
                .onDelete(perform: deletePlaces)

                Button {
                    showAddRule = true
                } label: {
                    Label("場所を追加", systemImage: "plus")
                }
                .disabled(places.count >= 20)
            } header: {
                Text("登録した場所")
            } footer: {
                Text("登録した場所に指定の時間いると自動でZapされます。最大20か所まで登録できます。")
            }

            // 除外エリア
            Section {
                ForEach(exclusions) { exclusion in
                    VStack(alignment: .leading, spacing: 2) {
                        Text(exclusion.title)
                            .font(.body.bold())
                        Text("半径\(exclusion.radiusMeters)m")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    .padding(.vertical, 2)
                }
                .onDelete(perform: deleteExclusions)

                Button {
                    showAddExclusion = true
                } label: {
                    Label("除外エリアを追加", systemImage: "plus")
                }
            } header: {
                Text("除外エリア")
            } footer: {
                Text("自宅や職場の近くにコンビニ・快活CLUBがある場合に登録してください。この範囲内のお店ではZapされません。")
            }

            Section {
                Text("電源オフ・機内モードなどで位置を確認できない時はZapされません。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            if let errorMessage {
                Text(errorMessage)
                    .font(.caption)
                    .foregroundStyle(.red)
            }
        }
        .navigationTitle("場所でZap")
        .navigationBarTitleDisplayMode(.inline)
        .overlay {
            if isLoading && rules.isEmpty {
                ProgressView()
            }
        }
        .sheet(isPresented: $showAddRule, onDismiss: {
            Task { await load() }
        }) {
            AddLocationRuleView()
        }
        .sheet(isPresented: $showAddExclusion, onDismiss: {
            Task { await load() }
        }) {
            AddLocationExclusionView()
        }
        .sheet(item: $editingRule, onDismiss: {
            Task { await load() }
        }) { rule in
            EditLocationRuleTimingView(rule: rule)
        }
        .task {
            await load()
        }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.didBecomeActiveNotification)) { _ in
            authorizationStatus = LocationMonitor.shared.authorizationStatus
        }
        .refreshable {
            await load()
        }
    }

    private func load() async {
        isLoading = true
        defer { isLoading = false }
        authorizationStatus = LocationMonitor.shared.authorizationStatus
        do {
            async let fetchedRules = APIClient.shared.getLocationRules()
            async let fetchedExclusions = APIClient.shared.getLocationExclusions()
            rules = try await fetchedRules
            exclusions = try await fetchedExclusions
            errorMessage = nil
            LocationMonitor.shared.sync(rules: rules)
        } catch {
            errorMessage = "読み込みに失敗しました: \(error.localizedDescription)"
        }
    }

    private func setConvenienceEnabled(_ enabled: Bool) {
        isTogglingConvenience = true
        Task {
            defer { isTogglingConvenience = false }
            do {
                if enabled {
                    // 最初は「30分滞在でZap・10分前に通知」。行をタップして変更できる
                    _ = try await APIClient.shared.createConvenienceStoreRule(dwellMinutes: 30, notifyBeforeMinutes: 10)
                } else if let convenienceRule {
                    try await APIClient.shared.deleteLocationRule(ruleId: convenienceRule.id)
                }
            } catch {
                errorMessage = "変更に失敗しました: \(error.localizedDescription)"
            }
            await load()
        }
    }

    private func deletePlaces(at offsets: IndexSet) {
        let targets = offsets.map { places[$0] }
        rules.removeAll { rule in targets.contains { $0.id == rule.id } }
        Task {
            for rule in targets {
                do {
                    try await APIClient.shared.deleteLocationRule(ruleId: rule.id)
                } catch {
                    errorMessage = "削除に失敗しました: \(error.localizedDescription)"
                }
            }
            await load()
        }
    }

    private func deleteExclusions(at offsets: IndexSet) {
        let targets = offsets.map { exclusions[$0] }
        exclusions.remove(atOffsets: offsets)
        Task {
            for exclusion in targets {
                do {
                    try await APIClient.shared.deleteLocationExclusion(exclusionId: exclusion.id)
                } catch {
                    errorMessage = "削除に失敗しました: \(error.localizedDescription)"
                }
            }
            await load()
        }
    }
}

#Preview {
    NavigationStack {
        LocationRulesView()
    }
}
