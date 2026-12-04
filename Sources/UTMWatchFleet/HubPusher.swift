import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import UTMWatchModel
import UTMWatchStore

/// Delivers the hub's outbox to Bark. Each push is tried at once and then every minute for six hours; a refusal (a
/// wrong key, say) is final. The outbox lives in the hub's database, so a restart loses nothing.
public final class HubPusher {
    /// One POST to a Bark server. Returns the HTTP status (0 when nothing answered), the body, and the error if any.
    public typealias Post = (_ url: URL, _ body: Data) -> (status: Int, body: Data?, error: String?)

    private let store: HubStore
    private let post: Post
    private let now: () -> Int64
    /// Called once per push that was delivered or given up, for the log.
    public var onResult: ((BarkPush.Message, String?) -> Void)?

    public init(store: HubStore, post: @escaping Post = HubPusher.urlSessionPost, now: @escaping () -> Int64 = { Date().msSince1970 }) {
        self.store = store; self.post = post; self.now = now
    }

    /// One round: decides on whatever changed, then sends what is due. Returns how many were delivered.
    @discardableResult public func runOnce() -> Int {
        store.planPushes(now: now())
        let settings = store.pushSettings()
        var delivered = 0
        for item in store.duePushes(now: now()) {
            guard let r = BarkPush.request(server: settings.server, key: item.key, message: item.message) else {
                store.pushDone(id: item.id, now: now(), failure: "The Bark server address is not a web address.")
                onResult?(item.message, "The Bark server address is not a web address.")
                continue
            }
            let answer = post(r.url, r.body)
            if answer.status == 0 {
                store.pushRetry(id: item.id, now: now(), failure: answer.error ?? "Nothing answered.")
                continue
            }
            let failure = BarkPush.failure(status: answer.status, body: answer.body)
            if let failure, BarkPush.worthRetrying(status: answer.status) {
                store.pushRetry(id: item.id, now: now(), failure: failure)
                continue
            }
            store.pushDone(id: item.id, now: now(), failure: failure)
            if failure == nil { delivered += 1 }
            onResult?(item.message, failure)
        }
        return delivered
    }

    /// A push sent straight away, not through the outbox: for "Send test push". nil when every phone took it.
    public func test(settings s: PushSettings, hubName: String) -> String? {
        let keys = s.keys.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
        guard !keys.isEmpty else { return "No device key is set." }
        let m = BarkPush.Message(title: "UTM Watch hub", body: "Pushes from \(hubName) reach this phone.", level: .active, group: "Fleet")
        for key in keys {
            guard let r = BarkPush.request(server: s.server, key: key, message: m) else { return "The Bark server address is not a web address." }
            let answer = post(r.url, r.body)
            if answer.status == 0 { return answer.error ?? "The Bark server did not answer." }
            if let failure = BarkPush.failure(status: answer.status, body: answer.body) { return failure }
        }
        return nil
    }

    /// The real POST, blocking the calling thread for up to 30 seconds.
    public static let urlSessionPost: Post = { url, body in
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = 30
        request.setValue("application/json; charset=utf-8", forHTTPHeaderField: "Content-Type")
        request.httpBody = body
        let done = DispatchSemaphore(value: 0)
        nonisolated(unsafe) var result: (status: Int, body: Data?, error: String?) = (0, nil, nil)
        URLSession.shared.dataTask(with: request) { data, response, error in
            if let http = response as? HTTPURLResponse { result = (http.statusCode, data, nil) }
            else { result = (0, nil, error?.localizedDescription ?? "Nothing answered.") }
            done.signal()
        }.resume()
        done.wait()
        return result
    }
}
