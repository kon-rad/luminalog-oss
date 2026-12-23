/** A receipt for the authenticated caller, built from the messages supplied to inference. */
export function promptDetails(
  messages: Array<{ role: string; content: string }>,
  context?: { retrieved?: string; memory?: string; focal?: string; today?: string; threads?: string },
  toolCalls: { name: string; query: string; result: string }[] = [],
) {
  return {
    toolCalls,
    systemPrompt: messages[0].content,
    messages: messages.slice(1),
    context: [
      { title: 'Retrieved journal and conversation excerpts', content: context?.retrieved },
      { title: 'Remembered facts', content: context?.memory },
      { title: 'Linked journal entry', content: context?.focal },
      { title: 'Recent journal entries', content: context?.today },
      { title: 'Recent threads', content: context?.threads },
    ].filter(section => section.content),
  }
}


/** Some gateways return a resolved model id only after the first streaming frame. */
export function promptReceiptWriter(
  write: (frame: string) => void, details: ReturnType<typeof promptDetails>, requestedTextModelID: string,
) {
  let reportedTextModelID: string | undefined
  let sent = false
  return (reported?: unknown) => {
    const next = typeof reported === 'string' && reported.trim() ? reported.trim() : reportedTextModelID
    if (sent && next === reportedTextModelID) return
    reportedTextModelID = next
    sent = true
    const receipt = { ...details, textModelID: next ?? requestedTextModelID, requestedTextModelID, reportedTextModelID }
    write(`data: ${JSON.stringify({ promptDetails: receipt })}\n\n`)
  }
}
