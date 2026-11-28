import SwiftUI

// MARK: - OwnerPauseSection

/// 「場所でZap」画面の一時停止欄（本人）。
/// 停止中の表示・申請状況・パスワード入力・申請ボタンをまとめて出す。
struct OwnerPauseSection: View {
    @State private var requests: [LocationPauseRequest] = []
    @State private var code = ""
    @State private var isWorking = false
    @State private var errorMessage: String? = nil
    @State private var showRequestPause = false

    private var activePause: LocationPauseRequest? {
        requests.first { $0.isActive }
    }

    private var openRequest: LocationPauseRequest? {
        requests.first { $0.isOpen }
    }

    var body: some View {
        Section {
            if let activePause, let endsAt = activePause.endsAt {
                VStack(alignment: .leading, spacing: 4) {
                    Label("停止中", systemImage: "pause.circle.fill")
                        .font(.body.bold())
                        .foregroundStyle(.orange)
                    Text("\(endsAt.formatted(date: .abbreviated, time: .shortened)) まで場所でZapは動きません")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Button("今すぐ再開する") {
                    run { try await APIClient.shared.endPause(id: activePause.id) }
                }
            } else if let openRequest {
                VStack(alignment: .leading, spacing: 4) {
                    Text(openRequest.status == .pending ? "申請中" : "パスワードが発行されました")
                        .font(.body.bold())
                    Text("\(openRequest.controllerName)さんに\(openRequest.durationLabel)の停止を申請しています")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                if openRequest.status == .issued {
                    TextField("監視者から聞いた6桁のパスワード", text: $code)
                        .keyboardType(.numberPad)
                        .textContentType(.oneTimeCode)
                    Button("停止する") {
                        let entered = code.trimmingCharacters(in: .whitespaces)
                        run {
                            _ = try await APIClient.shared.redeemPauseCode(id: openRequest.id, code: entered)
                            code = ""
                        }
                    }
                    .disabled(code.trimmingCharacters(in: .whitespaces).count != 6)
                }

                Button("申請を取り消す", role: .destructive) {
                    run { try await APIClient.shared.cancelPauseRequest(id: openRequest.id) }
                }
            } else {
                Button {
                    showRequestPause = true
                } label: {
                    Label("一時停止を申請", systemImage: "pause.circle")
                }
            }

            if let errorMessage {
                Text(errorMessage)
                    .font(.caption)
                    .foregroundStyle(.red)
            }
        } header: {
            Text("一時停止")
        } footer: {
            Text("監視者に停止したい時間を申請し、発行されたパスワードを入力すると、その時から申請した時間だけ場所でZapが止まります。")
        }
        .disabled(isWorking)
        .sheet(isPresented: $showRequestPause, onDismiss: {
            Task { await load() }
        }) {
            RequestPauseView()
        }
        .task {
            await load()
        }
        .onReceive(NotificationCenter.default.publisher(for: .pushNotificationReceived)) { _ in
            Task { await load() }
        }
    }

    private func load() async {
        do {
            requests = try await APIClient.shared.getMyPauseRequests()
        } catch {
            errorMessage = "読み込みに失敗しました: \(error.localizedDescription)"
        }
    }

    private func run(_ action: @escaping () async throws -> Void) {
        isWorking = true
        errorMessage = nil
        Task {
            do {
                try await action()
            } catch {
                errorMessage = Self.serverMessage(from: error)
            }
            await load()
            isWorking = false
        }
    }

    /// サーバーの {"error": "..."} を取り出して表示する
    static func serverMessage(from error: Error) -> String {
        if case AppError.serverError(let raw) = error,
           let start = raw.firstIndex(of: "{"),
           let data = String(raw[start...]).data(using: .utf8),
           let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let message = json["error"] as? String {
            return message
        }
        return error.localizedDescription
    }
}

// MARK: - RequestPauseView

/// 監視者に一時停止を申請する画面
struct RequestPauseView: View {
    @EnvironmentObject private var appState: AppState
    @Environment(\.dismiss) private var dismiss

    @State private var relationships: [Relationship] = []
    @State private var selectedControllerId: String? = nil
    @State private var durationMinutes = 60
    @State private var reason = ""
    @State private var isSaving = false
    @State private var errorMessage: String? = nil

    private var controllerRelationships: [Relationship] {
        relationships.filter { $0.ownerUserId == appState.dbUserId }
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    if controllerRelationships.isEmpty {
                        Text("監視者がいません。先に招待してつながってください。")
                            .foregroundStyle(.secondary)
                    } else {
                        Picker("監視者", selection: $selectedControllerId) {
                            ForEach(controllerRelationships) { rel in
                                Text(rel.controllerUser?.displayName ?? rel.controllerUser?.email ?? rel.controllerUserId)
                                    .tag(Optional(rel.controllerUserId))
                            }
                        }
                    }
                } header: {
                    Text("申請先")
                }

                Section {
                    Picker("停止する時間", selection: $durationMinutes) {
                        ForEach(LocationPauseRequest.durationOptions, id: \.self) { minutes in
                            Text(LocationPauseRequest.durationLabel(minutes: minutes)).tag(minutes)
                        }
                    }
                    TextField("理由（任意）", text: $reason, axis: .vertical)
                } footer: {
                    Text("停止はパスワードを入力した時から始まります。監視者には申請した時間が表示されます。")
                }

                if let errorMessage {
                    Section {
                        Text(errorMessage)
                            .font(.caption)
                            .foregroundStyle(.red)
                    }
                }
            }
            .navigationTitle("一時停止を申請")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("キャンセル") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    if isSaving {
                        ProgressView()
                    } else {
                        Button("申請") { submit() }
                            .disabled(selectedControllerId == nil)
                    }
                }
            }
            .task {
                do {
                    relationships = try await APIClient.shared.getRelationships()
                    if selectedControllerId == nil {
                        selectedControllerId = controllerRelationships.first?.controllerUserId
                    }
                } catch {
                    errorMessage = "監視者の読み込みに失敗しました: \(error.localizedDescription)"
                }
            }
        }
    }

    private func submit() {
        guard let selectedControllerId else { return }
        isSaving = true
        errorMessage = nil
        Task {
            do {
                let trimmed = reason.trimmingCharacters(in: .whitespacesAndNewlines)
                _ = try await APIClient.shared.requestPause(
                    controllerUserId: selectedControllerId,
                    durationMinutes: durationMinutes,
                    reason: trimmed.isEmpty ? nil : trimmed
                )
                dismiss()
            } catch {
                errorMessage = OwnerPauseSection.serverMessage(from: error)
            }
            isSaving = false
        }
    }
}

// MARK: - ControllerPauseRequestsSection

/// 「監視する」タブの停止申請欄（監視者）。
/// 対応待ち・パスワード発行済み・停止中の申請だけを出す。
/// 申請が0件の時は何も描画しないので、読み込みは親の画面で行って渡す。
struct ControllerPauseRequestsSection: View {
    let requests: [LocationPauseRequest]
    let reload: () async -> Void

    @State private var workingId: String? = nil
    @State private var errorMessage: String? = nil

    private var visibleRequests: [LocationPauseRequest] {
        requests.filter { $0.isOpen || $0.isActive }
    }

    var body: some View {
        Group {
            if !visibleRequests.isEmpty || errorMessage != nil {
                Section {
                    ForEach(visibleRequests) { request in
                        row(for: request)
                            .disabled(workingId == request.id)
                    }
                    if let errorMessage {
                        Text(errorMessage)
                            .font(.caption)
                            .foregroundStyle(.red)
                    }
                } header: {
                    Text("場所でZapの停止申請")
                } footer: {
                    Text("パスワードを発行したら、本人に直接伝えてください。本人が入力した時から申請の時間だけ停止します。")
                }
            }
        }
    }

    @ViewBuilder
    private func row(for request: LocationPauseRequest) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(request.ownerName)
                    .font(.body.bold())
                Spacer()
                Text("停止 \(request.durationLabel)")
                    .font(.subheadline.bold())
                    .foregroundStyle(.orange)
            }
            if let reason = request.reason, !reason.isEmpty {
                Text("理由：\(reason)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            switch request.status {
            case .pending:
                HStack {
                    Button("パスワードを発行") {
                        run(request.id) { _ = try await APIClient.shared.issuePauseCode(id: request.id) }
                    }
                    .buttonStyle(.borderedProminent)
                    Button("却下", role: .destructive) {
                        run(request.id) { try await APIClient.shared.denyPauseRequest(id: request.id) }
                    }
                    .buttonStyle(.bordered)
                }
            case .issued:
                if let code = request.code {
                    Text(code)
                        .font(.system(size: 34, weight: .bold, design: .monospaced))
                        .kerning(6)
                        .textSelection(.enabled)
                }
                if let expiresAt = request.codeExpiresAt {
                    Text("本人の入力待ち（\(expiresAt.formatted(date: .omitted, time: .shortened)) まで有効）")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Button("取り消す（却下）", role: .destructive) {
                    run(request.id) { try await APIClient.shared.denyPauseRequest(id: request.id) }
                }
                .buttonStyle(.bordered)
            case .used:
                if let endsAt = request.endsAt {
                    Label("\(endsAt.formatted(date: .abbreviated, time: .shortened)) まで停止中", systemImage: "pause.circle.fill")
                        .font(.caption)
                        .foregroundStyle(.orange)
                }
            default:
                EmptyView()
            }
        }
        .padding(.vertical, 4)
    }

    private func run(_ id: String, _ action: @escaping () async throws -> Void) {
        workingId = id
        errorMessage = nil
        Task {
            do {
                try await action()
            } catch {
                errorMessage = OwnerPauseSection.serverMessage(from: error)
            }
            await reload()
            workingId = nil
        }
    }
}
