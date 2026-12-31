import AppKit
import LocalAuthentication
import Security

/// 本机收藏和第三方收藏各自核对来源，只共用钥匙串单项读取。
func readKeychainPassword(service: String, account: String, context: LAContext? = nil) throws -> String? {
  #if SQLPIER_UI_TESTS
    if previewFolder != nil { throw CancellationError() }
  #endif
  var query: [CFString: Any] = [
    kSecClass: kSecClassGenericPassword, kSecAttrService: service,
    kSecAttrAccount: account, kSecReturnData: true, kSecMatchLimit: kSecMatchLimitOne,
  ]
  if let context { query[kSecUseAuthenticationContext] = context }
  var raw: CFTypeRef?
  let status = SecItemCopyMatching(query as CFDictionary, &raw)
  if status == errSecItemNotFound { return nil }
  if status == errSecUserCanceled { throw CancellationError() }
  guard status == errSecSuccess, let data = raw as? Data, let text = String(data: data, encoding: .utf8)
  else { throw PierError(L("transfer.denied")) }
  return text
}

/// 明文输入独占编辑器，避免把内容留给窗口的下一个输入框或共享撤销栈。
private final class PasswordCell: NSTextFieldCell {
  private lazy var editor: NSTextView = {
    let view = NSTextView()
    view.isFieldEditor = true
    view.allowsUndo = false
    view.isAutomaticTextCompletionEnabled = false
    view.isAutomaticTextReplacementEnabled = false
    view.isAutomaticSpellingCorrectionEnabled = false
    view.isAutomaticQuoteSubstitutionEnabled = false
    view.isAutomaticDashSubstitutionEnabled = false
    view.isContinuousSpellCheckingEnabled = false
    return view
  }()

  override func fieldEditor(for controlView: NSView) -> NSTextView? { editor }
  func clear() { editor.string = "" }
}

/// 只读展示的钥匙串值永远不作为表单输入。切换显示既不编辑连接，也不改变复用选项。
final class ConnectionPassword: NSObject {
  private weak var form: ConnectionEditor?
  let masked = NSSecureTextField()
  let plain = NSTextField()
  lazy var button = Button(icon: "eye", tip: L("profiles.showPassword")) { [weak self] in self?.toggle() }
  private final class Reveal {
    let context = LAContext()
    let account: String
    weak var window: NSWindow?
    enum Phase {
      case verifying, waiting(DispatchTime), reading
    }
    var phase = Phase.verifying
    init(_ account: String, _ window: NSWindow) {
      self.account = account
      self.window = window
    }
  }
  private var pending: Reveal? {
    didSet { oldValue?.context.invalidate() }
  }
  private var displayingSaved = false
  var input: NSTextField { plain.isHidden || displayingSaved ? masked : plain }

  init(_ form: ConnectionEditor) {
    self.form = form
    super.init()
    masked.bezelStyle = .roundedBezel
    plain.cell = PasswordCell(textCell: "")
    plain.isBezeled = true
    plain.isEditable = true
    plain.isSelectable = true
    plain.usesSingleLineMode = true
    plain.cell?.isScrollable = true
    plain.bezelStyle = .roundedBezel
    plain.isHidden = true
    plain.delegate = form
    let center = NotificationCenter.default
    center.addObserver(self, selector: #selector(resigned), name: NSWindow.didResignKeyNotification, object: nil)
    center.addObserver(self, selector: #selector(resigned), name: NSApplication.didResignActiveNotification, object: nil)
    center.addObserver(self, selector: #selector(resume), name: NSWindow.didBecomeKeyNotification, object: nil)
    center.addObserver(self, selector: #selector(resume), name: NSApplication.didBecomeActiveNotification, object: nil)
  }

  deinit { pending?.context.invalidate() }

  @objc private func resigned(_ note: Notification) {
    // 系统认证面板本身也可能临时取得焦点。返回时另验证窗口和原表单。
    if let window = note.object as? NSWindow, window !== masked.window { return }
    if !plain.isHidden { hide(); return }
    if case .reading = pending?.phase { hide() }
  }

  func attach(to group: NSView) {
    plain.frame = masked.frame
    plain.controlSize = masked.controlSize
    plain.font = masked.font
    plain.setAccessibilityLabel(L("ui.password"))
    button.iconSize = 16
    button.iconBox(masked.frame.maxX + 8, masked.frame.midY - ToolbarGeometry.button / 2)
    group.add(plain, button)
  }

  // 对应 Rust 的 key(Profile)。地址只取自服务返回的原收藏，不能取自输入框或导入文件。
  private var account: String? {
    guard let form, let manager = form.manager, form.keep.state == .on, let source = form.original,
      source.flag("remember"), !source.flag("locked"), !source.lite, !source.isQuick,
      UUID(uuidString: source.str("id")) != nil, let revision = source.strictInt("revision"), revision >= 0,
      form.sameEndpoint(form.values()) else { return nil }
    // 草稿脏时列表要延迟刷新，密码权限仍以窗口收到的最新目录为准。
    let profiles = manager.owner?.profiles ?? manager.profiles
    guard profiles.contains(where: {
      $0.str("id") == source.str("id") && $0.strictInt("revision") == revision
        && $0.flag("remember") && !$0.flag("locked")
    }) else { return nil }
    let prefix = "sqlpier-" + source.str("id")
    return revision == 0 ? prefix : "\(prefix)-\(revision)"
  }

  private var current: Bool {
    guard let form else { return false }
    return form.manager?.editor === form && !form.dismissed && form.page == 0 && !form.testing && !form.saving
  }

  func refresh() {
    guard let form else { return }
    let stored = form.keep.state == .on
    let busy = form.testing || form.saving
    let available = !stored || account != nil
    if busy || !available || (pending != nil && !stored) || (!plain.isHidden && stored != displayingSaved) {
      mask()
    }
    masked.isEnabled = !stored && !busy
    masked.placeholderString = stored ? "••••••••" : nil
    if stored { masked.stringValue = "" }
    button.isEnabled = !busy && available && pending == nil
    let label = plain.isHidden ? L("profiles.showPassword") : L("profiles.hidePassword")
    let symbol = plain.isHidden ? "eye" : "eye.slash"
    if button.symbol != symbol {
      button.symbol = symbol
      button.image = NSImage(systemSymbolName: symbol, accessibilityDescription: label)
    }
    button.toolTip = available ? label : L("profiles.passwordUnavailable")
    button.setAccessibilityLabel(label)
    button.setAccessibilityHelp(button.toolTip)
  }

  private func swap(_ from: NSTextField, _ to: NSTextField) {
    let range = from.currentEditor()?.selectedRange
    let window = from.window
    if range != nil { window?.makeFirstResponder(nil) }
    to.stringValue = from.stringValue
    from.isHidden = true
    from.stringValue = ""
    to.isHidden = false
    window?.recalculateKeyViewLoop()
    if let range, window?.makeFirstResponder(to) == true {
      to.currentEditor()?.selectedRange = range
    }
  }

  func hide() {
    mask()
    refresh()
  }

  private func mask() {
    pending = nil
    if !plain.isHidden {
      if displayingSaved {
        plain.isHidden = true
        plain.stringValue = ""
        masked.isHidden = false
        displayingSaved = false
      } else {
        swap(plain, masked)
        (plain.cell as? PasswordCell)?.clear()
      }
    }
  }

  private func toggle() {
    guard let form, button.isEnabled,
      (input.currentEditor() as? NSTextView)?.hasMarkedText() != true else { return }
    if !plain.isHidden { hide(); return }
    guard current else { return }
    if form.keep.state == .off {
      plain.isEditable = true
      plain.isSelectable = true
      swap(masked, plain)
      refresh()
      return
    }
    guard let account, let window = masked.window else { return }
    let reveal = Reveal(account, window)
    pending = reveal
    if form.status.stringValue == L("profiles.showPasswordFailed") { form.showUsage() }
    else { refresh() }
    verify(reveal.context) { [weak self, weak reveal] result in
      guard let self, let reveal, self.pending === reveal, case .verifying = reveal.phase else { return }
      if case .failure(let error) = result {
        self.fail(reveal, error)
        return
      }
      // 系统面板的认证回调与 AppKit 恢复焦点没有先后保证。等待期间不读取密码。
      self.waitForFocus(reveal)
    }
  }

  private func waitForFocus(_ reveal: Reveal) {
    reveal.phase = .waiting(.now() + focusTimeout)
    resume()
    guard pending === reveal, case .waiting = reveal.phase else { return }
    Timer.scheduledTimer(withTimeInterval: focusTimeout, repeats: false) { [weak self, weak reveal] _ in
      guard let self, let reveal, self.pending === reveal, case .waiting = reveal.phase else { return }
      self.fail(reveal, PierError(L("profiles.showPasswordFailed")))
    }
  }

  private func matches(_ reveal: Reveal) -> Bool {
    current && reveal.window != nil && reveal.window === masked.window && account == reveal.account
  }

  private func fail(_ reveal: Reveal, _ error: Error) {
    pending = nil
    if matches(reveal), !(error is CancellationError) {
      form?.update(L("profiles.showPasswordFailed"), error: true)
    }
    refresh()
  }

  @objc private func resume(_ note: Notification? = nil) {
    guard let reveal = pending else { return }
    if let key = note?.object as? NSWindow, key !== reveal.window { hide(); return }
    guard case .waiting(let deadline) = reveal.phase else { return }
    guard matches(reveal) else { hide(); return }
    guard DispatchTime.now() < deadline else {
      fail(reveal, PierError(L("profiles.showPasswordFailed")))
      return
    }
    guard active() else {
      if NSApp.isActive, let key = NSApp.keyWindow, key !== reveal.window { hide() }
      return
    }
    reveal.phase = .reading
    request(reveal.context, reveal.account) { [weak self, weak reveal] result in
      guard let self, let reveal, self.pending === reveal else { return }
      switch result {
      case .failure(let error):
        self.fail(reveal, error)
      case .success(let password):
        self.pending = nil
        defer { self.refresh() }
        guard self.matches(reveal), self.active() else { return }
        self.displayingSaved = true
        self.plain.isEditable = false
        self.plain.isSelectable = false
        self.plain.stringValue = password
        self.masked.isHidden = true
        self.plain.isHidden = false
      }
    }
  }

  private func active() -> Bool {
    #if SQLPIER_UI_TESTS
      if previewFolder != nil { return testActive && masked.window != nil }
    #endif
    return NSApp.isActive && masked.window?.isKeyWindow == true
  }

  #if SQLPIER_UI_TESTS
    var focusTimeout: Double = 1
    var testActive = true
    var verify = ConnectionPassword.authenticate
    var request = ConnectionPassword.read
  #else
    private let focusTimeout: Double = 1
    private let verify = ConnectionPassword.authenticate
    private let request = ConnectionPassword.read
  #endif

  private static func authenticate(_ context: LAContext, completion: @escaping (Result<Void, Error>) -> Void) {
    #if SQLPIER_UI_TESTS
      if previewFolder != nil { completion(.failure(CancellationError())); return }
    #endif
    context.evaluatePolicy(.deviceOwnerAuthentication, localizedReason: L("profiles.verifyPassword")) { ok, error in
      let result = Result<Void, Error> {
        if let failure = error as? LAError, [.userCancel, .appCancel, .systemCancel].contains(failure.code) {
          throw CancellationError()
        }
        guard ok else { throw PierError(L("profiles.showPasswordFailed")) }
      }
      DispatchQueue.main.async { completion(result) }
    }
  }

  private static func read(_ context: LAContext, account: String, completion: @escaping (Result<String, Error>) -> Void) {
    DispatchQueue.global(qos: .userInitiated).async {
      let result = Result<String, Error> {
        guard let password = try readKeychainPassword(service: "app.sqlpier.connection", account: account,
          context: context)
        else { throw PierError(L("profiles.showPasswordFailed")) }
        return password
      }
      DispatchQueue.main.async { completion(result) }
    }
  }
}
