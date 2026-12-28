import CryptoKit
import Foundation

// Verify with the public key actually shipped in the app, independently of the signing tool.
let args = CommandLine.arguments
guard args.count == 4, let publicKey = Data(base64Encoded: args[1]),
  let signature = Data(base64Encoded: args[2]),
  let key = try? Curve25519.Signing.PublicKey(rawRepresentation: publicKey),
  let image = try? Data(contentsOf: URL(fileURLWithPath: args[3]), options: .mappedIfSafe),
  key.isValidSignature(signature, for: image)
else {
  FileHandle.standardError.write(Data("Signature does not match the app's SUPublicEDKey\n".utf8))
  exit(1)
}
