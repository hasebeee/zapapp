import Foundation
import CoreLocation
import MapKit
import UIKit

// MARK: - LocationMonitor

/// 「場所でZap」の位置検知を管理するシングルトン。
///
/// - 地図で登録した場所（place）: iOS のジオフェンスで出入りを検知し、サーバーへ送る。
/// - コンビニ自動検出（convenienceStore）: iOS の Visit 検知（ユーザーがどこかに立ち止まった・
///   そこを離れた）を使い、立ち止まった場所がコンビニならその店への滞在としてサーバーへ送る。
///   パチンコ店の近くのコンビニは対象外。
///
/// どちらも、アプリが終了していても OS がバックグラウンドで起動してイベントを届けてくれる。
/// 滞在時間のカウントとZapの判定はサーバー側で行う。滞在時間に達すると
/// サーバーから `location_check` のプッシュが届くので、その時点の現在地を確認して返す。
///
/// 起動直後に OS から届くイベントを取りこぼさないよう、
/// AppDelegate の didFinishLaunching で `shared` を生成しておくこと。
final class LocationMonitor: NSObject {

    static let shared = LocationMonitor()

    // MARK: - Convenience store detection settings

    /// 自動検出の対象にするお店の種類
    private struct StoreTarget {
        /// Apple Maps で検索する言葉
        let queries: [String]
        /// 店名にこの文字が入っているものだけを対象にする（nil なら絞り込まない）
        let nameKeyword: String?
        /// パチンコ店の近くなら対象外にするか
        let excludeNearPachinko: Bool
    }

    private static let storeTargets = [
        StoreTarget(queries: ["コンビニ"], nameKeyword: nil, excludeNearPachinko: true),
        // 「快活CLUB」で検索すると他の漫画喫茶も出ることがあるので、店名で絞り込む
        StoreTarget(queries: ["快活CLUB"], nameKeyword: "快活", excludeNearPachinko: false),
    ]

    /// 立ち止まった位置から、この距離以内のお店を「その店にいる」とみなす
    private static let storeMatchMeters: CLLocationDistance = 60
    /// パチンコ店からこの距離以内のコンビニは対象外にする
    private static let pachinkoExclusionMeters: CLLocationDistance = 150
    private static let pachinkoQueries = ["パチンコ", "パチスロ"]

    /// コンビニ自動検出のルールID。Visit でバックグラウンド起動された直後は
    /// サーバーからの同期が終わっていないので、端末にも保存しておく
    private static let convenienceRuleIdKey = "LocationMonitor.convenienceRuleId"

    private let manager = CLLocationManager()

    /// requestLocation の結果待ち
    private var locationContinuations: [CheckedContinuation<CLLocation?, Never>] = []

    private var convenienceRuleId: String? {
        get { UserDefaults.standard.string(forKey: Self.convenienceRuleIdKey) }
        set { UserDefaults.standard.set(newValue, forKey: Self.convenienceRuleIdKey) }
    }

    private override init() {
        super.init()
        manager.delegate = self
        manager.desiredAccuracy = kCLLocationAccuracyHundredMeters
    }

    // MARK: - Authorization

    var authorizationStatus: CLAuthorizationStatus {
        manager.authorizationStatus
    }

    /// OS がキャッシュしている直近の現在地（取得済みでなければ nil）
    var lastKnownLocation: CLLocation? {
        manager.location
    }

    /// 「常に許可」をリクエストする（アプリを閉じていても出入りを検知するため）
    func requestAlwaysAuthorization() {
        manager.requestAlwaysAuthorization()
    }

    // MARK: - Sync

    /// サーバーのルール一覧を取得し、位置検知の登録内容を揃える
    func syncFromServer() async {
        do {
            let rules = try await APIClient.shared.getLocationRules()
            sync(rules: rules)
        } catch {
            print("[LocationMonitor] Failed to fetch location rules: \(error)")
        }
    }

    /// ルール一覧に合わせてジオフェンスと Visit 検知を登録・解除する
    func sync(rules: [LocationRule]) {
        let regions = rules.compactMap(\.region)
        let regionIds = Set(regions.map(\.identifier))

        for region in manager.monitoredRegions where !regionIds.contains(region.identifier) {
            manager.stopMonitoring(for: region)
        }

        for region in regions {
            manager.startMonitoring(for: region)
            // 登録時に既に中にいる場合は入場イベントが来ないため、現在の状態を問い合わせる
            manager.requestState(for: region)
        }

        if let convenienceRule = rules.first(where: { $0.kind == .convenienceStore }) {
            convenienceRuleId = convenienceRule.id
            manager.startMonitoringVisits()
        } else {
            convenienceRuleId = nil
            manager.stopMonitoringVisits()
        }
        print("[LocationMonitor] Monitoring \(regions.count) region(s), convenience=\(convenienceRuleId != nil)")
    }

    /// ログアウト時などにすべての位置検知を解除する
    func stopAll() {
        for region in manager.monitoredRegions {
            manager.stopMonitoring(for: region)
        }
        manager.stopMonitoringVisits()
        convenienceRuleId = nil
    }

    // MARK: - Stay Confirmation

    /// サーバーからの滞在確認（location_check プッシュ）に応答する。
    /// 現在地を取得して、まだ範囲内にいるかをサーバーへ返す。
    /// 位置が取れない・精度が悪い時は「離れた」扱いで返す（誤Zapを防ぐため）。
    ///
    /// コンビニ自動検出ではジオフェンスがないので、プッシュに含まれる店舗の位置と判定距離を使う。
    func confirmPresence(ruleId: String, userInfo: [AnyHashable: Any]) async {
        let center: CLLocation
        let radius: CLLocationDistance

        if let lat = Self.double(userInfo["placeLatitude"]),
           let lng = Self.double(userInfo["placeLongitude"]),
           let r = Self.double(userInfo["placeRadius"]) {
            center = CLLocation(latitude: lat, longitude: lng)
            radius = r
        } else if let region = manager.monitoredRegions.first(where: { $0.identifier == ruleId }) as? CLCircularRegion {
            center = CLLocation(latitude: region.center.latitude, longitude: region.center.longitude)
            radius = region.radius
        } else {
            print("[LocationMonitor] No place to confirm for rule=\(ruleId)")
            try? await APIClient.shared.confirmLocation(ruleId: ruleId, inside: false)
            return
        }

        let inside: Bool
        if let location = await currentLocation(), location.horizontalAccuracy >= 0, location.horizontalAccuracy <= 200 {
            inside = location.distance(from: center) <= radius
        } else {
            inside = false
        }

        print("[LocationMonitor] Confirm rule=\(ruleId) inside=\(inside)")
        do {
            try await APIClient.shared.confirmLocation(ruleId: ruleId, inside: inside)
        } catch {
            print("[LocationMonitor] Failed to confirm location: \(error)")
        }
    }

    /// プッシュの値は文字列で届く
    private static func double(_ value: Any?) -> Double? {
        if let string = value as? String { return Double(string) }
        return value as? Double
    }

    /// 現在地を1回だけ取得する（失敗時は nil）
    private func currentLocation() async -> CLLocation? {
        await withCheckedContinuation { continuation in
            DispatchQueue.main.async {
                self.locationContinuations.append(continuation)
                if self.locationContinuations.count == 1 {
                    self.manager.requestLocation()
                }
            }
        }
    }

    private func resolveLocation(_ location: CLLocation?) {
        let continuations = locationContinuations
        locationContinuations.removeAll()
        continuations.forEach { $0.resume(returning: location) }
    }

    // MARK: - Enter / Exit (place)

    /// 出入りをサーバーへ送る。バックグラウンドで起こされた時も送信を終えられるよう
    /// バックグラウンドタスクとして実行する
    private func report(ruleId: String, inside: Bool) {
        let taskId = UIApplication.shared.beginBackgroundTask(withName: "LocationReport")
        Task {
            do {
                if inside {
                    try await APIClient.shared.enterLocation(ruleId: ruleId)
                } else {
                    try await APIClient.shared.exitLocation(ruleId: ruleId)
                }
                print("[LocationMonitor] Reported \(inside ? "enter" : "exit") rule=\(ruleId)")
            } catch {
                print("[LocationMonitor] Failed to report \(inside ? "enter" : "exit"): \(error)")
            }
            UIApplication.shared.endBackgroundTask(taskId)
        }
    }

    // MARK: - Convenience store detection

    /// 立ち止まった場所がコンビニなら、その店への滞在としてサーバーへ送る
    private func handleArrival(_ visit: CLVisit, ruleId: String) {
        let taskId = UIApplication.shared.beginBackgroundTask(withName: "ConvenienceStoreArrival")
        Task {
            defer { UIApplication.shared.endBackgroundTask(taskId) }

            // Visit の座標は粗いことがあるので、精度の良い現在地が取れればそちらを使う
            var position = CLLocation(latitude: visit.coordinate.latitude, longitude: visit.coordinate.longitude)
            if let current = await currentLocation(), current.horizontalAccuracy >= 0, current.horizontalAccuracy <= 100 {
                position = current
            }

            guard let found = await nearestStore(around: position) else {
                print("[LocationMonitor] Arrival is not at a target store")
                return
            }
            let (store, target) = found
            if target.excludeNearPachinko, await isNearPachinko(store) {
                print("[LocationMonitor] \(store.name ?? "store") is near a pachinko parlor, skipped")
                return
            }

            let coordinate = store.placemark.coordinate
            do {
                try await APIClient.shared.enterConvenienceStore(
                    ruleId: ruleId,
                    placeName: store.name ?? target.queries[0],
                    latitude: coordinate.latitude,
                    longitude: coordinate.longitude,
                    arrivedAt: visit.arrivalDate
                )
                print("[LocationMonitor] Reported arrival at \(store.name ?? "store")")
            } catch {
                print("[LocationMonitor] Failed to report convenience store arrival: \(error)")
            }
        }
    }

    /// 指定位置から storeMatchMeters 以内で一番近い対象のお店（コンビニ・快活CLUB）
    private func nearestStore(around position: CLLocation) async -> (MKMapItem, StoreTarget)? {
        var candidates: [(item: MKMapItem, target: StoreTarget, distance: CLLocationDistance)] = []
        for target in Self.storeTargets {
            let items = await search(queries: target.queries, around: position.coordinate, spanMeters: 400)
            for item in items {
                if let keyword = target.nameKeyword, !(item.name ?? "").contains(keyword) { continue }
                let distance = position.distance(from: Self.location(of: item))
                if distance <= Self.storeMatchMeters {
                    candidates.append((item, target, distance))
                }
            }
        }
        guard let nearest = candidates.min(by: { $0.distance < $1.distance }) else { return nil }
        return (nearest.item, nearest.target)
    }

    /// コンビニから pachinkoExclusionMeters 以内にパチンコ店があるか
    private func isNearPachinko(_ store: MKMapItem) async -> Bool {
        let storeLocation = Self.location(of: store)
        let items = await search(
            queries: Self.pachinkoQueries,
            around: storeLocation.coordinate,
            spanMeters: Self.pachinkoExclusionMeters * 3
        )
        return items.contains { storeLocation.distance(from: Self.location(of: $0)) <= Self.pachinkoExclusionMeters }
    }

    /// Apple Maps の地点検索。失敗したクエリは結果なしとして扱う
    private func search(queries: [String], around center: CLLocationCoordinate2D, spanMeters: CLLocationDistance) async -> [MKMapItem] {
        var results: [MKMapItem] = []
        for query in queries {
            let request = MKLocalSearch.Request()
            request.naturalLanguageQuery = query
            request.resultTypes = .pointOfInterest
            request.region = MKCoordinateRegion(center: center, latitudinalMeters: spanMeters, longitudinalMeters: spanMeters)
            do {
                let response = try await MKLocalSearch(request: request).start()
                results.append(contentsOf: response.mapItems)
            } catch {
                print("[LocationMonitor] Search \"\(query)\" failed: \(error)")
            }
        }
        return results
    }

    private static func location(of item: MKMapItem) -> CLLocation {
        let coordinate = item.placemark.coordinate
        return CLLocation(latitude: coordinate.latitude, longitude: coordinate.longitude)
    }
}

// MARK: - CLLocationManagerDelegate

extension LocationMonitor: CLLocationManagerDelegate {

    /// 境界をまたいだ時と requestState の結果の両方で呼ばれる。
    /// サーバー側で重複を吸収するので、ここでは状態をそのまま送る
    func locationManager(_ manager: CLLocationManager, didDetermineState state: CLRegionState, for region: CLRegion) {
        switch state {
        case .inside:
            report(ruleId: region.identifier, inside: true)
        case .outside:
            report(ruleId: region.identifier, inside: false)
        case .unknown:
            break
        @unknown default:
            break
        }
    }

    /// どこかに立ち止まった（departureDate が未来）か、そこを離れた
    func locationManager(_ manager: CLLocationManager, didVisit visit: CLVisit) {
        guard let ruleId = convenienceRuleId else { return }

        if visit.departureDate == .distantFuture {
            handleArrival(visit, ruleId: ruleId)
        } else {
            // 立ち止まっていた場所を離れた。コンビニでなかった場合はサーバー側で何もしない
            report(ruleId: ruleId, inside: false)
        }
    }

    func locationManager(_ manager: CLLocationManager, monitoringDidFailFor region: CLRegion?, withError error: Error) {
        print("[LocationMonitor] Monitoring failed for \(region?.identifier ?? "nil"): \(error)")
    }

    func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        resolveLocation(locations.last)
    }

    func locationManager(_ manager: CLLocationManager, didFailWithError error: Error) {
        print("[LocationMonitor] Location error: \(error)")
        resolveLocation(nil)
    }

    func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        print("[LocationMonitor] Authorization changed: \(manager.authorizationStatus.rawValue)")
    }
}
