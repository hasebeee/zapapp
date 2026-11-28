import Foundation

// MARK: - LocationPauseRequest

/// 場所でZapの一時停止の申請。
/// 本人が監視者に申請 → 監視者がパスワードを発行 → 本人が入力すると、その時から申請した時間だけ停止する。
struct LocationPauseRequest: Codable, Identifiable, Hashable {

    enum Status: String, Codable {
        case pending, issued, used, denied, cancelled, expired
    }

    let id: String
    let ownerUserId: String
    let controllerUserId: String
    let durationMinutes: Int
    let reason: String?
    let status: Status
    /// 監視者向けのレスポンスにだけ入る
    let code: String?
    let codeExpiresAt: Date?
    let failedAttempts: Int
    let createdAt: Date
    let startsAt: Date?
    let endsAt: Date?
    /// 本人向け（/mine）では監視者、監視者向け（/incoming）では申請者が入る
    let controllerUser: RelationshipUser?
    let ownerUser: RelationshipUser?

    enum CodingKeys: String, CodingKey {
        case id
        case ownerUserId      = "owner_user_id"
        case controllerUserId = "controller_user_id"
        case durationMinutes  = "duration_minutes"
        case reason
        case status
        case code
        case codeExpiresAt    = "code_expires_at"
        case failedAttempts   = "failed_attempts"
        case createdAt        = "created_at"
        case startsAt         = "starts_at"
        case endsAt           = "ends_at"
        case controllerUser   = "controller_user"
        case ownerUser        = "owner_user"
    }

    /// 今まさに停止中か
    var isActive: Bool {
        guard status == .used, let endsAt else { return false }
        return endsAt > .now
    }

    /// 対応待ち（申請中・パスワード入力待ち）か
    var isOpen: Bool {
        status == .pending || status == .issued
    }

    var durationLabel: String {
        Self.durationLabel(minutes: durationMinutes)
    }

    var controllerName: String {
        controllerUser?.displayName ?? controllerUser?.email ?? "監視者"
    }

    var ownerName: String {
        ownerUser?.displayName ?? ownerUser?.email ?? "相手"
    }

    /// 90 -> "1時間30分"
    static func durationLabel(minutes: Int) -> String {
        let days = minutes / 1440
        let hours = (minutes % 1440) / 60
        let mins = minutes % 60
        var parts: [String] = []
        if days > 0 { parts.append("\(days)日") }
        if hours > 0 { parts.append("\(hours)時間") }
        if mins > 0 { parts.append("\(mins)分") }
        return parts.isEmpty ? "0分" : parts.joined()
    }

    /// 選べる停止時間（分）
    static let durationOptions = [30, 60, 120, 180, 360, 720, 1440, 2880, 4320, 10080]
}
