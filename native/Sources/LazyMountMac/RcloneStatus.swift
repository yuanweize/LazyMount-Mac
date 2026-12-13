import Foundation
import LazyMountCore

public struct RcloneEndpoint: Codable, Sendable {
    public let port: UInt16
    public let vfs: String
    public let keychainAccount: String

    public init(port: UInt16, vfs: String, keychainAccount: String) {
        self.port = port
        self.vfs = vfs
        self.keychainAccount = keychainAccount
    }

    var valid: Bool {
        port > 1024 && !vfs.isEmpty && vfs.utf8.count <= 1024 && !keychainAccount.isEmpty &&
            !keychainAccount.contains(":") && keychainAccount.utf8.count <= 128
    }
}

public struct RcloneQueueStatus: Encodable, Sendable {
    public let activity: Activity
    public let queued: Int
    public let uploading: Int
    public let errors: Int
    public let outOfSpace: Bool
    public let processID: Int32
    public let cacheBytes: UInt64

    var transfers: TransferSnapshot {
        TransferSnapshot(queued: queued, uploads: uploading, errors: errors, cacheBytes: cacheBytes,
                         cacheFull: outOfSpace)
    }
}

enum RcloneStatusError: Error { case invalidEndpoint, unprotectedEndpoint, invalidResponse }

public enum RcloneStatus {
    public static let keychainService = "org.lazymount.native.rclone-rc"
    private struct List: Decodable { let vfses: [String] }
    private struct PID: Decodable { let pid: Int32 }
    private struct Stats: Decodable {
        struct Cache: Decodable {
            let uploadsQueued: Int
            let uploadsInProgress: Int
            let erroredFiles: Int
            let outOfSpace: Bool
            let bytesUsed: UInt64
        }
        let fs: String
        let inUse: Int
        let diskCache: Cache?
    }
    private struct Queue: Decodable {
        struct Item: Decodable { let uploading: Bool }
        let queue: [Item]?
        private enum CodingKeys: String, CodingKey { case queue }
        init(from decoder: any Decoder) throws {
            let values = try decoder.container(keyedBy: CodingKeys.self)
            guard values.contains(.queue) else { throw RcloneStatusError.invalidResponse }
            queue = try values.decodeIfPresent([Item].self, forKey: .queue)
        }
    }
    private final class NoRedirect: NSObject, URLSessionTaskDelegate {
        func urlSession(_ session: URLSession, task: URLSessionTask,
                        willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest,
                        completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
            completionHandler(nil)
        }
    }

    public static func sample(_ endpoint: RcloneEndpoint) async throws -> RcloneQueueStatus {
        let password = try Keychain.password(service: keychainService, account: endpoint.keychainAccount)
        return try await sample(endpoint, password: password)
    }

    // The password travels in an authenticated request to a numeric loopback
    // address. No redirects, process arguments, plaintext settings or access logs.
    static func sample(_ endpoint: RcloneEndpoint, password: String) async throws -> RcloneQueueStatus {
        guard endpoint.valid, !password.isEmpty else { throw RcloneStatusError.invalidEndpoint }
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 2
        config.timeoutIntervalForResource = 4
        config.httpShouldSetCookies = false
        config.urlCache = nil
        config.connectionProxyDictionary = [:]
        let session = URLSession(configuration: config, delegate: NoRedirect(), delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        func request(_ api: String, authenticated: Bool, vfs: Bool = false) async throws -> (Int, Data) {
            let url = URL(string: "http://127.0.0.1:\(endpoint.port)/" + api)!
            var request = URLRequest(url: url)
            request.httpMethod = "POST"
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = try JSONEncoder().encode(vfs ? ["fs": endpoint.vfs] : [:])
            if authenticated {
                let value = Data((endpoint.keychainAccount + ":" + password).utf8).base64EncodedString()
                request.setValue("Basic " + value, forHTTPHeaderField: "Authorization")
            }
            let (body, response) = try await session.data(for: request)
            guard let http = response as? HTTPURLResponse, body.count <= 256 * 1024
            else { throw RcloneStatusError.invalidResponse }
            return (http.statusCode, body)
        }
        func decode<T: Decodable>(_ type: T.Type, api: String, vfs: Bool = false) async throws -> T {
            let (status, data) = try await request(api, authenticated: true, vfs: vfs)
            guard status == 200 else { throw RcloneStatusError.invalidResponse }
            return try JSONDecoder().decode(type, from: data)
        }

        guard try await request("vfs/stats", authenticated: false, vfs: true).0 == 401
        else { throw RcloneStatusError.unprotectedEndpoint }
        let pid = try await decode(PID.self, api: "core/pid").pid
        guard pid > 1 else { throw RcloneStatusError.invalidResponse }
        let list = try await decode(List.self, api: "vfs/list")
        guard list.vfses.filter({ $0 == endpoint.vfs }).count == 1 else { throw RcloneStatusError.invalidResponse }
        let stats = try await decode(Stats.self, api: "vfs/stats", vfs: true)
        let queue = try await decode(Queue.self, api: "vfs/queue", vfs: true)
        guard stats.fs == endpoint.vfs, let cache = stats.diskCache,
              cache.uploadsQueued >= 0, cache.uploadsInProgress >= 0, cache.erroredFiles >= 0, stats.inUse >= 0
        else { throw RcloneStatusError.invalidResponse }
        let uploadCount = max(cache.uploadsInProgress, (queue.queue ?? []).filter(\.uploading).count)
        let queuedCount = max(cache.uploadsQueued, (queue.queue ?? []).filter { !$0.uploading }.count)
        // inUse counts VFS instance references. Open handles must be checked
        // independently at the mounted filesystem boundary.
        let active = uploadCount > 0 || queuedCount > 0 || cache.erroredFiles > 0 || cache.outOfSpace
        return RcloneQueueStatus(activity: active ? .active : .idle, queued: queuedCount,
                                uploading: uploadCount, errors: cache.erroredFiles, outOfSpace: cache.outOfSpace,
                                processID: pid, cacheBytes: cache.bytesUsed)
    }
}
