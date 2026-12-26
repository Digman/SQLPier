import AppKit

/// 退出时不能以 SQL 预览是否为空判断草稿。保留表单原值，弹窗返回后还要核对同一份输入。
enum ToolCloseState: Equatable {
  case clean, busy, review, receipt
  case form([String]), object(NewObjectDraft), field(FieldValue)
  case design(String, [ColumnDraft], TableKeys, TableOptions, Editor?)
  case structure(Int?, String?, TableOptions?, Bool, Editor?)

  enum Editor: Equatable {
    case index(String, IndexDraft.Kind, [IndexColumn])
    case foreign(ForeignKeyDraft)
    // nil 代表未编辑；空字符集则是明确改为继承表设置。
    case column([String], CharacterOptions?, Bool, Bool, Int, Int)
  }

  static func editor(index: IndexDesigner?, foreign: ForeignKeyEditor?, column: ColumnDesigner? = nil) -> Editor? {
    if let index { return .index(index.name.stringValue, index.model.kind, index.model.columns) }
    if let foreign { return .foreign(foreign.model) }
    if let column {
      return .column([column.name.stringValue, column.type.stringValue, column.value.stringValue,
                      column.comment.stringValue, column.raw.string], column.editedEncoding,
                     column.required.state == .on, column.unsigned.state == .on,
                     column.defaults.indexOfSelectedItem, column.position.indexOfSelectedItem)
    }
    return nil
  }
}

extension Structure {
  var closeEditor: ToolCloseState.Editor? {
    ToolCloseState.editor(index: indexDesigner, foreign: foreignEditor, column: columnDesigner)
  }
}

extension ToolPanel {
  var closeState: ToolCloseState {
    guard !submitting, attachedSheet == nil, sheetParent == nil else { return .busy }
    if showingReceipt { return .receipt }
    if let closeForm { return closeForm() }
    switch controller {
    case let structure as Structure:
      guard structure.draftCheck == nil else { return .busy }
      let nested = structure.closeEditor
      let options = structure.tableOptions
      guard structure.hasInlineChanges || options?.dirty == true || nested != initialEditor else { return .clean }
      return .structure(structure.inlineColumns?.generation, structure.changedComment,
                        options?.options.value, options?.options.convert.state == .on, nested)
    case let definition as ObjectDefinitionSheet: return definition.closeState
    case let database as DatabaseSheet: return database.closeState
    case let transfer as TransferPage: return transfer.closeState
    case let field as FieldSheet:
      if field.loading { return .busy }
      return field.dirty ? .field(field.value) : .clean
    case let page as ManagementPage: return page.canStop ? .busy : .clean
    case let sheet as ComparisonSheet: return sheet.loading ? .busy : .clean
    case is ResultComparison, is RelationshipBrowser: return .clean
    default: return .review
    }
  }
}
