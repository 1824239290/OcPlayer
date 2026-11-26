import Foundation

/// 飞牛影视（fnOS TrimMedia）登录会话。
///
/// 飞牛影视仅支持账号密码登录（无 Quick Connect），登录协议由共享 Rust Core (`ocp-fnos`) 执行。
public final class FnOsLoginSession: ServerLoginSession {
    public let baseURL: URL
    public let serverName: String
    public let serverVersion: String?
    public let serverID: String?

    private let coreTransport: RustServerLogin?

    init(baseURL: URL, info: EmbyPublicSystemInfoDTO, coreTransport: RustServerLogin?) {
        self.baseURL = baseURL
        self.serverName = info.serverName ?? "飞牛影视"
        self.serverVersion = info.version
        self.serverID = info.id
        self.coreTransport = coreTransport
    }

    public var kind: ServerKind { .fnos }

    public var supportsQuickConnect: Bool { false }

    public var quickConnectEvents: AsyncThrowingStream<QuickConnectEvent, Error> {
        AsyncThrowingStream { $0.finish() }
    }

    public func signIn(username: String, password: String) async throws -> LoginResult {
        guard let coreTransport else {
            throw JellyfinError(.other("飞牛影视登录需要启用 OcPlayer Core"))
        }
        return try await coreTransport.signIn(
            baseURL: baseURL,
            kind: .fnos,
            username: username,
            password: password
        )
    }

    public func signIn(quickConnectSecret: String) async throws -> LoginResult {
        throw JellyfinError(.quickConnectDisabled)
    }

    public func finish(_ result: LoginResult, store: ServerStore) throws -> any MediaServer {
        let profile = makeProfile(
            userID: result.userID,
            userName: result.userName,
            primaryImageTag: result.primaryImageTag
        )
        store.activate(profile, token: result.token)
        guard let merged = store.profiles.first(where: { $0.id == profile.id }),
              let server = MediaServerFactory.resume(profile: merged, from: store)
        else {
            throw JellyfinError(.other("服务器档案保存失败，请重试"))
        }
        return server
    }
}
