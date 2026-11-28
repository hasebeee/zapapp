import SwiftUI
import MapKit

// MARK: - LocationPickerMap

/// 地図を動かして中央のピンで地点を選ぶ部品。選んだ地点を中心に半径の円を描く。
struct LocationPickerMap: View {
    @Binding var center: CLLocationCoordinate2D
    let radiusMeters: Int

    @State private var cameraPosition: MapCameraPosition

    /// 現在地がまだ取れていない時に表示する場所（愛知県刈谷市・刈谷駅）
    private static let defaultCoordinate = CLLocationCoordinate2D(latitude: 34.989722, longitude: 137.004167)

    /// 地図の最初の中心（直近の現在地、なければ刈谷駅）
    static var initialCoordinate: CLLocationCoordinate2D {
        LocationMonitor.shared.lastKnownLocation?.coordinate ?? defaultCoordinate
    }

    init(center: Binding<CLLocationCoordinate2D>, radiusMeters: Int) {
        _center = center
        self.radiusMeters = radiusMeters
        // 初期位置は必ず具体的な座標にする。
        // .automatic（地図上の要素がすべて収まるよう自動で合わせる）にすると、
        // 地図の中心に合わせて動く円と自動調整が互いを動かし合って無限ループになり、画面が固まる
        let region = MKCoordinateRegion(center: center.wrappedValue, latitudinalMeters: 1000, longitudinalMeters: 1000)
        _cameraPosition = State(initialValue: .region(region))
    }

    var body: some View {
        ZStack {
            Map(position: $cameraPosition) {
                UserAnnotation()
                MapCircle(center: center, radius: CLLocationDistance(radiusMeters))
                    .foregroundStyle(.yellow.opacity(0.25))
                    .stroke(.orange, lineWidth: 2)
            }
            .mapControls {
                MapUserLocationButton()
            }
            // 地図の操作が終わった時だけ中心を更新する（操作中に毎フレーム再描画しない）
            .onMapCameraChange(frequency: .onEnd) { context in
                center = context.region.center
            }

            // 中央のピン（地図を動かして位置を合わせる）
            Image(systemName: "mappin")
                .font(.title)
                .foregroundStyle(.red)
                .offset(y: -12)
                .allowsHitTesting(false)
        }
    }
}

// MARK: - ZapTimingSection

/// 滞在時間と「Zapの何分前に通知するか」の入力欄
struct ZapTimingSection: View {
    @Binding var dwellMinutes: Int
    @Binding var notifyBeforeMinutes: Int

    var body: some View {
        Section {
            Stepper("滞在時間：\(dwellMinutes)分", value: $dwellMinutes, in: 1...720, step: dwellMinutes < 10 ? 1 : 5)
            Stepper(value: $notifyBeforeMinutes, in: 0...max(dwellMinutes - 1, 0), step: notifyBeforeMinutes < 10 ? 1 : 5) {
                Text(notifyBeforeMinutes == 0 ? "Zap前の通知：なし" : "Zap前の通知：\(notifyBeforeMinutes)分前")
            }
        } header: {
            Text("Zapのタイミング")
        } footer: {
            Text("Zap前の通知を設定すると、Zapされる前に「あと〇分でZapされます」と通知します。")
        }
        // 通知は滞在時間より前でないといけないので、滞在時間を短くした時に合わせる
        .onChange(of: dwellMinutes) { _, newValue in
            if notifyBeforeMinutes >= newValue {
                notifyBeforeMinutes = max(newValue - 1, 0)
            }
        }
    }
}
