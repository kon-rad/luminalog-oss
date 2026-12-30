import { lstat, readdir, readFile } from 'node:fs/promises'
import { join } from 'node:path'
import { verifyReadable } from '../src/readable.ts'

async function verify(root: string) {
  if (!root || !(await lstat(root)).isDirectory()) throw new Error()
  const paths: string[] = []
  async function visit(prefix: string) {
    for (const f of await readdir(join(root, prefix), { withFileTypes: true })) {
      if (f.isSymbolicLink()) throw new Error()
      if (f.name === '.DS_Store' || f.name.startsWith('._') || f.name === '__MACOSX') continue
      if (f.isFile()) paths.push(prefix + f.name)
      else if (!prefix && f.isDirectory() && ['entries','conversations','assets'].includes(f.name))
        await visit(f.name + '/')
      else throw new Error()
    }
  }
  await visit('')
  const result = await verifyReadable({ paths, async read(p) {
    if (!paths.includes(p)) throw new Error()
    return new Uint8Array(await readFile(join(root,p)))
  } })
  console.log(JSON.stringify({ entries: result.entries, conversations: result.conversations,
    messages: result.messages, assets: result.assets.size, records: result.records.length, omissions: result.missing.length }))
}

verify(process.argv[2] ?? '').catch(() => {
  console.error('Verification failed. Choose an extracted, readable Argo folder with its receipt and all available media.')
  process.exitCode = 1
})
