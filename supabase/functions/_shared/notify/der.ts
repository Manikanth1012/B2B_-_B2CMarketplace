/* Just enough DER to verify provider signatures with Web Crypto: an ECDSA
   signature from DER to the raw r||s Web Crypto takes, a PEM to its bytes,
   and the public key (SubjectPublicKeyInfo) out of an X.509 certificate. */
import { fromBase64 } from '../crypto.ts'

interface Tlv { tag: number; start: number; body: number; end: number }

export function readTlv(b: Uint8Array, i: number): Tlv {
  if (i + 2 > b.length) throw new Error('DER: truncated')
  const tag = b[i]
  let len = b[i + 1]
  let body = i + 2
  if (len & 0x80) {
    const n = len & 0x7f
    if (n === 0 || n > 4) throw new Error('DER: bad length')
    len = 0
    for (let k = 0; k < n; k++) len = len * 256 + b[body + k]
    body += n
  }
  const end = body + len
  if (end > b.length) throw new Error('DER: truncated')
  return { tag, start: i, body, end }
}

export function pemToDer(pem: string): Uint8Array {
  return fromBase64(pem.replace(/-----(BEGIN|END)[^-]+-----/g, ''))
}

/** The SubjectPublicKeyInfo of a certificate, as Web Crypto imports with 'spki'. */
export function spkiOfCertificate(der: Uint8Array): Uint8Array {
  const cert = readTlv(der, 0)
  const tbs = readTlv(der, cert.body)
  let p = tbs.body
  const first = readTlv(der, p)
  if (first.tag === 0xa0) p = first.end            // [0] version
  for (let k = 0; k < 5; k++) p = readTlv(der, p).end // serial, signature, issuer, validity, subject
  const spki = readTlv(der, p)
  if (spki.tag !== 0x30) throw new Error('DER: no public key')
  return der.slice(spki.start, spki.end)
}

/** ECDSA DER (SEQUENCE of two INTEGERs) to the fixed-length r||s Web Crypto verifies. */
export function ecdsaDerToRaw(der: Uint8Array, size = 32): Uint8Array {
  const seq = readTlv(der, 0)
  const r = readTlv(der, seq.body)
  const s = readTlv(der, r.end)
  const out = new Uint8Array(size * 2)
  const put = (t: Tlv, at: number) => {
    let v = der.slice(t.body, t.end)
    while (v.length > size && v[0] === 0) v = v.slice(1)
    if (v.length > size) throw new Error('DER: integer too long')
    out.set(v, at + size - v.length)
  }
  put(r, 0)
  put(s, size)
  return out
}
