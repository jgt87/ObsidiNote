// The Edit form's "Page text" (D-126): the text ObsidiNote wrote on the page, as Markdown. It is read
// from OneNote when the form opens and kept in memory only. A page whose text ObsidiNote builds
// itself (a meeting, a Journal day, a link's summary), or a text Markdown cannot keep (a picture, a
// file), is not offered: the reason stands in the field's place. The server checks everything again.

import { useEffect, useState } from 'react'
import { unavailable } from '../components/disabledGuard'
import type { PageText, TextField } from './editModel'

export type LoadPageText = (pageId: string, signal: AbortSignal) => Promise<PageText>

/** The text field's state for one page: loading, then the text, the reason it is fixed, or the
 *  failure. Without a loader (a source that cannot be written) it stays fixed and says nothing. */
export function usePageText(pageId: string, load: LoadPageText | undefined): [TextField, (value: string) => void] {
  const [text, setText] = useState<TextField>(load ? { status: 'loading' } : { status: 'fixed', reason: '' })
  useEffect(() => {
    if (!load) return
    // An answer for a page that is no longer edited is dropped.
    const ctl = new AbortController()
    let live = true
    setText({ status: 'loading' })
    load(pageId, ctl.signal).then(
      (r) => live && setText(r.editable ? { status: 'ready', was: r.markdown, value: r.markdown } : { status: 'fixed', reason: r.reason }),
      (e: unknown) => live && setText({ status: 'failed', message: e instanceof Error && e.message ? e.message : 'ObsidiNote did not answer.' }),
    )
    return () => {
      live = false
      ctl.abort()
    }
  }, [pageId, load])
  return [text, (value) => setText((t) => (t.status === 'ready' ? { ...t, value } : t))]
}

interface Props {
  id: string
  text: TextField
  busy: boolean
  onChange: (value: string) => void
  /** aria-invalid and aria-describedby when the form's message is about this field. */
  invalid: Record<string, unknown>
}

const WHY: Record<Exclude<TextField['status'], 'ready'>, (t: TextField) => string> = {
  loading: () => 'Reading the text from OneNote…',
  failed: (t) => `The text could not be read, so it cannot be changed here now. ${t.status === 'failed' ? t.message : ''}`.trim(),
  fixed: (t) => (t.status === 'fixed' ? t.reason : ''),
}

/** The label and the field (two cells of the form's grid), or the line that says why there is none. */
export function PageTextField({ id, text, busy, onChange, invalid }: Props) {
  if (text.status !== 'ready') {
    const why = WHY[text.status](text)
    if (!why) return null
    return (
      <>
        <span className="kg-edit__label">Page text</span>
        {/* Mounted with its text on purpose: a status the person reads in place, not an alert. */}
        <p className="kg-edit__hint kg-edit__fixed">{why}</p>
      </>
    )
  }
  return (
    <>
      <label htmlFor={`${id}-text`}>Page text</label>
      <div>
        <textarea id={`${id}-text`} className="field kg-edit__area kg-edit__text" rows={10} spellCheck value={text.value} onChange={(e) => !busy && onChange(e.target.value)} {...unavailable(busy)} readOnly={busy} {...invalid} />
        <p className="kg-edit__hint">
          Markdown: # heading, - list, **bold**, [words](address). A backslash before * _ [ ] keeps it as typed. Colour and highlight set in OneNote are not kept. “Your notes” is not part of this text.
        </p>
      </div>
    </>
  )
}
