import AppKit

extension QueryPane {
  fileprivate var idleForCommand: Bool { !running && !pendingStart && rowCheck == nil }

  var canRunEditor: Bool {
    !running && !sampleWriting && sampleReads.isEmpty && !closedSession && !sessionLost && !missingReceipt && !pendingStart
      && rowCheck == nil && !gridEditing.hasEdits && gridEditing.borrowed == nil
      && !editor.hasMarkedText() && editor.textStorage?.length != 0
  }
  var canStop: Bool {
    if filterRead != nil { return true }
    if let action = gridEditing.operation { return action.canStop }
    if previewLoading && mode == "classic.table_data" { return previewStop == nil }
    return !pendingCancel && !stoppingQuery && (pendingStart || rowCheck != nil || (running && !job.isEmpty))
  }

  /// Use the same conditions for the result menu and the row action chooser.
  /// Recheck before opening an editor, even if a menu has been tracking.
  func allowsRowAction(_ action: Int, column: Int) -> Bool {
    guard canUseGrid, typedPage, cols.indices.contains(column) else { return false }
    let n = grid.numberOfSelectedRows
    if action == 7 { return n > 0 }
    guard baseTableMetadata else { return false }
    let bounded = !pk.isEmpty && RowBudget.changes.contains(n)
    if action == 5 { return n > 0 && !insertColumns.subtracting(generatedColumns).isEmpty }
    if action == 6 { return n > 0 && !pk.isEmpty && !updateColumns.isEmpty }
    guard !profile.flag("readonly"), !closedSession, rowCheck == nil, !gridEditing.pending else {
      return false
    }
    switch action {
    case 0: return bounded && n == 1 && rule(column)?.generated == false
    case 1, 4: return true
    case 2: return n == 1
    case 3, 8: return bounded
    default: return false
    }
  }
}

/// Toolbar labels can be shorter than their corresponding menu commands.
enum WorkbenchCommand {
  private static let aliases = [
    "ui.run": "ui.run_selection_or_current", "ui.run_all": "ui.run_all_2",
    "ui.open_sql": "ui.open_sql_2", "ui.save_sql": "ui.save_sql_2",
    "ui.explain": "ui.explain_2", "classic.table_data": "ui.browse",
    "ui.columns": "structure.open", "ui.definition": "structure.show",
    "menu.refresh": "ui.refresh", "grid.refreshPreview": Shortcuts.refreshView,
    "ui.query_history_2": "ui.query_history", "ui.export_results_2": "ui.export_results",
    "ui.table_tools_2": "ui.table_tools", "menu.tablePreview": "menu.stickyTab",
  ]
  static func id(_ key: String) -> String { aliases[key] ?? key }
  static let autocommit = ["SET SESSION autocommit = 0", "SET SESSION autocommit = 1"]
  static let isolation = ["READ COMMITTED", "REPEATABLE READ", "READ UNCOMMITTED", "SERIALIZABLE"]
  static let extended: [String] = ["START TRANSACTION", "COMMIT", "ROLLBACK"].flatMap { verb in
    let suffixes = verb == "START TRANSACTION"
      ? ["READ ONLY", "READ WRITE", "WITH CONSISTENT SNAPSHOT, READ ONLY",
         "WITH CONSISTENT SNAPSHOT, READ WRITE"]
      : ["AND CHAIN", "AND NO CHAIN", "RELEASE", "NO RELEASE"]
    return suffixes.map { verb + " " + $0 }
  }
  static let mysqlTransactions = Set(autocommit + isolation + extended)
  static let transactions: Set<String> = [
    "classic.begin", "classic.commit", "classic.rollback", "menu.spCreate",
    "menu.spBack", "menu.spRemove",
  ]
  static let editorOnly: Set<String> = [
    "ui.run_selection_or_current", "ui.run_all_2", "ui.explain_2",
    "menu.formatSelection", "menu.copyNormalized", "menu.upper", "menu.lower", "menu.comment",
    "menu.uncomment", "menu.formatAll", "menu.formatCurrent", "ui.format", "menu.addFavorite", "ai.copy",
    "ui.complete", "menu.goto", "menu.replace", "menu.insertfile", "menu.pickFavorite",
    "menu.saveAs", "menu.queryReport", "menu.autoProfile", "ui.editor", "ui.results_2",
    "editor.assist", "focus.editor", "ctx.insert", "ui.history", "classic.info",
  ]
}

extension MainWindow {
  func stopActive() {
    if let transfer = active?.activeTool?.controller as? TransferPage { transfer.stop() }
    else if let page = active?.activeTool?.controller as? ManagementPage { page.stop() }
    else if active?.activeTool == nil { tab?.stop() }
  }

  // 删除行时没有编辑草稿，操作结束前保存命令仍属于表格。
  private var rowSaveTarget: GridEditing? {
    guard let edits = tab?.gridEditing, edits.saving || edits.hasEdits else { return nil }
    return edits
  }

  var contextualSaveTitle: String? {
    if active?.activeTool != nil { return L("ui.save") }
    if rowSaveTarget != nil { return L("gridEdit.saveRow") }
    return tab?.historyHasFocus == true ? L("output.saveHistory") : nil
  }

  func saveCurrentPage() {
    if let tool = active?.activeTool { tool.saveWorkPage() }
    else if let edits = rowSaveTarget { edits.commit() }
    else if let tab, tab.historyHasFocus { tab.saveHistory() }
    else { saveSQL() }
  }

  /// 仅解释已禁用的命令，不参与授权；分发时仍走原菜单的实时校验。
  func commandHint(_ id: String) -> String {
    if let ws = active, let tab {
      if ["grid.copyMarkdown", "grid.markdownReport"].contains(id) {
        return L(id == "grid.markdownReport" ? "command.selectResult" : "command.selectData")
      }
      if id == "ui.compare_both_results" && peer == nil { return L("command.split") }
      if WorkbenchCommand.editorOnly.contains(id) && !tab.acceptsEditorCommands {
        return L("command.editor")
      }
      if ["menu.formatSelection", "menu.copyNormalized"].contains(id), tab.editor.selectedRange().length == 0 {
        return L("command.selectSQL")
      }
      if id == "ui.export_results" || id.hasPrefix("export.") { return L("command.result") }
      if ["menu.alterTable", "structure.open", "structure.copy", "ui.browse", "ui.indexes"].contains(id), ws.shape == nil {
        return L("command.table")
      }
      if tab.running { return L("command.running") }
    }
    return L("command.unavailable")
  }

  private func canWrite(_ ws: Workspace, _ tab: QueryPane) -> Bool {
    ws.tableWrite == nil && !ws.profile.flag("readonly") && !tab.closedSession
      && !tab.sessionLost && !tab.missingReceipt && tab.idleForCommand
  }

  /// A tool page retains its source tab, but never owns its transaction.
  var transactionTarget: QueryPane? {
    guard window?.attachedSheet == nil, let ws = active, ws.activeTool == nil,
      ws.selectedPage?.paused == nil, let tab, canWrite(ws, tab), !tab.profile.flag("readonly"),
      !tab.reconnecting, !tab.statusUnknown, !tab.pageLoading, tab.sampleReads.isEmpty,
      tab.gridEditing.borrowed == nil, !tab.gridEditing.pending, !tab.gridEditing.hasEdits
    else { return nil }
    return tab
  }

  /// Cheap state checks for menu validation. Database access, schema and
  /// transaction checks remain in each command's execution path.
  func permits(_ key: String, mysql: Bool = false, write: Bool = false) -> Bool {
    let id = WorkbenchCommand.id(key)
    if id == "ui.connect" { return canManageConnections }
    guard window?.attachedSheet == nil else { return false }
    if id == "menu.customizeToolbar" { return window?.toolbar === nativeBar && nativeBar.isVisible }
    if [
      "ui.close_window", "menu.openSession", "menu.keys", "menu.language",
      "menu.fonts", "menu.iconsOnly", "menu.iconsAndText",
    ].contains(id) {
      return true
    }
    guard let ws = active, let tab else { return false }
    let lite = ws.profile.lite
    let mysqlTransaction = WorkbenchCommand.mysqlTransactions.contains(id)
    if lite && (mysql || mysqlTransaction) { return false }
    if mysqlTransaction || WorkbenchCommand.transactions.contains(id) { return transactionTarget != nil }
    let idle = tab.idleForCommand
    let writable = canWrite(ws, tab)
    if let report = ServerReport(rawValue: id) { return report.query(lite: lite) != nil }
    if write && !writable { return false }
    if let tool = ws.activeTool {
      if id == "ui.save_sql_2" { return tool.canSaveWorkPage }
      if id == "ui.find" {
        return tool.controller is ResultComparison || (tool.controller as? ComparisonSheet)?.canFind == true
      }
      if id == "ui.stop" {
        return (tool.controller as? TransferPage)?.canStop == true
          || (tool.controller as? ManagementPage)?.canStop == true
      }
      if id.hasPrefix("export.") || [
        "ui.export_results", "ui.inspect_field", "ui.edit_rows",
        "menu.next", "grid.previousMatch", "menu.toggleResults", "ui.history", "classic.info", "ui.query_history",
        "ui.compare_both_results", "classic.grid", "classic.text", "query.readStatus",
      ].contains(id) { return false }
    }
    if WorkbenchCommand.editorOnly.contains(id) && (!tab.acceptsEditorCommands || ws.activeTool != nil) {
      return false
    }
    if id.hasPrefix("export."), let format = ResultFormat(rawValue: String(id.dropFirst(7))) {
      if tab.mode == "classic.table_data" {
        guard tab.canExportPreview, let page = tab.tableSnapshot else { return false }
        return format != .sql || (page.typed && !page.request.shape.view && page.fields.count == page.columns.count)
      }
      return tab.canUseGrid
        && (format != .sql
          || (tab.typedPage && (!tab.tableResult || tab.isView || tab.baseTableMetadata)))
    }
    if let prefix = id.split(separator: ".").first,
      let kind = StoredObject.Kind(rawValue: String(prefix))
    {
      return !ws.database.isEmpty && (!lite || kind.sqlite) && idle && !tab.pageLoading
        && !tab.missingReceipt && !tab.closedSession
        && !tab.sessionLost
        && (id.hasSuffix(".ui.definition") || writable)
    }
    switch id {
    case "ui.run_selection_or_current", "ui.run_all_2", "ui.explain_2":
      return tab.canRunEditor
    case "ui.complete": return tab.editor.canSuggest
    case "ui.stop": return tab.canStop
    case "query.readStatus": return tab.canReadStatus
    case "ui.close_tab": return idle
    case "ui.disconnect": return ws.tabs.allSatisfy { !$0.running }
    case "menu.closeAll": return workspaces.allSatisfy { $0.tabs.allSatisfy { !$0.running } }
    case "menu.prevTab", "menu.nextTab": return ws.pageCount > 1
    case "menu.formatSelection", "menu.copyNormalized": return tab.editor.selectedRange().length > 0
    case "menu.upper", "menu.lower", "menu.comment", "menu.uncomment", "menu.formatAll",
      "menu.formatCurrent", "ui.format", "menu.addFavorite", "ai.copy":
      return tab.editor.textStorage?.length != 0
    case "work.pin": return ws.pageCount > 0
    case "work.detach": return ws.canDetachPage
    case "work.reopen": return ws.canReopenPage
    case "ui.save_sql_2":
      if let edits = rowSaveTarget { return !edits.saving && writable }
      return tab.historyHasFocus ? tab.canSaveHistory : tab.acceptsEditorCommands
    case "ui.query_history": return tab.hasQueryHistory
    case "ui.browse": return ws.canBrowseSelection
    case "menu.stickyTab": return ws.tableNode != nil || ws.selected?.kind == "pending"
    case "structure.open", "structure.show", "structure.copy", "ui.indexes",
      "ui.relations", "ui.triggers", "ui.preview", "ui.filter_rows",
      "menu.builder", "menu.dataSearch", "SELECT":
      return ws.shape != nil
    case "ui.add_column", "ui.create_index",
      "menu.duplicate", "menu.renameTable", "menu.emptyTable", "menu.dropTable",
      "INSERT", "UPDATE", "DELETE":
      return writable && ws.shape?.view == false
    case "menu.alterTable", "ui.foreign_key", "menu.analyzeTable", "menu.optimizeTable":
      return !lite && writable && ws.shape?.view == false
    case "menu.databaseCopy": return !lite
    case "menu.copyToDatabase": return !lite && ws.shape?.view == false
    case "menu.check": return ws.shape?.view == false && (lite || writable)
    case "ui.create_table", "menu.designer", "menu.alterDB", "menu.dropDB":
      return writable && !ws.database.isEmpty
    case "schema.export": return ws.canExportSchema
    case "menu.makeDB": return writable && !lite
    case "ui.import_csv": return writable && !ws.database.isEmpty
    case "dataRun.large": return writable && ws.profile.str("id") != "demo"
    case "ui.export_results": return tab.mode == "classic.table_data" ? tab.canExportPreview : tab.canUseGrid
    case "ui.inspect_field":
      if tab.previewActive { return !tab.previewPaging && tab.preview.table.selectedRow >= 0 }
      return tab.canUseGrid && tab.grid.selectedRow >= 0
    case "ui.edit_rows":
      if tab.gridEditing.visible { return writable && tab.gridEditing.ready && GridSource(tab) != nil }
      return tab.canUseGrid && tab.typedPage
        && (tab.grid.selectedRow >= 0 || (writable && tab.baseTableMetadata))
    case "grid.copyMarkdown", "grid.markdownReport":
      guard ws.activeTool == nil, ws.selectedPage?.paused == nil else { return false }
      if tab.previewActive {
        return id == "grid.copyMarkdown" && tab.canExportPreview && tab.preview.table.selectedRow >= 0
          && window?.firstResponder === tab.preview.table
      }
      return window?.firstResponder === tab.grid && tab.canCopyMarkdown
        && (id != "grid.markdownReport" || tab.canCopyMarkdownReport)
    case "ctx.copyWithNames", "grid.copyWhole":
      if tab.previewPaging { return false }
      if tab.previewActive {
        return tab.preview.table.selectedRow >= 0 && window?.firstResponder === tab.preview.table
      }
      return tab.canUseGrid && tab.grid.selectedRow >= 0 && window?.firstResponder === tab.grid
    case "ui.compare": return workspaces.count > 1
    case "ui.compare_both_results":
      guard let other = peer?.current else { return false }
      return tab.canCompareData && other.canCompareData
    case "menu.schemaDiff":
      return workspaces.contains(where: \.hasCatalogObjects)
    case "menu.relationships": return !ws.database.isEmpty
    case "classic.info": return idle && !tab.pageLoading && tab.canSwitchOutput && ws.shape != nil
    case "menu.autoProfile": return tab.canToggleProfiling && idle && (tab.profileQueries || tab.canSwitchOutput)
    case "ui.history", "menu.queryReport": return idle && !tab.pageLoading && tab.canSwitchOutput
    case "classic.grid", "classic.text", "menu.toggleResults":
      return idle && !tab.pageLoading && tab.canSwitchOutput && !tab.cols.isEmpty && tab.mode.isEmpty
    default: return true
    }
  }
}
