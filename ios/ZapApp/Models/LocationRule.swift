import Foundation
import CoreLocation

// MARK: - LocationRule

/// 指定の場所に一定時間滞在したら自動で Zap する設定
///
/// - `place`: 地図で登録した場所。iOS のジオフェンスで出入りを検知する
/// - `convenienceStore`: 立ち止まった場所がコンビニなら自動で対象にする（1ユーザー1件、座標は持たない）
struct LocationRule: Codable, Identifiable, Hashable {

    enum Kind: String, Codable {
        case place
        case convenienceStore = "convenience_store"
    }

    let id: String
    let ownerUserId: String
    let kind: Kind
    let title: String
    let latitude: Double?
    let longitude: Double?
    let radiusMeters: Int?
    let dwellMinutes: Int
    /// Zapの何分前に予告通知するか（0 = 通知しない）
    let notifyBeforeMinutes: Int
    let createdAt: Date

    enum CodingKeys: String, CodingKey {
        case id
        case ownerUserId         = "owner_user_id"
        case kind
        case title
        case latitude
        case longitude
        case radiusMeters        = "radius_meters"
        case dwellMinutes        = "dwell_minutes"
        case notifyBeforeMinutes = "notify_before_minutes"
        case createdAt           = "created_at"
    }

    /// iOS のジオフェンスとして登録する領域（identifier はルールID）。place 以外は nil
    var region: CLCircularRegion? {
        guard kind == .place, let latitude, let longitude, let radiusMeters else { return nil }
        let center = CLLocationCoordinate2D(latitude: latitude, longitude: longitude)
        let region = CLCircularRegion(center: center, radius: CLLocationDistance(radiusMeters), identifier: id)
        region.notifyOnEntry = true
        region.notifyOnExit = true
        return region
    }

    /// 一覧に出す設定内容
    var timingLabel: String {
        let notify = notifyBeforeMinutes > 0 ? "・\(notifyBeforeMinutes)分前に通知" : ""
        return "\(dwellMinutes)分滞在でZap\(notify)"
    }
}

// MARK: - LocationExclusion

/// 除外エリア（自宅など）。この範囲内のコンビニは自動検出の対象にしない
struct LocationExclusion: Codable, Identifiable, Hashable {
    let id: String
    let ownerUserId: String
    let title: String
    let latitude: Double
    let longitude: Double
    let radiusMeters: Int
    let createdAt: Date

    enum CodingKeys: String, CodingKey {
        case id
        case ownerUserId  = "owner_user_id"
        case title
        case latitude
        case longitude
        case radiusMeters = "radius_meters"
        case createdAt    = "created_at"
    }
}
