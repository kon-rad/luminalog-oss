// TEMPORARY (vault migration runner). Delete with the rest of this folder.
//
// The vault packages are written against the browser library types. The API is
// compiled against the Node types only, which lack these two names. Both exist
// at run time in Node 20 and later.

export {}

declare global {
  type CryptoKey = import('node:crypto').webcrypto.CryptoKey
  interface RequestInit {
    cache?: string
  }
}
