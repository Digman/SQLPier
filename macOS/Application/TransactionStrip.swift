import AppKit

/// Live controls belong to a query tab, including when two sessions share a profile.
final class TransactionStrip: NSView {
  private weak var pane: QueryPane?
  private var mode: SessionCloseRisk.Status?
  private let caption = label("", InterfaceType.caption, .medium)
  private let indicator = label("●", 8, .semibold)
  private lazy var commit = Button(
    L("transaction.commit"), tip: L("classic.commit"), shortcut: "classic.commit"
  ) { [weak self] in self?.send("COMMIT") }
  private lazy var rollback = Button(
    L("transaction.rollback"), tip: L("classic.rollback"), shortcut: "classic.rollback"
  ) { [weak self] in self?.send("ROLLBACK") }
  private(set) var preferredWidth: CGFloat = 0

  init() {
    super.init(frame: .zero)
    isHidden = true
    add(indicator, caption, commit, rollback)
    for button in [commit, rollback] {
      button.font = .systemFont(ofSize: InterfaceType.caption, weight: .medium)
    }
    indicator.textColor = .systemOrange
  }

  required init?(coder: NSCoder) { fatalError() }

  private var canFinish: Bool {
    guard let pane, pane.closeRisk.status == .active, !pane.lease.isEmpty else { return false }
    return pane.workspace?.owner?.transactionTarget === pane
  }

  private func send(_ sql: String) {
    guard canFinish else { return }
    pane?.workspace?.owner?.transaction(sql)
  }

  /// Return true only when the neighboring footer fields must move.
  func update(_ tab: QueryPane?) -> Bool {
    pane = tab
    let next: SessionCloseRisk.Status?
    if let tab, !tab.sessionLost && !tab.closedSession {
      next = tab.missingReceipt || tab.statusUnknown ? .unknown : tab.closeRisk.status
    } else {
      next = nil
    }
    let actions = next == .active && tab?.profile.flag("readonly") == false
    let enabled = actions && canFinish
    commit.isEnabled = enabled
    rollback.isEnabled = enabled
    guard next != mode || commit.isHidden == actions else { return false }
    mode = next
    commit.isHidden = !actions
    rollback.isHidden = !actions
    isHidden = next == nil
    preferredWidth = 0
    switch next {
    case .automatic: caption.stringValue = L("transaction.automatic")
    case .manual: caption.stringValue = L("transaction.manual")
    case .active: caption.stringValue = L("transaction.active")
    case .unknown: caption.stringValue = L("transaction.unknown")
    case nil: return true
    }
    let marked = next == .active || next == .unknown
    indicator.isHidden = !marked
    caption.textColor = marked ? Design.text : Design.muted
    caption.toolTip = caption.stringValue
    indicator.box(0, 3, 11, 16)
    caption.sizeToFit()
    caption.box(marked ? 13 : 0, 2, caption.frame.width, 18)
    preferredWidth = caption.frame.maxX + 5
    if actions {
      for button in [commit, rollback] {
        button.box(preferredWidth, 1, button.intrinsicContentSize.width, 20)
        preferredWidth = button.frame.maxX + 3
      }
    }
    return true
  }
}
