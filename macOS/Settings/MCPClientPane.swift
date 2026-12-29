import AppKit

/// Transport selection changes only the preview. The switch controls the
/// listener shared by every HTTP client of this service.
final class MCPClientPane: NSObject {
  private let access: MCPAccess
  private let transport = NSSegmentedControl(labels: ["stdio", "HTTP"], trackingMode: .selectOne,
    target: nil, action: nil)
  private let mode = NSSegmentedControl(labels: ["", "", ""], trackingMode: .selectOne,
    target: nil, action: nil)
  private let toggle = NSSwitch()
  private let summary = label("", InterfaceType.body)
  private let preview: NSTextView
  private let copy = Button(L("settings.copy"), "doc.on.doc") {}
  private let check = Button(L("mcpTest.startCheck"), "checkmark.circle") {}
  private let identity = NSTextField(wrappingLabelWithString: MCPProbe.Components().label)
  private let result = NSTextField(wrappingLabelWithString: L("settings.usage"))
  private var endpoint: MCPHTTP?
  private var hint: String?
  private var probe: Progress?
  private var loaded = false
  private var copying = false
  private var http: Bool { transport.selectedSegment == 1 }

  init(in content: Panel, preview: (scroll: NSScrollView, text: NSTextView), access: MCPAccess) {
    self.preview = preview.text
    self.access = access
    super.init()
    let w = content.bounds.width, h = content.bounds.height
    let actionWidth: CGFloat = 213, actionsX = w - actionWidth
    transport.box(0, h - 37, 180, 28)
    transport.setAccessibilityLabel(L("mcpHttp.transport"))
    transport.identifier = .init("mcp.transport")
    let size = toggle.intrinsicContentSize
    toggle.box(w - size.width - 2, h - 23 - floor(size.height / 2), size.width, size.height)
    summary.box(194, h - 35, toggle.frame.minX - 204, 23)
    summary.alignment = .right
    summary.autoresizingMask = [.width, .minYMargin]
    toggle.target = self
    toggle.action = #selector(toggleListener)
    toggle.autoresizingMask = [.minXMargin, .minYMargin]
    toggle.setAccessibilityLabel(L("mcpHttp.enable"))
    toggle.toolTip = L("mcpHttp.switchHelp")
    mode.box(0, h - 75, 342, 28)
    mode.identifier = .init("mcp.format")
    mode.setAccessibilityLabel(L("settings.access"))
    for control in [transport, mode] {
      control.target = self
      control.action = #selector(select(_:))
      control.autoresizingMask = [.minYMargin]
      control.selectedSegment = 0
      control.segmentDistribution = .fillEqually
    }
    copy.style = .primary
    copy.box(actionsX, h - 76, actionWidth, 30)
    copy.autoresizingMask = [.minXMargin, .minYMargin]
    copy.block = { [weak self] in self?.copyConfiguration() }
    preview.scroll.box(0, 136, w, h - 222)
    preview.scroll.autoresizingMask = [.width, .height]
    identity.identifier = .init("mcp.components")
    identity.font = .systemFont(ofSize: InterfaceType.body)
    identity.box(0, 84, w, 42)
    identity.autoresizingMask = [.width]
    result.identifier = .init("mcp.diagnosis")
    result.font = .systemFont(ofSize: InterfaceType.body)
    result.box(0, 2, actionsX - 12, 76)
    result.autoresizingMask = [.width]
    let example = Button(L("settings.copyExample"), "text.bubble") {}
    let prompt = L("settings.example")
    example.toolTip = prompt
    example.block = { [weak example] in
      clipboard(prompt)
      example?.title = L("settings.copiedExample")
    }
    example.box(actionsX, 48, actionWidth, 30)
    example.autoresizingMask = [.minXMargin]
    check.box(actionsX, 8, actionWidth, 30)
    check.autoresizingMask = [.minXMargin]
    check.block = { [weak self] in self?.test() }
    content.add(transport, summary, toggle, mode, copy, preview.scroll, identity, result, example, check)
    render()
  }

  private func showComponents(_ components: MCPProbe.Components) {
    identity.stringValue = components.label
    identity.toolTip = identity.stringValue
  }

  func status(_ state: Object?, _ components: MCPProbe.Components, _ message: String?) {
    endpoint = MCPHTTP(state?["mcpHttp"] as? Object)
    hint = message
    showComponents(components)
    if endpoint?.enabled == true { transport.selectedSegment = 1 }
    loaded = true
    render()
  }

  @objc private func select(_ control: NSSegmentedControl) {
    if control === transport { mode.selectedSegment = 0 }
    render()
  }

  private func updateButtons() {
    let idle = !access.busy && !copying && probe == nil
    let available = !http || endpoint?.running == true
    toggle.isEnabled = idle && endpoint != nil
    transport.isEnabled = idle && loaded
    mode.isEnabled = idle && available
    copy.isEnabled = idle && available && !preview.string.isEmpty
    check.isEnabled = loaded && !copying && !access.busy && available
    check.title = L(probe == nil ? "mcpTest.startCheck" : "ui.cancel")
  }

  private func render() {
    let labels = http ? ["Codex", "Claude Code", "JSON"] : ["JSON", L("mcpTest.entry"), L("mcpTest.command")]
    for (index, text) in labels.enumerated() { mode.setLabel(text, forSegment: index) }
    toggle.state = endpoint?.enabled == true ? .on : .off
    summary.stringValue = !loaded ? L("ui.loading_2") : endpoint?.summary ?? L("mcpHttp.unavailable")
    summary.toolTip = summary.stringValue
    copy.title = L(http ? "mcpHttp.copy" : "settings.copy")
    copy.showTip(L(http ? "mcpHttp.usage" : "settings.usage"))
    check.showTip(L(http ? "mcpHttp.test" : "mcpTest.help"))
    if http, let format = MCPHTTP.Format(rawValue: mode.selectedSegment) {
      if let endpoint, endpoint.running {
        preview.string = endpoint.configuration(format)
      } else {
        preview.string = endpoint?.help ?? hint ?? L("mcpHttp.unavailable")
      }
    } else {
      preview.string = MCPConfiguration(rawValue: mode.selectedSegment)?.text(for: RPC.engine) ?? ""
    }
    preview.scrollToBeginningOfDocument(nil)
    message(hint ?? L(http ? "mcpHttp.usage" : "settings.usage"))
    updateButtons()
  }

  private func message(_ text: String, _ color: NSColor = Design.muted) {
    result.stringValue = text
    result.textColor = color
    result.toolTip = text
  }

  @objc private func toggleListener() {
    guard let endpoint, toggle.isEnabled else { return }
    toggle.state = endpoint.enabled ? .on : .off
    message(L("access.saving"))
    access.configureHTTP(endpoint) { [weak self] current, warning in
      guard let self else { return }
      self.endpoint = current
      if let current, current.enabled != endpoint.enabled {
        self.transport.selectedSegment = current.enabled ? 1 : 0
        self.mode.selectedSegment = 0
      }
      self.render()
      if let warning { self.message(warning, .systemRed) }
    }
    updateButtons()
  }

  private func copyConfiguration() {
    guard http else {
      clipboard(preview.string)
      copy.title = L("settings.copied")
      return
    }
    guard let endpoint, let format = MCPHTTP.Format(rawValue: mode.selectedSegment) else { return }
    copying = true
    updateButtons()
    DispatchQueue.global(qos: .userInitiated).async { [weak self] in
      let value = Result { endpoint.configuration(format, token: try endpoint.credential()) }
      DispatchQueue.main.async { [weak self] in
        guard let self, self.copying else { return }
        self.copying = false
        self.updateButtons()
        do {
          let config = try value.get()
          guard !config.isEmpty, MCPHTTP.copy(config) else { throw PierError(L("mcpHttp.copyFailed")) }
          self.copy.title = L("settings.copied")
          self.message(L("mcpHttp.usage"))
        } catch {
          self.message((error as? PierError)?.localizedDescription ?? L("mcpHttp.changed"), .systemRed)
        }
      }
    }
  }

  func cancel() {
    copying = false
    probe?.cancel()
    probe = nil
  }

  private func test() {
    if let probe {
      probe.cancel()
      return
    }
    let token = Progress(totalUnitCount: -1), target = http ? endpoint : nil
    probe = token
    let previous = (result.stringValue, result.textColor ?? Design.muted)
    message(L("mcpTest.running"))
    updateButtons()
    DispatchQueue.global(qos: .userInitiated).async { [weak self] in
      let outcome = Result {
        if let target {
          return try MCPHTTPProbe().run(target, token: target.credential(), progress: token)
        }
        return try MCPProbe.run(progress: token)
      }
      DispatchQueue.main.async { [weak self] in
        guard let self, self.probe === token else { return }
        self.probe = nil
        self.updateButtons()
        if token.isCancelled {
          self.message(previous.0, previous.1)
          return
        }
        do {
          let status = try outcome.get()
          if target == nil { self.showComponents(status.components) }
          self.message(status.guidance, status.ready > 0 ? Design.positive : Design.text)
        } catch {
          self.message((error as? PierError)?.localizedDescription ?? L("mcpTest.protocol"), .systemRed)
        }
      }
    }
  }
}
