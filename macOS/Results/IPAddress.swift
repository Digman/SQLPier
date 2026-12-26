import Darwin
import Foundation

/// 仅解析地址字面量，不解析主机名，不做 DNS 查询。整数按 INET_ATON 的网络字节序解释。
struct PreviewIP {
  let bytes: [UInt8]
  let display: String
  var version: Int { bytes.count == 4 ? 4 : 6 }

  init?(_ raw: String, column: String, type: String) {
    guard (1...45).contains(raw.utf8.count), raw.utf8.allSatisfy({
      (48...57).contains($0) || (65...70).contains($0) || (97...102).contains($0) || $0 == 46 || $0 == 58
    }) else { return nil }
    if raw.contains(":") {
      var value = in6_addr()
      guard inet_pton(AF_INET6, raw, &value) == 1 else { return nil }
      bytes = withUnsafeBytes(of: value) { Array($0) }
      display = raw
    } else if raw.contains(".") {
      let name = (column.split(separator: ".").last ?? "").lowercased()
      let tokens = name.split(whereSeparator: { !$0.isLetter })
      if FieldIcon.type(type) != .network, !Self.matches(column),
        name.hasSuffix("version") || column.hasSuffix("Ver") || name.hasSuffix("版本") || name.hasSuffix("版本号")
          || tokens.contains("version") || ["ver", "build", "release"].contains(tokens.last ?? "") { return nil }
      var value = in_addr()
      guard inet_pton(AF_INET, raw, &value) == 1 else { return nil }
      bytes = withUnsafeBytes(of: value) { Array($0) }
      display = raw
    } else {
      guard raw.utf8.count <= 10, raw.utf8.allSatisfy({ (48...57).contains($0) }),
        let number = UInt32(raw), String(number) == raw,
        Self.matches(column) || FieldIcon.type(type) == .network else { return nil }
      bytes = withUnsafeBytes(of: number.bigEndian) { Array($0) }
      display = raw + " → " + bytes.map(String.init).joined(separator: ".")
    }
  }

  private static func matches(_ column: String) -> Bool {
    let name = String(column.split(separator: ".").last ?? "")
    let lower = name.lowercased()
    return ["ip", "ipv4", "ipaddr", "ip_address", "ipaddress", "ip_addr"].contains {
      lower == $0 || lower.hasSuffix("_" + $0)
    } || ["Ip", "IP", "IPv4", "IpAddress", "IPAddress", "IpAddr", "IPAddr"].contains { suffix in
      name.hasSuffix(suffix) && name.dropLast(suffix.count).last?.isLowercase == true
    } || ["loginip", "registerip", "clientip", "lastip", "remoteaddr"].contains(lower)
  }

  /// IPv4 映射地址按其嵌入的 IPv4 查找，展示保留原有的 IPv6 写法。
  var lookupBytes: [UInt8] {
    if version == 6 && bytes.prefix(10).allSatisfy({ $0 == 0 }) && bytes[10] == 255 && bytes[11] == 255 {
      return Array(bytes.suffix(4))
    }
    return bytes
  }

  static func special(_ ip: [UInt8]) -> String? {
    let a = ip[0], b = ip[1]
    if ip.count == 4 {
      switch (a, b) {
      case (127, _): return L("ip.loopback")
      case (10, _), (172, 16...31), (192, 168): return L("ip.private")
      case (169, 254): return L("ip.linkLocal")
      case (100, 64...127): return L("ip.shared")
      case (224...239, _): return L("ip.multicast")
      case (0, _), (240...255, _), (198, 18...19): return L("ip.reserved")
      default:
        if ip.starts(with: [192, 0, 2]) || ip.starts(with: [198, 51, 100]) || ip.starts(with: [203, 0, 113]) {
          return L("ip.reserved")
        }
      }
    } else {
      if ip.dropLast().allSatisfy({ $0 == 0 }) {
        if ip.last == 1 { return L("ip.loopback") }
        if ip.last == 0 { return L("ip.reserved") }
      }
      if a & 0xfe == 0xfc { return L("ip.private") }
      if a == 0xfe && b & 0xc0 == 0x80 { return L("ip.linkLocal") }
      if a == 0xff { return L("ip.multicast") }
      if ip.starts(with: [0x20, 0x01, 0x0d, 0xb8]) { return L("ip.reserved") }
    }
    return nil
  }
}
