'use client'

import { useParams } from 'next/navigation'
import ChatConversation from '../ChatConversation'

export default function ChatConversationPage() {
  const { chatId } = useParams<{ chatId: string }>()
  return <ChatConversation key={chatId} chatId={chatId} />
}
