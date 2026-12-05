import { describe, expect, it } from 'vitest'
import { renderToStaticMarkup } from 'react-dom/server'
import HandTranscript from './HandTranscript'

describe('HandTranscript', () => {
  it('shows page structure and does not execute embedded HTML', () => {
    const html = renderToStaticMarkup(
      <HandTranscript text={'# Field notes\n\n- First point\n  - Nested note\n\nNext paragraph.\n\n<script>alert(1)</script>'} />,
    )
    expect(html).toContain('<h1')
    expect(html).toContain('Nested note')
    expect(html).toContain('<ul')
    expect(html).toContain('Next paragraph.')
    expect(html).not.toContain('<script>')
  })
})
