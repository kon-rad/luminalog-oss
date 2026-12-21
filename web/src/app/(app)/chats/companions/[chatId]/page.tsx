'use client'

import { useParams } from 'next/navigation'
import { route } from '@/lib/data/runtime'
import { streamMessages, takeFreshTextChat } from '@/lib/data/chats'
import * as vaultChats from '@/lib/vault/repo/chats'
import { saveMessage, readHistory } from '@/lib/data/conversation'
import { useSession } from '@/lib/session/session-context'
import ChatConversation from '../../ChatConversation'

const store = {
  getChat: (id: string) => route(() => null, session => vaultChats.getChat(session, id)),
  streamMessages, takeFreshTextChat, saveMessage, readHistory,
}

export default function CompanionConversationPage() {
  const { chatId } = useParams<{ chatId: string }>()
  const { uid } = useSession()
  return uid ? <ChatConversation key={uid + ':' + chatId} chatId={chatId} store={store} /> : null
}
