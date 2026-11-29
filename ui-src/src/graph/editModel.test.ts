import { describe, expect, it } from 'vitest'
import { editProblem, editProblemAt, editRequest, formFor, linkChoices, moveNote, parseAliases, parseTopics, TEXT_MAX, textProblem, typeChoices, withText } from './editModel'
import { buildIndex } from './graphIndex'
import type { GraphModel, GraphPage } from './model'

// Invented example data only.
function page(id: string, title: string, extra: Partial<GraphPage> = {}): GraphPage {
  return {
    id, title, topicIds: [], bucket: 'Notes', section: 'Notes', tags: [], kind: 'concept', links: 0, linkedFrom: 0, weight: 0, isHub: false, sourceId: 'obsidinote', origin: '', unlinked: true, summary: '',
    onenoteUrl: '', modified: '', readOnly: false, aliases: [], site: '', archived: false, url: '', ...extra,
  }
}

const model: GraphModel = {
  source: { kind: 'vault', id: 'v1', name: 'V', readOnly: false, readOnlyReason: '' },
  topics: [{ id: 'Security', name: 'Security', path: 'Security', parent: null, pageCount: 1, subjects: '' }, { id: 'Security/Networking', name: 'Networking', path: 'Security / Networking', parent: 'Security', pageCount: 1, subjects: '' }],
  pages: [
    page('p1', 'Zero trust', { topicIds: ['Security/Networking'], aliases: ['ZT'], summary: 'Never trust.' }),
    page('p2', 'Proxy'),
    page('p3', 'Handbook', { kind: 'link-web', bucket: 'Web links', url: 'https://example.org/h' }),
    page('p4', 'Old idea', { archived: true }),
  ],
  edges: [{ from: 'p1', to: 'p2', strength: 2, kind: 'link', reason: 'uses' }],
  types: [
    { type: 'concept', bucket: 'Notes' }, { type: 'note', bucket: 'Notes' }, { type: 'howto', bucket: 'Notes' },
    { type: 'link-web', bucket: 'Web links' }, { type: 'meeting', bucket: 'Meetings' },
  ],
}
const index = buildIndex(model)
const p1 = model.pages[0]

describe('the edit form', () => {
  it('starts from the page as it is', () => {
    const f = formFor(index, p1)
    expect(f).toEqual({ title: 'Zero trust', type: 'concept', topics: 'Security / Networking', aliases: 'ZT', summary: 'Never trust.', url: '', origin: '', links: [{ target: 'p2', strength: 2, why: 'uses' }] })
  })
  it('sends where a page came from only when it changed, and never for a link page', () => {
    const before = formFor(index, p1)
    expect(editRequest(p1, 'v1', before, { ...before, origin: 'outlook' })).toEqual({ id: 'p1', vault: 'v1', origin: 'outlook' })
    expect(editRequest(p1, 'v1', before, before)).toBeNull()
    const link = model.pages[2]
    const lb = formFor(index, link)
    expect(editRequest(link, 'v1', lb, { ...lb, origin: 'teams' })).toBeNull()
  })
  it('offers every type that is not a link; a link page and an archived page keep their section', () => {
    expect(typeChoices(model, p1)).toEqual(['concept', 'note', 'howto', 'meeting'])
    expect(typeChoices(model, model.pages[3])).toEqual(['concept', 'note', 'howto'])
    expect(moveNote(model, p1, 'meeting')).toBe('Saving moves the page to Meetings. Its links and your notes stay.')
    expect(moveNote(model, p1, 'note')).toBe('')
    expect(typeChoices(model, model.pages[2])).toEqual(['link-web'])
    expect(typeChoices({ ...model, types: undefined }, p1)).toEqual(['concept'])
  })
  it('offers link targets that are not linked yet, not the page itself, not archived', () => {
    expect(linkChoices(index, p1, formFor(index, p1).links).map((p) => p.id)).toEqual(['p3'])
  })
  it('reads topics per line and aliases per comma, without blanks or doubles', () => {
    expect(parseTopics(' Security / Networking \n\nProjects/ Portal\nSecurity/Networking')).toEqual(['Security/Networking', 'Projects/Portal'])
    expect(parseAliases('ZT, ,Zero trust, ZT')).toEqual(['ZT', 'Zero trust'])
  })
})

describe('the edit request', () => {
  it('carries only what changed', () => {
    const before = formFor(index, p1)
    expect(editRequest(p1, 'v1', before, before)).toBeNull()
    expect(editRequest(p1, 'v1', before, { ...before, title: ' Zero trust ' })).toBeNull()
    expect(editRequest(p1, 'v1', before, { ...before, title: 'Zero-trust networking', aliases: 'ZT, ZTN' })).toEqual({ id: 'p1', vault: 'v1', title: 'Zero-trust networking', aliases: ['ZT', 'ZTN'] })
    expect(editRequest(p1, 'v1', before, { ...before, links: [] })).toEqual({ id: 'p1', vault: 'v1', links: [] })
    expect(editRequest(p1, 'v1', before, { ...before, links: [{ target: 'p2', strength: 3, why: ' uses ' }] })).toEqual({ id: 'p1', vault: 'v1', links: [{ target: 'p2', strength: 3, why: 'uses' }] })
    expect(editRequest(p1, 'v1', before, { ...before, topics: 'Security' })).toEqual({ id: 'p1', vault: 'v1', topics: ['Security'] })
  })
  it('sends an address only for a link page', () => {
    const lp = model.pages[2]
    const before = formFor(index, lp)
    expect(editRequest(lp, 'v1', before, { ...before, url: 'https://example.org/h2' })).toEqual({ id: 'p3', vault: 'v1', url: 'https://example.org/h2' })
    expect(editRequest(p1, 'v1', formFor(index, p1), { ...formFor(index, p1), url: 'https://x.example' })).toBeNull()
  })
  it('names what is wrong before sending', () => {
    const f = formFor(index, p1)
    expect(editProblem(f, false)).toBe('')
    expect(editProblem({ ...f, title: '  ' }, false)).toMatch(/empty/)
    expect(editProblem({ ...f, url: 'javascript:x' }, true)).toMatch(/http/)
    expect(editProblem({ ...f, summary: 'x'.repeat(2001) }, false)).toMatch(/2,000/)
  })
  it('names the field a problem is about, the first in the form order, so the form marks and focuses it', () => {
    const f = formFor(index, p1)
    expect(editProblemAt(f, false)).toBeNull()
    expect(editProblemAt({ ...f, title: '', summary: 'x'.repeat(2001) }, false)?.field).toEqual({ name: 'title' })
    expect(editProblemAt({ ...f, url: 'ftp://x' }, true)?.field).toEqual({ name: 'url' })
    expect(editProblemAt({ ...f, summary: 'x'.repeat(2001) }, false)?.field).toEqual({ name: 'summary' })
    const links = [{ target: 'a', strength: 2 as const, why: 'ok' }, { target: 'b', strength: 2 as const, why: 'y'.repeat(301) }]
    expect(editProblemAt({ ...f, links }, false)?.field).toEqual({ name: 'why', link: 1 })
    // A long title is refused on Save, not cut off by the field (no maxLength on it any more).
    expect(editProblemAt({ ...f, title: 't'.repeat(201) }, false)?.text).toMatch(/200 characters/)
  })
})

describe('the page text in the edit form (D-126)', () => {
  const ready = (was: string, value: string) => ({ status: 'ready' as const, was, value })
  it('adds the text, and the text the form opened with, only when it was read and changed', () => {
    expect(withText(null, p1, 'v1', ready('One.', 'One.\n\nTwo.'))).toEqual({ id: 'p1', vault: 'v1', text: 'One.\n\nTwo.', textWas: 'One.' })
    expect(withText({ id: 'p1', vault: 'v1', title: 'T' }, p1, 'v1', ready('One.', 'Two.'))).toEqual({ id: 'p1', vault: 'v1', title: 'T', text: 'Two.', textWas: 'One.' })
  })
  it('sends nothing for a text that is the same but for line ends and space at the end', () => {
    expect(withText(null, p1, 'v1', ready('One.\nTwo.', 'One.\r\nTwo.\n  '))).toBeNull()
    const req = { id: 'p1', vault: 'v1', title: 'T' }
    expect(withText(req, p1, 'v1', ready('One.', 'One.'))).toBe(req)
  })
  it('never sends a text that was not read: loading, failed, or one that cannot be changed here', () => {
    expect(withText(null, p1, 'v1', { status: 'loading' })).toBeNull()
    expect(withText(null, p1, 'v1', { status: 'failed', message: 'No answer.' })).toBeNull()
    expect(withText(null, p1, 'v1', { status: 'fixed', reason: 'A meeting page.' })).toBeNull()
  })
  it('refuses a text over the limit, at the limit not', () => {
    expect(textProblem(ready('', 'x'.repeat(TEXT_MAX)))).toBe('')
    expect(textProblem(ready('', 'x'.repeat(TEXT_MAX + 1)))).toMatch(/60,000/)
    expect(textProblem({ status: 'loading' })).toBe('')
  })
})
