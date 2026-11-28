import SwiftUI
import MapKit

/// 「場所でZap」の場所を登録する画面。
/// 地図を動かして中央のピンの位置を場所として登録する。
struct AddLocationRuleView: View {
    @Environment(\.dismiss) private var dismiss

    @State private var title = ""
    @State private var radiusMeters = 150
    @State private var dwellMinutes = 30
    @State private var notifyBeforeMinutes = 10
    @State private var center = LocationPickerMap.initialCoordinate
    @State private var isSaving = false
    @State private var errorMessage: String? = nil

    private static let radiusOptions = [100, 150, 200, 300, 500, 1000]

    private var canSave: Bool {
        !title.trimmingCharacters(in: .whitespaces).isEmpty && !isSaving
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                LocationPickerMap(center: $center, radiusMeters: radiusMeters)
                    .frame(height: 280)

                Form {
                    Section {
                        TextField("例：ゲームセンター", text: $title)
                    } header: {
                        Text("場所の名前")
                    } footer: {
                        Text("地図を動かして、ピンを登録したい場所に合わせてください。")
                    }

                    Section {
                        Picker("範囲（半径）", selection: $radiusMeters) {
                            ForEach(Self.radiusOptions, id: \.self) { meters in
                                Text("\(meters)m").tag(meters)
                            }
                        }
                    } footer: {
                        Text("GPSの誤差があるため、範囲は150m以上がおすすめです。")
                    }

                    ZapTimingSection(dwellMinutes: $dwellMinutes, notifyBeforeMinutes: $notifyBeforeMinutes)

                    if let errorMessage {
                        Section {
                            Text(errorMessage)
                                .font(.caption)
                                .foregroundStyle(.red)
                        }
                    }
                }
            }
            .navigationTitle("場所を追加")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("キャンセル") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    if isSaving {
                        ProgressView()
                    } else {
                        Button("保存") { save() }
                            .disabled(!canSave)
                    }
                }
            }
            .onAppear {
                // 地図に現在地を出し、保存後すぐに出入りを検知できるよう許可を求めておく
                if LocationMonitor.shared.authorizationStatus == .notDetermined {
                    LocationMonitor.shared.requestAlwaysAuthorization()
                }
            }
        }
    }

    private func save() {
        isSaving = true
        errorMessage = nil
        Task {
            do {
                _ = try await APIClient.shared.createLocationRule(
                    title: title.trimmingCharacters(in: .whitespaces),
                    latitude: center.latitude,
                    longitude: center.longitude,
                    radiusMeters: radiusMeters,
                    dwellMinutes: dwellMinutes,
                    notifyBeforeMinutes: notifyBeforeMinutes
                )
                dismiss()
            } catch {
                errorMessage = "保存に失敗しました: \(error.localizedDescription)"
            }
            isSaving = false
        }
    }
}

// MARK: - AddLocationExclusionView

/// 除外エリア（自宅など）を登録する画面。
/// この範囲内のコンビニは自動検出の対象にしない。
struct AddLocationExclusionView: View {
    @Environment(\.dismiss) private var dismiss

    @State private var title = ""
    @State private var radiusMeters = 100
    @State private var center = LocationPickerMap.initialCoordinate
    @State private var isSaving = false
    @State private var errorMessage: String? = nil

    private static let radiusOptions = [50, 100, 150, 200, 300, 500]

    private var canSave: Bool {
        !title.trimmingCharacters(in: .whitespaces).isEmpty && !isSaving
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                LocationPickerMap(center: $center, radiusMeters: radiusMeters)
                    .frame(height: 280)

                Form {
                    Section {
                        TextField("例：自宅、職場", text: $title)
                    } header: {
                        Text("エリアの名前")
                    } footer: {
                        Text("地図を動かして、ピンを自宅などに合わせてください。")
                    }

                    Section {
                        Picker("範囲（半径）", selection: $radiusMeters) {
                            ForEach(Self.radiusOptions, id: \.self) { meters in
                                Text("\(meters)m").tag(meters)
                            }
                        }
                    } footer: {
                        Text("この範囲内にあるコンビニでは、どれだけ滞在してもZapされません。")
                    }

                    if let errorMessage {
                        Section {
                            Text(errorMessage)
                                .font(.caption)
                                .foregroundStyle(.red)
                        }
                    }
                }
            }
            .navigationTitle("除外エリアを追加")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("キャンセル") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    if isSaving {
                        ProgressView()
                    } else {
                        Button("保存") { save() }
                            .disabled(!canSave)
                    }
                }
            }
        }
    }

    private func save() {
        isSaving = true
        errorMessage = nil
        Task {
            do {
                _ = try await APIClient.shared.createLocationExclusion(
                    title: title.trimmingCharacters(in: .whitespaces),
                    latitude: center.latitude,
                    longitude: center.longitude,
                    radiusMeters: radiusMeters
                )
                dismiss()
            } catch {
                errorMessage = "保存に失敗しました: \(error.localizedDescription)"
            }
            isSaving = false
        }
    }
}

// MARK: - EditLocationRuleTimingView

/// 登録済みの場所・コンビニ自動検出の、滞在時間とZap前通知を変更する画面
struct EditLocationRuleTimingView: View {
    @Environment(\.dismiss) private var dismiss

    let rule: LocationRule

    @State private var dwellMinutes: Int
    @State private var notifyBeforeMinutes: Int
    @State private var isSaving = false
    @State private var errorMessage: String? = nil

    init(rule: LocationRule) {
        self.rule = rule
        _dwellMinutes = State(initialValue: rule.dwellMinutes)
        _notifyBeforeMinutes = State(initialValue: rule.notifyBeforeMinutes)
    }

    var body: some View {
        NavigationStack {
            Form {
                ZapTimingSection(dwellMinutes: $dwellMinutes, notifyBeforeMinutes: $notifyBeforeMinutes)

                if let errorMessage {
                    Section {
                        Text(errorMessage)
                            .font(.caption)
                            .foregroundStyle(.red)
                    }
                }
            }
            .navigationTitle(rule.title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("キャンセル") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    if isSaving {
                        ProgressView()
                    } else {
                        Button("保存") { save() }
                    }
                }
            }
        }
    }

    private func save() {
        isSaving = true
        errorMessage = nil
        Task {
            do {
                _ = try await APIClient.shared.updateLocationRule(
                    ruleId: rule.id,
                    dwellMinutes: dwellMinutes,
                    notifyBeforeMinutes: notifyBeforeMinutes
                )
                dismiss()
            } catch {
                errorMessage = "保存に失敗しました: \(error.localizedDescription)"
            }
            isSaving = false
        }
    }
}

#Preview {
    AddLocationRuleView()
}
