import ReactMarkdown from 'react-markdown'

/** Render the model's transcription as a document, without interpreting raw HTML. */
export default function HandTranscript({ text }: { text: string }) {
  return (
    <div className="serif space-y-3 text-[17px] leading-[1.8]" style={{ color: 'var(--text)' }}>
      <ReactMarkdown components={{
        h1: ({ children }) => <h1 className="text-2xl font-semibold">{children}</h1>,
        h2: ({ children }) => <h2 className="text-xl font-semibold">{children}</h2>,
        h3: ({ children }) => <h3 className="text-lg font-semibold">{children}</h3>,
        p: ({ children }) => <p>{children}</p>,
        ul: ({ children }) => <ul className="ml-5 list-disc space-y-1">{children}</ul>,
        ol: ({ children }) => <ol className="ml-5 list-decimal space-y-1">{children}</ol>,
      }}>{text}</ReactMarkdown>
    </div>
  )
}
