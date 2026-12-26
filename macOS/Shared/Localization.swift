import Foundation

struct LanguagePack: Decodable {
  let locale: String
  let nativeName: String
  let strings: [String: String]
  static func load(from root: URL) -> [LanguagePack] {
    let files =
      (try? FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil))
      ?? []
    return files.filter { $0.pathExtension == "json" }.compactMap { url -> LanguagePack? in
      guard let data = try? Data(contentsOf: url),
        let p = try? JSONDecoder().decode(LanguagePack.self, from: data),
        p.locale == url.deletingPathExtension().lastPathComponent,
        p.locale.range(of: "^[a-z]{2,3}(-[A-Za-z0-9]{2,8})*$", options: .regularExpression) != nil,
        !p.nativeName.isEmpty
      else { return nil }
      return p
    }.sorted { $0.locale < $1.locale }
  }
  static func choose(_ requested: [String], from packs: [LanguagePack]) -> LanguagePack? {
    for tag in requested {
      var parts = tag.replacingOccurrences(of: "_", with: "-").split(separator: "-")
      while !parts.isEmpty {
        let target = parts.joined(separator: "-")
        if let match = packs.first(where: {
          $0.locale.caseInsensitiveCompare(target) == .orderedSame
        }) {
          return match
        }
        parts.removeLast()
      }
      if tag.lowercased().hasPrefix("zh"), let zh = packs.first(where: { $0.locale == "zh-Hans" }) {
        return zh
      }
    }
    return packs.first(where: { $0.locale == "en" }) ?? packs.first
  }
  func text(_ key: String, args: [String: String] = [:], base: LanguagePack?) -> String {
    let template = strings[key].flatMap { $0.isEmpty ? nil : $0 } ?? base?.strings[key] ?? key
    guard !args.isEmpty else { return template }
    let matches = Language.interpolation.matches(
      in: template, range: NSRange(location: 0, length: (template as NSString).length))
    guard !matches.isEmpty else { return template }
    let output = NSMutableString(string: template)
    for m in matches.reversed() {
      let parameter = (template as NSString).substring(with: m.range(at: 1))
      if let v = args[parameter] { output.replaceCharacters(in: m.range, with: v) }
    }
    return output as String
  }
}
enum Language {
  static let interpolation = try! NSRegularExpression(pattern: #"\{([a-zA-Z_][a-zA-Z_0-9]*)\}"#)
  static let packs = LanguagePack.load(
    from: (Bundle.main.resourceURL ?? Bundle.main.bundleURL).appendingPathComponent("locales"))
  static let chosen =
    ProcessInfo.processInfo.environment["SQLPIER_LANGUAGE"] ?? UserDefaults.standard.string(
      forKey: "language") ?? "system"
  static let base = packs.first(where: { $0.locale == "en" })
  static let current =
    LanguagePack.choose(chosen == "system" ? Locale.preferredLanguages : [chosen], from: packs)
    ?? LanguagePack(locale: "en", nativeName: "English", strings: [:])
}
func L(_ key: String, _ args: [String: String] = [:]) -> String {
  Language.current.text(key, args: args, base: Language.base)
}
func displayError(_ e: String) -> String {
  if let key = serviceKeys[e] { return L(key) }
  if let split = e.range(of: ": ") {
    let prefix = String(e[..<split.lowerBound])
    // Preserve the document address while translating only known errors.
    if prefix.range(of: #"^(connections|folders)\[[0-9]+\]$"#, options:.regularExpression) != nil {
      let tail = String(e[split.upperBound...])
      if let key = serviceKeys[tail] { return prefix + " · " + L(key) }
      if let colon = tail.range(of: ": "), let key = serviceKeys[String(tail[..<colon.lowerBound])] {
        return prefix + " · " + L(key)
      }
    }
  }
  if e.hasPrefix("Invalid JSON or field at line ") {
    let numbers = e.split(whereSeparator: { !$0.isNumber })
    if numbers.count == 2 {
      return L("transfer.badJSON",["line":String(numbers[0]),"column":String(numbers[1])])
    }
  }
  if let split = e.range(of: ": "), let key = serviceKeys[String(e[..<split.lowerBound])] {
    return L(key) + ": " + String(e[split.upperBound...])
  }
  if e.hasPrefix("缺少 ") { return L("server.missing", ["k": String(e.dropFirst(3))]) }
  let prefix = "已停止，之前已执行 "
  if e.hasPrefix(prefix), e.hasSuffix(" 条"), let count = Int(e.dropFirst(prefix.count).dropLast(2))
  {
    return L("server.stopped", ["i": String(count)])
  }
  return e
}
let environmentNames = ["Local", "Development", "Testing", "Staging", "Production"]
let loadingModes = ["Auto", "Manual"]
func profileLabel(_ s: String) -> String {
  switch s {
  case "Development": return L("profile.development")
  case "Local": return L("profile.local")
  case "Testing": return L("profile.testing")
  case "Staging": return L("profile.staging")
  case "Production": return L("profile.production")
  case "Auto": return L("profile.auto")
  case "Manual": return L("profile.manual")
  default: return s
  }
}
