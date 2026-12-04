/** A receipt for the authenticated caller, built from the messages supplied to inference. */
export function promptDetails(
  messages: Array<{ role: string; content: string }>,
  context?: { retrieved?: string; memory?: string; focal?: string; today?: string; threads?: string },
) {
  return {
    systemPrompt: messages[0].content,
    messages: messages.slice(1),
    context: [
      { title: 'Retrieved journal entries and conversations', content: context?.retrieved },
      { title: 'Remembered facts', content: context?.memory },
      { title: 'Linked journal entry', content: context?.focal },
      { title: 'Today’s entries', content: context?.today },
      { title: 'Recent threads', content: context?.threads },
    ].filter(section => section.content),
  }
}
