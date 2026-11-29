import { renderToStaticMarkup } from 'react-dom/server'
import { describe, expect, it } from 'vitest'
import type { TextField } from './editModel'
import { PageTextField } from './PageTextField'

const html = (text: TextField, busy = false) => renderToStaticMarkup(<PageTextField id="f" text={text} busy={busy} onChange={() => {}} invalid={{}} />)

describe('the page text of the Edit form', () => {
  it('is a labelled text field holding the page text', () => {
    const h = html({ status: 'ready', was: 'One.', value: 'One.\n\nTwo.' })
    expect(h).toContain('<label for="f-text">Page text</label>')
    expect(h).toContain('id="f-text"')
    expect(h).toContain('One.\n\nTwo.</textarea>')
    expect(h).toContain('is not part of this text.')
  })
  it('stays focusable while the form saves: read only and aria-disabled, never native disabled', () => {
    const h = html({ status: 'ready', was: '', value: '' }, true)
    expect(h).toContain('aria-disabled="true"')
    expect(h).toContain('readOnly')
    expect(h).not.toContain(' disabled')
  })
  it('says why there is no field: reading, the reason of the server, or the failure', () => {
    expect(html({ status: 'loading' })).toContain('Reading the text from OneNote')
    expect(html({ status: 'fixed', reason: 'ObsidiNote writes the text of a meeting page itself.' })).toContain('writes the text of a meeting page itself')
    const failed = html({ status: 'failed', message: 'OneNote is not running.' })
    expect(failed).toContain('could not be read')
    expect(failed).toContain('OneNote is not running.')
    for (const h of [html({ status: 'loading' }), failed]) expect(h).not.toContain('<textarea')
  })
  it('shows nothing for a source without a text loader', () => {
    expect(html({ status: 'fixed', reason: '' })).toBe('')
  })
})
