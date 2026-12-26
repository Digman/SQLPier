import AppKit

/// A picker is optional. Types or server spellings we cannot parse stay editable as text.
enum FieldChoices: Equatable {
  case list([String], multiple: Bool)
  case date(FieldIcon)

  static func parse(_ type: String) -> Self? {
    let family = FieldIcon.type(type)
    switch family {
    case .date where !type.uppercased().hasPrefix("YEAR"), .time, .dateTime:
      return .date(family)
    case .boolean: return .list(["0", "1"], multiple: false)
    case .integer where type.lowercased().split(separator: " ").first == "tinyint(1)":
      return .list(["0", "1"], multiple: false)
    case .set, .choice:
      guard let start = type.firstIndex(of: "("), type.utf8.count <= 65536 else { return nil }
      var text = type[type.index(after: start)...]
      var options: [String] = []
      func skipSpaces() { while text.first?.isWhitespace == true { text.removeFirst() } }
      repeat {
        skipSpaces()
        guard text.first == "'", options.count < 512 else { return nil }
        text.removeFirst()
        var value = ""
        while true {
          guard let ch = text.popFirst() else { return nil }
          if ch == "'" {
            if text.first != "'" { break }
            text.removeFirst()
          } else if ch == "\\" {
            guard let next = text.popFirst(), next == "\\" || next == "'" else { return nil }
            value.append(next)
            continue
          }
          value.append(ch)
        }
        if family == .set && (value.isEmpty || value.contains(",")) { return nil }
        options.append(value)
        skipSpaces()
        if text.first == ")" { break }
        guard text.popFirst() == "," else { return nil }
      } while true
      guard Set(options).count == options.count else { return nil }
      return .list(options, multiple: family == .set)
    default: return nil
    }
  }
}

final class ChoiceInput: InlineFieldCell, NSPopoverDelegate {
  private let choices: FieldChoices
  private let button = NSButton()
  private var calendar: NSPopover?
  private var picker: NSDatePicker?
  private var formatter: DateFormatter?
  private var fraction = ""
  var choosing = false

  init(_ input: NSTextField, choices: FieldChoices) {
    self.choices = choices
    super.init(input)
    let symbol: String
    if case .date = choices { symbol = "calendar" } else { symbol = "chevron.down" }
    button.image = NSImage(systemSymbolName: symbol, accessibilityDescription: L("gridEdit.choose"))
    button.contentTintColor = Design.accent
    button.refusesFirstResponder = true
    button.isBordered = false
    button.target = self
    button.action = #selector(choose)
    button.setAccessibilityLabel(L("gridEdit.choose"))
    button.toolTip = L("gridEdit.choose")
    addSubview(button)
  }
  required init?(coder: NSCoder) { fatalError() }
  override func layout() {
    super.layout()
    button.box(max(0, bounds.width - 25), 0, 23, bounds.height)
    if let textField { textField.frame.size.width = max(1, bounds.width - 33) }
  }
  private var text: String { textField?.currentEditor()?.string ?? textField?.stringValue ?? "" }
  private func apply(_ value: String) {
    guard let input = textField, superview != nil else { return }
    input.stringValue = value
    input.currentEditor()?.string = value
    NotificationCenter.default.post(name: NSControl.textDidChangeNotification, object: input)
  }
  @objc private func choose() {
    guard !choosing, let input = textField, input.window != nil else { return }
    choosing = true
    switch choices {
    case .list(let options, let multiple):
      let menu = NSMenu()
      let selected: Set<String> = multiple ? Set(text.components(separatedBy: ",")) : [text]
      for value in options {
        let item = CommandItem(value.isEmpty ? L("row.setEmpty") : value) { [weak self] in
          if multiple {
            var next = selected
            if !next.insert(value).inserted { next.remove(value) }
            self?.apply(options.filter(next.contains).joined(separator: ","))
          } else { self?.apply(value) }
        }
        if selected.contains(value) { item.state = .on }
        menu.addItem(item)
      }
      menu.popUp(positioning: nil, at: NSPoint(x: 0, y: bounds.maxY), in: self)
      choosing = false
      window?.makeFirstResponder(input)
    case .date(let type):
      let format = DateFormatter()
      format.locale = Locale(identifier: "en_US_POSIX")
      format.calendar = Calendar(identifier: .gregorian)
      // Treat database wall times as components. No implicit local DST adjustment.
      format.timeZone = TimeZone(secondsFromGMT: 0)
      format.dateFormat = type == .date ? "yyyy-MM-dd" : type == .time ? "HH:mm:ss" : "yyyy-MM-dd HH:mm:ss"
      let parts = text.components(separatedBy: ".")
      fraction = parts.count == 2 && parts[1].allSatisfy(\.isNumber) ? "." + parts[1] : ""
      formatter = format
      let date = NSDatePicker()
      date.datePickerStyle = .textFieldAndStepper
      date.datePickerElements = type == .date ? [.yearMonthDay] : type == .time ? [.hourMinuteSecond]
        : [.yearMonthDay, .hourMinuteSecond]
      date.calendar = format.calendar
      date.timeZone = format.timeZone
      date.dateValue = format.date(from: parts[0]) ?? Date().addingTimeInterval(
        TimeInterval(TimeZone.current.secondsFromGMT()))
      date.sizeToFit()
      let width = max(210, date.frame.width + 28)
      let root = NSView(frame: NSRect(x: 0, y: 0, width: width, height: date.frame.height + 64))
      date.frame.origin = NSPoint(x: 14, y: 50)
      let ok = NSButton(title: L("ui.ok"), target: self, action: #selector(acceptDate))
      ok.useLocalKey("\r")
      ok.box(width - 94, 10, 80, 28)
      let cancel = NSButton(title: L("ui.cancel"), target: self, action: #selector(dismissDate))
      cancel.useLocalKey("\u{1b}")
      cancel.box(width - 182, 10, 80, 28)
      [date, ok, cancel].forEach(root.addSubview)
      let controller = NSViewController()
      controller.view = root
      let pop = NSPopover()
      pop.behavior = .transient
      pop.delegate = self
      pop.contentViewController = controller
      calendar = pop
      picker = date
      pop.show(relativeTo: button.bounds, of: button, preferredEdge: .maxY)
    }
  }
  @objc private func acceptDate() {
    if let picker, let formatter { apply(formatter.string(from: picker.dateValue) + fraction) }
    dismissDate()
  }
  @objc func dismissDate() { calendar?.performClose(nil) }
  func popoverDidClose(_ notification: Notification) {
    choosing = false
    calendar = nil
    picker = nil
    if let input = textField, let window, window.isKeyWindow { window.makeFirstResponder(input) }
  }
}
