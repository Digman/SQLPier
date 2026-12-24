import Foundation

/// Origin is set at the action that started the query. A failed automatic
/// read is never resubmitted as an editor command.
enum QueryOrigin {
  case reader, editor, rowEditor

  func flags(readOnly: Bool, profile: Bool) -> Object {
    let interactive = self != .reader && !readOnly
    var values: Object = ["confirmed": interactive]
    if self == .editor {
      if interactive { values["editorRun"] = true }
      if profile { values["profileQuery"] = true }
    }
    return values
  }

  /// This hint is only for the close sheet. It never decides whether SQL
  /// can run. An earlier transaction stays pending across later reads.
  func mayChangeSession(_ sql: String, readOnly: Bool, lite: Bool) -> Bool {
    guard !readOnly, self != .reader else { return false }
    guard self == .editor else { return true }
    return !SQLScript(sql, lite: lite).ordinaryQueryBatch
  }
}

extension SQLScript {
  /// Close-sheet hint only. Ignore quoted names, values and ordinary comments
  /// when looking for a mutating CTE or an executing EXPLAIN.
  fileprivate var ordinaryQueryBatch: Bool {
    var index = 0
    for statement in statements {
      let end = NSMaxRange(statement)
      var offset = statement.location
      var first: String?
      var nesting = 0
      while offset < end {
        while index < spans.count, NSMaxRange(spans[index].range) <= offset { index += 1 }
        if index < spans.count, spans[index].range.location <= offset {
          let span = spans[index]
          if span.kind == .comment {
            let prefix = text.substring(
              with: NSRange(location: offset, length: min(4, span.range.length)))
            if prefix.hasPrefix("/*!") || prefix.hasPrefix("/*M!") { return false }
          }
          offset = NSMaxRange(span.range)
          continue
        }
        let start = offset
        while offset < end {
          let unit = text.character(at: offset)
          guard
            (65...90).contains(unit) || (97...122).contains(unit) || (48...57).contains(unit)
              || unit == 95
          else { break }
          offset += 1
        }
        if offset == start {
          if first == "WITH" {
            switch text.character(at: offset) {
            case 40: nesting += 1
            case 41: nesting = max(0, nesting - 1)
            default: break
            }
          }
          offset += 1
          continue
        }
        let word = text.substring(with: NSRange(location: start, length: offset - start))
          .uppercased()
        if first == nil {
          first = word
          switch word {
          case "SELECT", "SHOW": offset = end
          case "WITH", "EXPLAIN", "DESC", "DESCRIBE": break
          default: return false
          }
        } else if first == "WITH" {
          guard nesting == 0 else { continue }
          if word == "SELECT" { offset = end }
          if ["INSERT", "UPDATE", "DELETE", "REPLACE"].contains(word) { return false }
        } else if word == "ANALYZE" {
          return false
        }
      }
      if first == nil { return false }
    }
    return !statements.isEmpty
  }
}
