import AppKit
import CryptoKit
import Security

/// Only a verified loopback port from the private status RPC may receive a bearer.
struct MCPHTTP: Equatable {
  let revision: String
  let enabled: Bool
  let port: Int
  let sessions: Int
  let problem: String
  let running: Bool

  init?(_ state: Object?) {
    guard let state, UUID(uuidString: state.str("revision")) != nil,
      let enabled = state.strictFlag("enabled"), let running = state.strictFlag("running"),
      let port = state.strictInt("port"), (0...65535).contains(port),
      let count = state.strictInt("sessions"), count >= 0,
      !running || (enabled && port > 0) else { return nil }
    revision = state.str("revision")
    self.enabled = enabled
    self.running = running
    self.port = port
    sessions = count
    problem = state.str("problem")
  }

  var url: URL? { running ? URL(string: "http://127.0.0.1:\(port)/mcp") : nil }

  var summary: String {
    if running { return L("mcpHttp.sessions", ["count": String(sessions)]) }
    return L(problem.isEmpty && !enabled ? "mcpHttp.off" : "mcpHttp.unavailable")
  }

  var help: String {
    if problem == "bind" { return L("mcpHttp.bind", ["port": String(port)]) }
    return L(problem == "settings" ? "mcpHttp.settings" : "mcpHttp.disabled")
  }

  enum Format: Int, CaseIterable {
    case codex, claude, json
  }

  /// The preview never receives the credential. Only an explicit copy uses it.
  func configuration(_ format: Format, token: String? = nil) -> String {
    guard let url else { return "" }
    let authorization = "Bearer " + (token ?? "••••••••")
    if format == .codex {
      return """
      [mcp_servers.sqlpier]
      url = "\(url.absoluteString)"
      http_headers = { Authorization = "\(authorization)" }
      """
    }
    let entry: Object = ["type": "http", "url": url.absoluteString,
                         "headers": ["Authorization": authorization]]
    let object: Object = format == .claude ? ["mcpServers": ["sqlpier": entry]] : entry
    guard let bytes = try? JSONSerialization.data(withJSONObject: object,
      options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]) else { return "" }
    return String(decoding: bytes, as: UTF8.self)
  }

  func change(token: String?) -> Object {
    var request: Object = ["op": "configureMcpHttp", "revision": revision, "enabled": !enabled]
    if let token, !enabled {
      request["tokenHash"] = Data(SHA256.hash(data: Data(token.utf8))).base64EncodedString()
    }
    return request
  }

  func credential() throws -> String {
    let token = try Self.keychain(create: false)
    let current = try RPC.call(["op": "status"]) as? Object
    guard running, let live = MCPHTTP(current?["mcpHttp"] as? Object),
      live.running, live.revision == revision, live.port == port
    else { throw PierError(L("mcpHttp.changed")) }
    return token
  }

  /// The Keychain holds random bytes. Base64 gives a single safe header value
  /// for both TOML and JSON and never needs a command-line argument.
  static func keychain(create: Bool) throws -> String {
    #if SQLPIER_UI_TESTS
      if previewFolder != nil { throw CancellationError() }
    #endif
    let item: [CFString: Any] = [
      kSecClass: kSecClassGenericPassword, kSecAttrService: "app.sqlpier.mcp.http",
      kSecAttrAccount: "local",
    ]
    var lookup = item
    lookup[kSecReturnData] = true
    var found: CFTypeRef?
    let code = SecItemCopyMatching(lookup as CFDictionary, &found)
    if code == errSecSuccess, let bytes = found as? Data, bytes.count == 32 {
      return bytes.base64EncodedString()
    }
    guard code == errSecItemNotFound, create else { throw PierError(L("mcpHttp.keychain")) }
    var secret = [UInt8](repeating: 0, count: 32)
    guard SecRandomCopyBytes(kSecRandomDefault, secret.count, &secret) == errSecSuccess else {
      throw PierError(L("mcpHttp.keychain"))
    }
    var insert = item
    insert[kSecValueData] = Data(secret)
    // Use the login keychain. The local and ad-hoc builds do not have
    // a provisioned data-protection keychain access group.
    guard SecItemAdd(insert as CFDictionary, nil) == errSecSuccess else {
      throw PierError(L("mcpHttp.keychain"))
    }
    return Data(secret).base64EncodedString()
  }

  static func copy(_ value: String) -> Bool {
    let pasteboard = NSPasteboard.general
    pasteboard.prepareForNewContents(with: .currentHostOnly)
    pasteboard.setData(Data(), forType: .init("org.nspasteboard.ConcealedType"))
    return pasteboard.setString(value, forType: .string)
  }
}

/// Synchronous exchange for the existing probe, always run on a background
/// queue. A probe owns one short-lived session and never follows redirects.
final class MCPHTTPProbe: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
  private final class Reply: @unchecked Sendable {
    let done = DispatchSemaphore(value: 0)
    var data: Data?
    var response: HTTPURLResponse?
  }

  func urlSession(_ session: URLSession, task: URLSessionTask,
    willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
    completionHandler: @escaping (URLRequest?) -> Void)
  {
    completionHandler(nil)
  }

  func run(_ endpoint: MCPHTTP, token: String, progress: Progress) throws -> MCPProbe.Status {
    let config = URLSessionConfiguration.ephemeral
    config.connectionProxyDictionary = [:]
    config.urlCredentialStorage = nil
    config.httpCookieStorage = nil
    config.urlCache = nil
    config.timeoutIntervalForResource = 8
    let client = URLSession(configuration: config, delegate: self, delegateQueue: nil)
    let deadline = DispatchTime.now() + 12
    defer { client.finishTasksAndInvalidate() }
    return try Self.inspect(endpoint, token: token, progress: progress) { request in
      if request.httpMethod == "DELETE" {
        client.dataTask(with: request).resume()
        return (nil, nil)
      }
      let reply = Reply()
      let task = client.dataTask(with: request) { data, response, _ in
        reply.data = data
        reply.response = response as? HTTPURLResponse
        reply.done.signal()
      }
      progress.cancellationHandler = { task.cancel() }
      defer { progress.cancellationHandler = nil }
      task.resume()
      guard reply.done.wait(timeout: deadline) == .success else {
        task.cancel()
        throw PierError(L("mcpTest.timeout"))
      }
      return (reply.response ?? task.response as? HTTPURLResponse, reply.data)
    }
  }

  static func inspect(_ endpoint: MCPHTTP, token: String, progress: Progress,
    exchange: (URLRequest) throws -> (HTTPURLResponse?, Data?)) throws -> MCPProbe.Status
  {
    guard let url = endpoint.url else { throw PierError(L("mcpHttp.disabled")) }
    var request = URLRequest(url: url)
    request.httpMethod = "POST"
    request.setValue("Bearer " + token, forHTTPHeaderField: "Authorization")
    request.setValue("application/json", forHTTPHeaderField: "Content-Type")
    request.setValue("application/json, text/event-stream", forHTTPHeaderField: "Accept")
    let sessionHeader = "Mcp-Session-Id"
    defer {
      if request.value(forHTTPHeaderField: sessionHeader) != nil {
        request.httpMethod = "DELETE"
        request.httpBody = nil
        _ = try? exchange(request)
      }
    }
    return try MCPProbe.inspect(http: true) { frame, respond in
      guard !progress.isCancelled else { throw CancellationError() }
      request.httpBody = try JSONSerialization.data(withJSONObject: frame)
      let (response, data) = try exchange(request)
      let initialize = frame.str("method") == "initialize"
      // The server has already allocated a session, even if cancellation
      // or a malformed body prevents the rest of the handshake.
      if initialize, response?.statusCode == 200,
        let session = response?.value(forHTTPHeaderField: sessionHeader), UUID(uuidString: session) != nil
      {
        request.setValue(session, forHTTPHeaderField: sessionHeader)
      }
      guard !progress.isCancelled else { throw CancellationError() }
      guard let response else { throw PierError(L("mcpTest.unreachable")) }
      switch response.statusCode {
      case 401, 403: throw PierError(L("mcpHttp.denied"))
      case 404: throw PierError(L("mcpHttp.changed"))
      case 429: throw PierError(L("mcpHttp.capacity"))
      case 202 where !respond: return [:]
      case 200 where respond: break
      default: throw PierError(L("mcpHttp.invalid"))
      }
      guard let data, data.count <= 4 << 20,
        let value = try JSONSerialization.jsonObject(with: data) as? Object
      else { throw PierError(L("mcpHttp.invalid")) }
      if initialize {
        guard request.value(forHTTPHeaderField: sessionHeader) != nil,
          let result = value["result"] as? Object, MCPProbe.httpProtocols.contains(result.str("protocolVersion"))
        else { throw PierError(L("mcpHttp.invalid")) }
        request.setValue(result.str("protocolVersion"), forHTTPHeaderField: "MCP-Protocol-Version")
      }
      return value
    }
  }
}
