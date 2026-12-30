import AppKit

/// 审查对象和最终释放对象必须一致。工具页共享源标签的会话，不能再次计入事务或关闭租约。
struct CloseRequest {
  private let owners: [MainWindow]
  private let workspaces: [Workspace]
  private let tabs: [QueryPane]
  private let tools: [ToolPanel]
  private let subset: Bool
  private let quitting: Bool

  init(quitting windows: [MainWindow]) {
    owners = windows
    workspaces = windows.flatMap(\.workspaces)
    tabs = workspaces.flatMap(\.tabs)
    tools = windows.flatMap(\.toolsOpen)
    subset = false
    quitting = true
  }

  init(_ window: MainWindow, _ items: [Workspace], only: [QueryPane]? = nil, tools selected: [ToolPanel] = []) {
    owners = [window]
    workspaces = items
    tabs = only ?? items.flatMap(\.tabs)
    subset = only != nil
    quitting = false
    if only != nil {
      tools = selected
    } else if items.count == window.workspaces.count {
      tools = window.toolsOpen
    } else {
      tools = window.toolsOpen.filter { tool in items.contains { $0 === tool.source?.workspace } }
    }
  }

  func matches(_ windows: [MainWindow]) -> Bool {
    owners.elementsEqual(windows, by: { $0 === $1 })
  }

  private struct Block {
    let title: String
    var detail = ""
  }

  private var blocker: Block? {
    for owner in owners {
      if owner.transferring { return Block(title: L("close.transferring")) }
      if let sheet = owner.window?.attachedSheet, sheet !== owner.chooser?.panel || sheet.attachedSheet != nil {
        return Block(title: L("design.finish"))
      }
      let manager = owner.connectionManager
      if manager?.busy == true || manager?.editor?.testing == true || owner.reopening || owner.restoringWorkspace {
        return Block(title: L("connection.saveBusy"))
      }
      if manager?.editor?.uncertain == true { return Block(title: L("profiles.pending")) }
      if !subset, let comparison = owner.comparison?.panel, !tools.contains(where: { $0 === comparison }) {
        return Block(title: L("close.toolOpen", ["name": comparison.pageTitle]))
      }
    }
    if workspaces.contains(where: { $0.tableWrite != nil }) { return Block(title: L("tableChange.running")) }
    for tab in tabs {
      if tab.savingOutput { return Block(title: L("perf.saving")) }
      let grid = tab.gridEditing
      if tab.running || tab.pendingStart || (grid.saving && !grid.uncertain) {
        let key = tab.statusUnknown ? "query.readStatus" : "ui.stop_running_queries_before_closing"
        return Block(title: L(key), detail: tab.caption)
      }
      if grid.borrowed != nil || !tab.sampleReads.isEmpty || tab.rowCheck != nil || tab.reconnecting {
        return Block(title: L("close.reading"), detail: tab.caption)
      }
    }
    for panel in tools {
      switch panel.closeState {
      case .busy: return Block(title: L("close.toolBusy", ["name": panel.pageTitle]))
      case .review: return Block(title: L("close.reviewTool", ["name": panel.pageTitle]))
      default: break
      }
    }
    return nil
  }

  var review: SessionCloseReview? {
    var extra = CloseDrafts()
    extra.rows = tabs.filter { GridCloseDraft($0.gridEditing) != nil }.count
    if !subset { extra.connections = owners.filter { $0.connectionManager?.editor?.dirty == true }.count }
    for tool in tools {
      switch tool.closeState {
      case .design, .structure: extra.structures += 1
      case .form, .object, .field: extra.forms += 1
      case .receipt: extra.receipt = true
      case .clean, .busy, .review: break
      }
    }
    let name = workspaces.count == 1 ? workspaces.first?.profile.str("name") : nil
    return SessionCloseReview(tabs: tabs, subset: subset, connection: name, extra: extra,
                              toolCount: tools.count, quitting: quitting)
  }

  /// 确认前不切换工作页、不结束行编辑、不提交表单。模态期间仍可能收到异步回调。
  func confirm(focusBlockingTool: Bool = true, stillCurrent: () -> Bool = { true }) -> Bool {
    if let block = blocker {
      notice(block.title, block.detail)
      return false
    }
    if subset, !owners[0].mayReleaseTools(only: tabs, excluding: tools, focus: focusBlockingTool) {
      return false
    }
    guard let review else { return stillCurrent() }
    let before = owners.map(WindowCloseTarget.init)
    let states = tools.map(\.closeState)
    guard review.dialog().run() else { return false }
    guard stillCurrent(), blocker == nil, before == owners.map(WindowCloseTarget.init),
      states == tools.map(\.closeState) else {
      notice(L("close.changed"))
      return false
    }
    return true
  }

  func releaseTools() { tools.forEach { $0.closeReviewed() } }
}
