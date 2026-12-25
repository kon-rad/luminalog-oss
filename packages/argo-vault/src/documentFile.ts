import { concat, fromUtf8, utf8 } from './bytes.ts'
import { FormatError } from './errors.ts'

// Matches DocumentFile and UploadFileKind in the Swift client.
const magic = utf8('ARGODOC1')
export const documentExtensions = ['pdf', 'txt', 'md', 'rtf', 'doc', 'docx', 'ppt', 'pptx', 'xls', 'xlsx',
  'csv', 'pages', 'numbers', 'key', 'odt', 'ods', 'odp', 'epub']

function validate(name: string) {
  const dot = name.lastIndexOf('.')
  if (dot <= 0 || !documentExtensions.includes(name.slice(dot + 1).toLowerCase()) ||
      /[\\/\x00-\x1f]/.test(name) || utf8(name).length + magic.length >= 1024)
    throw new FormatError('Invalid document filename')
}

export function packDocument(name: string, bytes: Uint8Array) {
  validate(name)
  return concat([magic, utf8(name), new Uint8Array(1), bytes])
}

export function unpackDocument(bytes: Uint8Array) {
  const end = bytes.subarray(0, 1024).indexOf(0)
  if (end <= magic.length || !magic.every((byte, i) => bytes[i] === byte))
    throw new FormatError('Invalid document header')
  const name = fromUtf8(bytes.subarray(magic.length, end))
  validate(name)
  return { name, data: bytes.subarray(end + 1) }
}
