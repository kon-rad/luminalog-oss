import { vaultCatalog, accountBackend, isLocalModelConversation, vaultConversation } from './vault/accountBackend'

/** Temporary turns have no parent record. Reserve a separate UUID namespace
 * and reject collisions, deleted vault records and any unresolved backend. */
export async function permitsTemporaryCompanion(uid: string, id: string, persona: unknown): Promise<boolean> {
  if (!uid || typeof persona !== 'string' || !/^[a-z0-9-]{1,80}$/.test(persona) ||
      !/^temporary-companion-[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/.test(id)) return false
  try {
    if (await accountBackend(uid) === 'vault') {
      const catalog = await vaultCatalog()
      return !!catalog && (await catalog.getItems(uid, [id])).length === 0
    }
    return false
  } catch { return false }
}

/** Bind hosted processing to a live conversation in this owner's vault. */
export async function hostedConversationBinding(uid: string, chatId: string): Promise<string | undefined> {
  if (!uid || typeof chatId !== 'string' || !chatId || chatId.includes('/')) return undefined
  let backend: 'firestore' | 'vault'
  try {
    backend = await accountBackend(uid)
  } catch (err) {
    console.error('[hostedConversation] catalog unavailable, refusing:', (err as any)?.name ?? 'Error')
    return undefined
  }
  if (backend === 'vault') {
    try {
      const item = await vaultConversation(uid, chatId)
      if (!item || isLocalModelConversation(item)) return undefined
      return `vault:${item.createdAtMs}`
    } catch (err) {
      console.error('[hostedConversation] catalog read failed, refusing:', (err as any)?.name ?? 'Error')
      return undefined
    }
  }
  return undefined
}

export async function permitsHostedConversation(uid: string, chatId: string): Promise<boolean> {
  return (await hostedConversationBinding(uid, chatId)) !== undefined
}
