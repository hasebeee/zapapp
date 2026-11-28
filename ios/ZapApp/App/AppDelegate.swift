import UIKit
import UserNotifications
import FirebaseMessaging

extension Notification.Name {
    static let pushNotificationReceived = Notification.Name("pushNotificationReceived")
}

final class AppDelegate: NSObject, UIApplicationDelegate {

    // MARK: - Launch

    func application(
        _ application: UIApplication,
        didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil
    ) -> Bool {
        // 通知デリゲート設定（タップ検知用）
        UNUserNotificationCenter.current().delegate = self

        // ジオフェンスの出入りでバックグラウンド起動された時にイベントを受け取れるよう、起動直後に生成する
        _ = LocationMonitor.shared

        // 通知権限リクエスト
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound, .badge]) { granted, error in
            if let error {
                print("[AppDelegate] Notification permission error: \(error)")
                return
            }
            guard granted else {
                print("[AppDelegate] Notification permission denied")
                return
            }
            DispatchQueue.main.async {
                application.registerForRemoteNotifications()
            }
        }
        return true
    }

    // MARK: - APNs トークン取得 → バックエンドに登録

    static var storedAPNsToken: String? = nil
    static var storedAPNsEnvironment: String = "production"

    func application(
        _ application: UIApplication,
        didRegisterForRemoteNotificationsWithDeviceToken deviceToken: Data
    ) {
        let apnsToken = deviceToken.map { String(format: "%02x", $0) }.joined()
        let environment = Self.apnsEnvironment
        Self.storedAPNsToken = apnsToken
        Self.storedAPNsEnvironment = environment
        print("[AppDelegate] APNs token: \(apnsToken.prefix(16))... environment: \(environment)")
        Task {
            try? await APIClient.shared.registerDevice(apnsToken: apnsToken, environment: environment)
        }
    }

    func application(
        _ application: UIApplication,
        didFailToRegisterForRemoteNotificationsWithError error: Error
    ) {
        print("[AppDelegate] Failed to register for remote notifications: \(error)")
    }

    // MARK: - バックグラウンドでのプッシュ受信（content-available）

    func application(
        _ application: UIApplication,
        didReceiveRemoteNotification userInfo: [AnyHashable: Any],
        fetchCompletionHandler completionHandler: @escaping (UIBackgroundFetchResult) -> Void
    ) {
        guard let ruleId = Self.locationCheckRuleId(from: userInfo) else {
            completionHandler(.noData)
            return
        }
        Task {
            await LocationMonitor.shared.confirmPresence(ruleId: ruleId, userInfo: userInfo)
            completionHandler(.newData)
        }
    }

    /// 「場所でZap」の滞在確認プッシュなら対象のルールIDを返す
    static func locationCheckRuleId(from userInfo: [AnyHashable: Any]) -> String? {
        guard userInfo["type"] as? String == "location_check" else { return nil }
        return userInfo["ruleId"] as? String
    }

    // MARK: - APNs Environment Detection

    /// embedded.mobileprovision の aps-environment を読んで sandbox/production を判定する
    private static var apnsEnvironment: String {
        guard let url = Bundle.main.url(forResource: "embedded", withExtension: "mobileprovision"),
              let data = try? Data(contentsOf: url),
              let content = String(data: data, encoding: .isoLatin1) else {
            #if DEBUG
            return "sandbox"
            #else
            return "production"
            #endif
        }
        if let keyRange = content.range(of: "aps-environment</key>") {
            let tail = content[keyRange.upperBound...]
            if let valueStart = tail.range(of: "<string>"),
               let valueEnd = tail.range(of: "</string>"),
               valueStart.upperBound < valueEnd.lowerBound {
                let value = String(tail[valueStart.upperBound..<valueEnd.lowerBound])
                return value == "development" ? "sandbox" : "production"
            }
        }
        return "production"
    }
}

// MARK: - UNUserNotificationCenterDelegate

extension AppDelegate: UNUserNotificationCenterDelegate {

    /// 通知バナーをタップしてアプリが起動・フォアグラウンドになった時
    func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse,
        withCompletionHandler completionHandler: @escaping () -> Void
    ) {
        let userInfo = response.notification.request.content.userInfo
        print("[AppDelegate] Notification tapped: \(userInfo)")
        // バックグラウンドで起こされずに確認できなかった場合に備え、タップ時にも確認する
        // （既に確認済みならサーバー側で無視される）
        if let ruleId = Self.locationCheckRuleId(from: userInfo) {
            Task { await LocationMonitor.shared.confirmPresence(ruleId: ruleId, userInfo: userInfo) }
        }
        NotificationCenter.default.post(name: .pushNotificationReceived, object: nil, userInfo: userInfo)
        completionHandler()
    }

    /// フォアグラウンド中に通知が届いた時もバナー表示する
    func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification,
        withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void
    ) {
        let userInfo = notification.request.content.userInfo
        NotificationCenter.default.post(name: .pushNotificationReceived, object: nil, userInfo: userInfo)
        completionHandler([.banner, .sound, .badge])
    }
}
