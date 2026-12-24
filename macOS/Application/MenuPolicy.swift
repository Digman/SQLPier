import AppKit

extension QueryPane {
  var canRunEditor: Bool {
    !running && !sampleWriting && sampleReads.isEmpty && !closedSession && !sessionLost && !missingReceipt && !pendingStart
      && rowCheck == nil && !gridEditing.hasEdits && gridEditing.borrowed == nil
      && editor.textStorage?.length != 0
  }
  var canStop: Bool {
    if let action = gridEditing.operation { return action.canStop }
    return !pendingCancel && (pendingStart || rowCheck != nil || (running && !job.isEmpty))
  }

  /// Use the same conditions for the result menu and the row action chooser.
  /// Recheck before opening an editor, even if a menu has been tracking.
  func allowsRowAction(_ action: Int, column: Int) -> Bool {
    guard canUseGrid, typedPage, cols.indices.contains(column) else { return false }
    let n = grid.numberOfSelectedRows
    if action == 7 { return n > 0 }
    guard baseTableMetadata else { return false }
    let bounded = !pk.isEmpty && (1...100).contains(n)
    if action == 5 { return n > 0 && !insertColumns.subtracting(generatedColumns).isEmpty }
    if action == 6 { return bounded && !updateColumns.isEmpty }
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

extension MainWindow {
  /// Cheap state checks for menu validation. Database access, schema and
  /// transaction checks remain in each command's execution path.
  func permits(_ id: String, mysql: Bool = false, write: Bool = false) -> Bool {
    guard window?.attachedSheet == nil else { return false }
    if id == "menu.customizeToolbar" { return window?.toolbar === nativeBar && nativeBar.isVisible }
    if [
      "ui.connect", "ui.close_window", "menu.openSession", "menu.keys", "menu.language",
      "menu.fonts", "menu.iconsOnly", "menu.iconsAndText", "menu.customizeToolbar",
    ].contains(
      id)
    {
      return true
    }
    guard let ws = active, let tab else { return false }
    let lite = ws.profile.lite
    let idle = !tab.running && !tab.pendingStart && tab.rowCheck == nil
    let writable =
      ws.tableWrite == nil && !ws.profile.flag("readonly") && !tab.closedSession && !tab.sessionLost && !tab.missingReceipt
      && idle
    if (mysql && lite) || (write && !writable) { return false }
    if id.hasPrefix("export."), let format = ResultFormat(rawValue: String(id.dropFirst(7))) {
      return tab.canUseGrid
        && (format != .sql
          || (tab.typedPage && (!tab.tableResult || tab.isView || tab.baseTableMetadata)))
    }
    if let prefix = id.split(separator: ".").first,
      let kind = StoredObject.Kind(rawValue: String(prefix))
    {
      return !ws.database.isEmpty && (!lite || kind.sqlite) && idle && !tab.pageLoading
        && tab.definitionSheet == nil && !tab.missingReceipt && !tab.closedSession
        && !tab.sessionLost
        && (id.hasSuffix(".ui.definition") || writable)
    }
    switch id {
    case "ui.run_selection_or_current", "ui.run_all_2", "ui.explain_2", "menu.explainExtended":
      return tab.canRunEditor
    case "ui.stop": return tab.canStop
    case "query.readStatus": return tab.canReadStatus
    case "ui.close_tab": return idle
    case "ui.disconnect": return ws.tabs.allSatisfy { !$0.running }
    case "menu.closeAll": return workspaces.allSatisfy { $0.tabs.allSatisfy { !$0.running } }
    case "menu.prevTab", "menu.nextTab": return ws.tabs.count > 1
    case "menu.formatSelection", "menu.copyNormalized": return tab.editor.selectedRange().length > 0
    case "menu.upper", "menu.lower", "menu.comment", "menu.uncomment", "menu.formatAll",
      "menu.formatCurrent", "ui.format", "menu.addFavorite":
      return tab.editor.textStorage?.length != 0
    case "ui.save_sql_2": return !tab.historyHasFocus || tab.canSaveHistory
    case "ui.query_history": return !tab.history.isEmpty
    case "ui.browse": return ws.canBrowseSelection
    case "menu.stickyTab": return ws.selected != nil
    case "structure.open", "structure.show", "structure.copy", "ui.columns", "ui.indexes",
      "ui.relations", "ui.triggers", "ui.definition", "ui.preview", "ui.filter_rows",
      "menu.builder", "menu.dataSearch", "SELECT":
      return ws.shape != nil
    case "menu.alterTable", "ui.add_column", "ui.create_index", "ui.foreign_key",
      "menu.duplicate", "menu.renameTable", "menu.emptyTable", "menu.dropTable",
      "INSERT", "UPDATE", "DELETE":
      return writable && ws.shape?.view == false && (id != "ui.foreign_key" || !lite)
    case "menu.check": return ws.shape?.view == false && (lite || writable)
    case "ui.create_table", "menu.designer", "menu.alterDB", "menu.dropDB":
      return writable && !ws.database.isEmpty
    case "schema.export": return ws.canExportSchema
    case "ui.import_csv": return writable && !ws.database.isEmpty
    case "ui.export_results": return tab.canUseGrid
    case "ui.inspect_field":
      if tab.previewActive { return tab.preview.table.selectedRow >= 0 }
      return tab.canUseGrid && tab.grid.selectedRow >= 0
    case "ui.edit_rows":
      if tab.gridEditing.visible { return writable && GridSource(tab) != nil }
      return tab.canUseGrid && tab.typedPage
        && (tab.grid.selectedRow >= 0 || (writable && tab.baseTableMetadata))
    case "ctx.copyWithNames", "grid.copyWhole":
      if tab.previewActive {
        return tab.preview.table.selectedRow >= 0 && window?.firstResponder === tab.preview.table
      }
      return tab.canUseGrid && tab.grid.selectedRow >= 0 && window?.firstResponder === tab.grid
    case "ui.compare": return workspaces.count > 1
    case "ui.compare_both_results":
      guard let other = peer?.current else { return false }
      return tab.canUseGrid && tab.typedPage && other.canUseGrid && other.typedPage
    case "menu.schemaDiff":
      return workspaces.contains(where: \.hasCatalogObjects)
    case "menu.relationships": return !ws.database.isEmpty
    case "classic.info": return idle && !tab.pageLoading && ws.shape != nil
    case "menu.autoProfile": return tab.canToggleProfiling && idle
    case "ui.history", "menu.queryReport": return idle && !tab.pageLoading
    case "classic.grid", "classic.text", "menu.toggleResults":
      return idle && !tab.pageLoading && !tab.cols.isEmpty && tab.mode.isEmpty
    default: return true
    }
  }
}
