import CryptoKit
import Foundation

/// Sparkle signs each update archive with EdDSA (ed25519); these helpers check
/// the public key format and verify an archive signature before Sparkle does.
public enum UpdateSignature {
    public static func isValidPublicKey(_ base64: String) -> Bool {
        guard let data = Data(base64Encoded: base64) else { return false }
        return data.count == 32
    }

    public static func isValidSignature(_ base64: String) -> Bool {
        guard let data = Data(base64Encoded: base64) else { return false }
        return data.count == 64
    }

    public static func verify(
        signature base64Signature: String,
        for data: Data,
        publicKey base64Key: String
    ) -> Bool {
        guard let keyData = Data(base64Encoded: base64Key),
              let signatureData = Data(base64Encoded: base64Signature),
              let key = try? Curve25519.Signing.PublicKey(rawRepresentation: keyData)
        else {
            return false
        }
        return key.isValidSignature(signatureData, for: data)
    }
}
