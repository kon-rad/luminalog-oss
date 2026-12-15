// Item ID order as the catalog applies it: the byte order of the UTF-8
// encoding (the "C" collation), not the UTF-16 order of JavaScript strings.

const encoder = new TextEncoder()

export function compareIds(a: string, b: string): number {
  if (a === b) return 0
  const x = encoder.encode(a)
  const y = encoder.encode(b)
  const length = Math.min(x.length, y.length)
  for (let i = 0; i < length; i++) {
    if (x[i] !== y[i]) return x[i]! - y[i]!
  }
  return x.length - y.length
}
