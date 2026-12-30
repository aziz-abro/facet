import CryptoKit
import Foundation

@_cdecl("facet_aes_gcm_128")
public func facetAesGcm128(
  _ encrypt: Bool,
  _ keyPtr: UnsafePointer<UInt8>, _ keyLen: Int,
  _ ivPtr: UnsafePointer<UInt8>, _ ivLen: Int,
  _ inPtr: UnsafePointer<UInt8>?, _ inLen: Int,
  _ aadPtr: UnsafePointer<UInt8>?, _ aadLen: Int,
  _ outPtr: UnsafeMutablePointer<UInt8>?
) -> Int32 {
  guard keyLen == 16 || keyLen == 24 || keyLen == 32, ivLen >= 12 else { return 0 }
  let key = SymmetricKey(data: Data(bytes: keyPtr, count: keyLen))
  let aad = (aadPtr != nil && aadLen > 0) ? Data(bytes: aadPtr!, count: aadLen) : Data()
  do {
    let nonce = try AES.GCM.Nonce(data: Data(bytes: ivPtr, count: ivLen))
    if encrypt {
      let msg = (inPtr != nil && inLen > 0) ? Data(bytes: inPtr!, count: inLen) : Data()
      let box = try AES.GCM.seal(msg, using: key, nonce: nonce, authenticating: aad)
      guard let outPtr else { return 0 }
      if inLen > 0 { box.ciphertext.copyBytes(to: outPtr, count: inLen) }
      box.tag.copyBytes(to: outPtr.advanced(by: inLen), count: 16)
      return 1
    } else {
      guard inLen >= 16, let inPtr else { return 0 }
      let ctLen = inLen - 16
      let ct = ctLen > 0 ? Data(bytes: inPtr, count: ctLen) : Data()
      let tag = Data(bytes: inPtr.advanced(by: ctLen), count: 16)
      let box = try AES.GCM.SealedBox(nonce: nonce, ciphertext: ct, tag: tag)
      let pt = try AES.GCM.open(box, using: key, authenticating: aad)
      if ctLen > 0, let outPtr { pt.copyBytes(to: outPtr, count: ctLen) }
      return 1
    }
  } catch {
    return 0
  }
}
