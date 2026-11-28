import Foundation
import FirebaseAuth

// MARK: - APIClient

/// バックエンドとの通信を担うシングルトン。
/// Firebase Auth の ID Token を Bearer トークンとして全リクエストに付与する。
final class APIClient {

    // MARK: - Constants

    /// バックエンドのベース URL（後で変更可能な定数）
    static let baseURLString = "https://zapapp-iszt.onrender.com"

    static let shared = APIClient()

    // MARK: - Private

    private let session: URLSession
    private let decoder: JSONDecoder
    private let encoder: JSONEncoder

    private init() {
        self.session = URLSession.shared

        let dec = JSONDecoder()
        dec.dateDecodingStrategy = .custom { decoder in
            let container = try decoder.singleValueContainer()
            let str = try container.decode(String.self)
            // ISO8601 with fractional seconds
            let isoFull = ISO8601DateFormatter()
            isoFull.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            if let date = isoFull.date(from: str) { return date }
            // ISO8601 without fractional seconds
            let isoBasic = ISO8601DateFormatter()
            isoBasic.formatOptions = [.withInternetDateTime]
            if let date = isoBasic.date(from: str) { return date }
            throw DecodingError.dataCorruptedError(in: container,
                debugDescription: "Cannot decode date: \(str)")
        }
        self.decoder = dec

        let enc = JSONEncoder()
        enc.dateEncodingStrategy = .iso8601
        self.encoder = enc
    }

    // MARK: - Internal Helpers

    private func baseURL() throws -> URL {
        guard let url = URL(string: Self.baseURLString) else {
            throw AppError.invalidResponse
        }
        return url
    }

    /// ID Token を取得して Bearer ヘッダー付き URLRequest を構築
    private func authorizedRequest(path: String,
                                   method: String = "GET",
                                   queryItems: [URLQueryItem]? = nil) async throws -> URLRequest {
        guard let user = Auth.auth().currentUser else {
            throw AppError.notAuthenticated
        }
        let token = try await user.getIDToken()

        var components = URLComponents(url: try baseURL().appendingPathComponent(path),
                                       resolvingAgainstBaseURL: false)!
        components.queryItems = queryItems

        var request = URLRequest(url: components.url!)
        request.httpMethod = method
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        return request
    }

    /// リクエストを実行してデコード
    @discardableResult
    private func perform<T: Decodable>(_ request: URLRequest) async throws -> T {
        let (data, response) = try await session.data(for: request)
        try validateResponse(response, data: data)
        do {
            return try decoder.decode(T.self, from: data)
        } catch {
            throw AppError.decodingError(error.localizedDescription)
        }
    }

    /// ボディ付きリクエストを実行してデコード
    @discardableResult
    private func perform<Body: Encodable, T: Decodable>(_ request: URLRequest,
                                                         body: Body) async throws -> T {
        var req = request
        req.httpBody = try encoder.encode(body)
        return try await perform(req)
    }

    /// レスポンスステータスコード検証
    private func validateResponse(_ response: URLResponse, data: Data) throws {
        guard let http = response as? HTTPURLResponse else {
            throw AppError.invalidResponse
        }
        guard (200..<300).contains(http.statusCode) else {
            let msg = String(data: data, encoding: .utf8) ?? "Unknown error"
            throw AppError.serverError("[\(http.statusCode)] \(msg)")
        }
    }

    /// 戻り値が不要なリクエスト（204 No Content など）
    private func performVoid(_ request: URLRequest) async throws {
        let (data, response) = try await session.data(for: request)
        try validateResponse(response, data: data)
    }

    private func performVoid<Body: Encodable>(_ request: URLRequest, body: Body) async throws {
        var req = request
        req.httpBody = try encoder.encode(body)
        try await performVoid(req)
    }

    // MARK: - Device APIs

    func registerDevice(apnsToken: String, environment: String) async throws {
        let req = try await authorizedRequest(path: "/devices", method: "POST")
        try await performVoid(req, body: ["push_token": apnsToken, "environment": environment])
    }

    // MARK: - Me APIs

    func getMyProfile() async throws -> AppUser {
        let req = try await authorizedRequest(path: "/me/profile")
        return try await perform(req)
    }

    func connectPavlok(email: String, password: String) async throws {
        let req = try await authorizedRequest(path: "/me/pavlok/token", method: "POST")
        try await performVoid(req, body: ["email": email, "password": password])
    }

    func deleteAccount() async throws {
        let req = try await authorizedRequest(path: "/me", method: "DELETE")
        try await performVoid(req)
    }

    func disconnectPavlok() async throws {
        let req = try await authorizedRequest(path: "/me/pavlok/token", method: "DELETE")
        try await performVoid(req)
    }

    // MARK: - Invite APIs

    func createInvite(inviteeEmail: String) async throws -> InviteResponse {
        let req = try await authorizedRequest(path: "/invites", method: "POST")
        return try await perform(req, body: ["invitee_email": inviteeEmail])
    }

    func getInvites(status: String? = nil) async throws -> [Invite] {
        var queryItems: [URLQueryItem]? = nil
        if let status {
            queryItems = [URLQueryItem(name: "status", value: status)]
        }
        let req = try await authorizedRequest(path: "/invites", queryItems: queryItems)
        return try await perform(req)
    }

    func acceptInvite(token: String) async throws -> RelationshipResponse {
        let req = try await authorizedRequest(path: "/invites/accept", method: "POST")
        return try await perform(req, body: ["token": token])
    }

    // MARK: - Relationship APIs

    func getRelationships() async throws -> [Relationship] {
        let req = try await authorizedRequest(path: "/relationships")
        return try await perform(req)
    }

    func deleteRelationship(relationshipId: String) async throws {
        let req = try await authorizedRequest(path: "/relationships/\(relationshipId)",
                                              method: "DELETE")
        try await performVoid(req)
    }

    // MARK: - Task APIs (Owner)

    func createTask(title: String, zapCriteria: String?, dueAt: Date, controllerUserId: String?, reminderMinutes: Int = 5) async throws -> AppTask {
        let req = try await authorizedRequest(path: "/tasks", method: "POST")
        let isoFormatter = ISO8601DateFormatter()
        isoFormatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let body = CreateTaskBody(
            title: title,
            zapCriteria: zapCriteria.flatMap { $0.isEmpty ? nil : $0 },
            dueAt: isoFormatter.string(from: dueAt),
            controllerUserId: controllerUserId,
            reminderMinutes: reminderMinutes
        )
        return try await perform(req, body: body)
    }

    private struct CreateTaskBody: Encodable {
        let title: String
        let zapCriteria: String?
        let dueAt: String
        let controllerUserId: String?
        let reminderMinutes: Int

        enum CodingKeys: String, CodingKey {
            case title
            case zapCriteria      = "zap_criteria"
            case dueAt            = "due_at"
            case controllerUserId = "controller_user_id"
            case reminderMinutes  = "reminder_minutes"
        }
    }

    func getTasks(status: [TaskStatus]? = nil) async throws -> [AppTask] {
        var queryItems: [URLQueryItem]? = nil
        if let statuses = status, !statuses.isEmpty {
            let joined = statuses.map { $0.rawValue }.joined(separator: ",")
            queryItems = [URLQueryItem(name: "status", value: joined)]
        }
        let req = try await authorizedRequest(path: "/tasks", queryItems: queryItems)
        return try await perform(req)
    }

    func getTask(taskId: String) async throws -> AppTask {
        let req = try await authorizedRequest(path: "/tasks/\(taskId)")
        return try await perform(req)
    }

    func selfCompleteTask(taskId: String) async throws -> AppTask {
        let req = try await authorizedRequest(path: "/tasks/\(taskId)/self_complete",
                                              method: "POST")
        return try await perform(req)
    }

    func updateTaskController(taskId: String, controllerUserId: String) async throws -> AppTask {
        let req = try await authorizedRequest(path: "/tasks/\(taskId)/controller",
                                              method: "PATCH")
        return try await perform(req, body: ["controller_user_id": controllerUserId])
    }

    // MARK: - Task APIs (Controller)

    func getOwnerTasks(ownerUserId: String, status: [TaskStatus]? = nil) async throws -> [AppTask] {
        var queryItems: [URLQueryItem]? = nil
        if let statuses = status, !statuses.isEmpty {
            let joined = statuses.map { $0.rawValue }.joined(separator: ",")
            queryItems = [URLQueryItem(name: "status", value: joined)]
        }
        let req = try await authorizedRequest(path: "/owners/\(ownerUserId)/tasks",
                                              queryItems: queryItems)
        return try await perform(req)
    }

    func deleteTask(taskId: String) async throws {
        let req = try await authorizedRequest(path: "/tasks/\(taskId)", method: "DELETE")
        try await performVoid(req)
    }

    func approveTask(taskId: String) async throws {
        let req = try await authorizedRequest(path: "/tasks/\(taskId)/approve", method: "POST")
        try await performVoid(req)
    }

    func sendZap(taskId: String) async throws -> ZapResponse {
        let req = try await authorizedRequest(path: "/tasks/\(taskId)/zap", method: "POST")
        return try await perform(req)
    }

    // MARK: - ZapRequest APIs

    func getLatestZapRequest(taskId: String) async throws -> ZapRequest {
        let req = try await authorizedRequest(path: "/tasks/\(taskId)/latest_zap_request")
        return try await perform(req)
    }

    func getMyZapRequests(status: String? = nil) async throws -> [ZapRequest] {
        var queryItems: [URLQueryItem]? = nil
        if let status {
            queryItems = [URLQueryItem(name: "status", value: status)]
        }
        let req = try await authorizedRequest(path: "/me/zap_requests", queryItems: queryItems)
        return try await perform(req)
    }

    // MARK: - Gift APIs

    func sendGift(controllerUserId: String, message: String) async throws -> Gift {
        let req = try await authorizedRequest(path: "/gifts", method: "POST")
        return try await perform(req, body: ["controller_user_id": controllerUserId, "message": message])
    }

    func getSentGifts() async throws -> [Gift] {
        let req = try await authorizedRequest(path: "/gifts/sent")
        return try await perform(req)
    }

    func getReceivedGifts() async throws -> [Gift] {
        let req = try await authorizedRequest(path: "/gifts/received")
        return try await perform(req)
    }

    func useGift(giftId: String, title: String, dueAt: Date) async throws -> GiftUseResponse {
        let req = try await authorizedRequest(path: "/gifts/\(giftId)/use", method: "POST")
        let isoFormatter = ISO8601DateFormatter()
        isoFormatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let body: [String: String] = [
            "title": title,
            "due_at": isoFormatter.string(from: dueAt)
        ]
        return try await perform(req, body: body)
    }

    func ackZapRequest(id: String) async throws {
        let req = try await authorizedRequest(path: "/zap_requests/\(id)/ack", method: "POST")
        try await performVoid(req)
    }

    // MARK: - Pending Judgments (Controller, 全オーナー横断)

    func getPendingJudgments() async throws -> [PendingJudgmentTask] {
        let req = try await authorizedRequest(path: "/me/pending_judgments")
        return try await perform(req)
    }

    // MARK: - Package APIs

    struct PackageItemInput: Encodable {
        let title: String
        let zapCriteria: String?

        enum CodingKeys: String, CodingKey {
            case title
            case zapCriteria = "zap_criteria"
        }
    }

    func getPackages() async throws -> [Package] {
        let req = try await authorizedRequest(path: "/packages")
        return try await perform(req)
    }

    func getPackage(packageId: String) async throws -> Package {
        let req = try await authorizedRequest(path: "/packages/\(packageId)")
        return try await perform(req)
    }

    func createPackage(
        title: String,
        controllerUserId: String?,
        timeOfDay: String,
        reminderMinutes: Int,
        items: [PackageItemInput]
    ) async throws -> Package {
        let req = try await authorizedRequest(path: "/packages", method: "POST")
        let body = CreatePackageBody(
            title: title,
            controllerUserId: controllerUserId,
            timeOfDay: timeOfDay,
            reminderMinutes: reminderMinutes,
            items: items
        )
        return try await perform(req, body: body)
    }

    private struct CreatePackageBody: Encodable {
        let title: String
        let controllerUserId: String?
        let timeOfDay: String
        let reminderMinutes: Int
        let items: [PackageItemInput]

        enum CodingKeys: String, CodingKey {
            case title
            case controllerUserId = "controller_user_id"
            case timeOfDay        = "time_of_day"
            case reminderMinutes  = "reminder_minutes"
            case items
        }
    }

    /// title / items のみ更新（監視者・時刻・リマインダーは作成後は変更不可という前提）
    func updatePackage(
        packageId: String,
        title: String? = nil,
        items: [PackageItemInput]? = nil
    ) async throws -> Package {
        let req = try await authorizedRequest(path: "/packages/\(packageId)", method: "PATCH")
        var dict: [String: Any] = [:]
        if let title { dict["title"] = title }
        if let items {
            dict["items"] = items.map { ["title": $0.title as Any, "zap_criteria": ($0.zapCriteria as Any?) ?? NSNull()] }
        }
        let data = try JSONSerialization.data(withJSONObject: dict)
        var mutableReq = req
        mutableReq.httpBody = data
        return try await perform(mutableReq)
    }

    func deletePackage(packageId: String) async throws {
        let req = try await authorizedRequest(path: "/packages/\(packageId)", method: "DELETE")
        try await performVoid(req)
    }

    func usePackage(packageId: String, dueAt: Date) async throws -> [AppTask] {
        let req = try await authorizedRequest(path: "/packages/\(packageId)/use", method: "POST")
        let isoFormatter = ISO8601DateFormatter()
        isoFormatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return try await perform(req, body: ["due_at": isoFormatter.string(from: dueAt)])
    }

    // MARK: - Location Rule APIs

    func getLocationRules() async throws -> [LocationRule] {
        let req = try await authorizedRequest(path: "/location_rules")
        return try await perform(req)
    }

    /// 地図で選んだ場所を登録する
    func createLocationRule(
        title: String,
        latitude: Double,
        longitude: Double,
        radiusMeters: Int,
        dwellMinutes: Int,
        notifyBeforeMinutes: Int
    ) async throws -> LocationRule {
        let req = try await authorizedRequest(path: "/location_rules", method: "POST")
        let body = CreateLocationRuleBody(
            kind: LocationRule.Kind.place.rawValue,
            title: title,
            latitude: latitude,
            longitude: longitude,
            radiusMeters: radiusMeters,
            dwellMinutes: dwellMinutes,
            notifyBeforeMinutes: notifyBeforeMinutes
        )
        return try await perform(req, body: body)
    }

    /// コンビニ自動検出を有効にする
    func createConvenienceStoreRule(dwellMinutes: Int, notifyBeforeMinutes: Int) async throws -> LocationRule {
        let req = try await authorizedRequest(path: "/location_rules", method: "POST")
        let body = CreateLocationRuleBody(
            kind: LocationRule.Kind.convenienceStore.rawValue,
            title: nil,
            latitude: nil,
            longitude: nil,
            radiusMeters: nil,
            dwellMinutes: dwellMinutes,
            notifyBeforeMinutes: notifyBeforeMinutes
        )
        return try await perform(req, body: body)
    }

    private struct CreateLocationRuleBody: Encodable {
        let kind: String
        let title: String?
        let latitude: Double?
        let longitude: Double?
        let radiusMeters: Int?
        let dwellMinutes: Int
        let notifyBeforeMinutes: Int

        enum CodingKeys: String, CodingKey {
            case kind
            case title
            case latitude
            case longitude
            case radiusMeters        = "radius_meters"
            case dwellMinutes        = "dwell_minutes"
            case notifyBeforeMinutes = "notify_before_minutes"
        }
    }

    /// 滞在時間・予告通知の変更
    func updateLocationRule(ruleId: String, dwellMinutes: Int, notifyBeforeMinutes: Int) async throws -> LocationRule {
        let req = try await authorizedRequest(path: "/location_rules/\(ruleId)", method: "PATCH")
        return try await perform(req, body: [
            "dwell_minutes": dwellMinutes,
            "notify_before_minutes": notifyBeforeMinutes,
        ])
    }

    func deleteLocationRule(ruleId: String) async throws {
        let req = try await authorizedRequest(path: "/location_rules/\(ruleId)", method: "DELETE")
        try await performVoid(req)
    }

    /// ジオフェンスに入った
    func enterLocation(ruleId: String) async throws {
        let req = try await authorizedRequest(path: "/location_rules/\(ruleId)/enter", method: "POST")
        try await performVoid(req)
    }

    /// 立ち止まった場所がコンビニだった（座標は店舗の位置、到着時刻は iOS が記録した時刻）
    func enterConvenienceStore(ruleId: String, placeName: String, latitude: Double, longitude: Double, arrivedAt: Date) async throws {
        let req = try await authorizedRequest(path: "/location_rules/\(ruleId)/enter", method: "POST")
        try await performVoid(req, body: EnterConvenienceStoreBody(
            placeName: placeName,
            latitude: latitude,
            longitude: longitude,
            arrivedAt: arrivedAt
        ))
    }

    private struct EnterConvenienceStoreBody: Encodable {
        let placeName: String
        let latitude: Double
        let longitude: Double
        let arrivedAt: Date

        enum CodingKeys: String, CodingKey {
            case placeName = "place_name"
            case latitude
            case longitude
            case arrivedAt = "arrived_at"
        }
    }

    /// 場所から出た
    func exitLocation(ruleId: String) async throws {
        let req = try await authorizedRequest(path: "/location_rules/\(ruleId)/exit", method: "POST")
        try await performVoid(req)
    }

    /// サーバーからの滞在確認に、今その場所にいるかを返す
    func confirmLocation(ruleId: String, inside: Bool) async throws {
        let req = try await authorizedRequest(path: "/location_rules/\(ruleId)/confirm", method: "POST")
        try await performVoid(req, body: ["inside": inside])
    }

    // MARK: - Location Exclusion APIs

    func getLocationExclusions() async throws -> [LocationExclusion] {
        let req = try await authorizedRequest(path: "/location_exclusions")
        return try await perform(req)
    }

    func createLocationExclusion(title: String, latitude: Double, longitude: Double, radiusMeters: Int) async throws -> LocationExclusion {
        let req = try await authorizedRequest(path: "/location_exclusions", method: "POST")
        return try await perform(req, body: CreateLocationExclusionBody(
            title: title,
            latitude: latitude,
            longitude: longitude,
            radiusMeters: radiusMeters
        ))
    }

    private struct CreateLocationExclusionBody: Encodable {
        let title: String
        let latitude: Double
        let longitude: Double
        let radiusMeters: Int

        enum CodingKeys: String, CodingKey {
            case title
            case latitude
            case longitude
            case radiusMeters = "radius_meters"
        }
    }

    func deleteLocationExclusion(exclusionId: String) async throws {
        let req = try await authorizedRequest(path: "/location_exclusions/\(exclusionId)", method: "DELETE")
        try await performVoid(req)
    }

    // MARK: - Location Pause APIs

    /// 自分が出した停止申請（パスワードは含まれない）
    func getMyPauseRequests() async throws -> [LocationPauseRequest] {
        let req = try await authorizedRequest(path: "/location_pauses/mine")
        return try await perform(req)
    }

    /// 自分宛ての停止申請（監視者。発行済みならパスワード付き）
    func getIncomingPauseRequests() async throws -> [LocationPauseRequest] {
        let req = try await authorizedRequest(path: "/location_pauses/incoming")
        return try await perform(req)
    }

    func requestPause(controllerUserId: String, durationMinutes: Int, reason: String?) async throws -> LocationPauseRequest {
        let req = try await authorizedRequest(path: "/location_pauses", method: "POST")
        return try await perform(req, body: RequestPauseBody(
            controllerUserId: controllerUserId,
            durationMinutes: durationMinutes,
            reason: reason
        ))
    }

    private struct RequestPauseBody: Encodable {
        let controllerUserId: String
        let durationMinutes: Int
        let reason: String?

        enum CodingKeys: String, CodingKey {
            case controllerUserId = "controller_user_id"
            case durationMinutes  = "duration_minutes"
            case reason
        }
    }

    func cancelPauseRequest(id: String) async throws {
        let req = try await authorizedRequest(path: "/location_pauses/\(id)/cancel", method: "POST")
        try await performVoid(req)
    }

    func issuePauseCode(id: String) async throws -> LocationPauseRequest {
        let req = try await authorizedRequest(path: "/location_pauses/\(id)/issue", method: "POST")
        return try await perform(req)
    }

    func denyPauseRequest(id: String) async throws {
        let req = try await authorizedRequest(path: "/location_pauses/\(id)/deny", method: "POST")
        try await performVoid(req)
    }

    /// 監視者から聞いたパスワードを入力して停止を始める
    func redeemPauseCode(id: String, code: String) async throws -> LocationPauseRequest {
        let req = try await authorizedRequest(path: "/location_pauses/\(id)/redeem", method: "POST")
        return try await perform(req, body: ["code": code])
    }

    /// 停止を早めに終える
    func endPause(id: String) async throws {
        let req = try await authorizedRequest(path: "/location_pauses/\(id)/end", method: "POST")
        try await performVoid(req)
    }
}
