import { afterAll, beforeAll, describe, expect, it } from 'vitest'
import { wrapGroupKey } from '../src/e2e.ts'
import { identityPrints, networkOf, networkPrint } from '../src/prints.ts'
import { purge } from '../src/purge.ts'
import { World, type Person } from './harness.ts'

let world: World
beforeAll(async () => {
  world = await World.create()
})
afterAll(() => world.close())

const junk = Buffer.alloc(40, 5).toString('base64')
const JPEG = Uint8Array.from([0xff, 0xd8, 0xff, 0xe1, 0x00, 0x04, 0x47, 0x50, 0xff, 0xda, 0x00, 0x02, 1, 2, 3, 0xff, 0xd9])
const AUDIO = Uint8Array.from([0, 0, 0, 24, ...Buffer.from('ftypM4A '), 0, 0, 0, 0, 1, 2, 3, 4])

const rows = async <T = any>(sql: string, args: unknown[] = []) => (await world.db.pg.query<T>(sql, args)).rows
const marks = () => rows<{ id: string; confirmed: boolean; days: number }>("select id, confirmed, round(extract(epoch from expires_at - now()) / 86400)::int as days from public.account_marks order by created_at desc")
const signIn = (subject: string, email?: string, ip?: string) => world.refused('POST', '/v1/auth/dev', { body: { subject, email }, ip })
const remove = (who: Person) => world.api('DELETE', '/v1/me', { token: who.token })
const resolve = (id: string, outcome: string, suspend = false) => world.db.call('cx_resolve_report', { p_report_id: id, p_outcome: outcome, p_suspend: suspend })

async function report(by: Person, target: Person, reason = 'harassment'): Promise<string> {
  return (await world.api('POST', '/v1/reports', { token: by.token, body: { targetKind: 'user', targetUserId: target.id, reason } })).id
}

async function reportedMessage(a: Person, b: Person, reason = 'harassment', snapshot: unknown = { text: 'lo que dijo' }) {
  await world.befriend(a, b)
  const { conversation } = await world.api('POST', '/v1/conversations/direct', { token: a.token, body: { userId: b.id } })
  const { message } = await world.api('POST', `/v1/conversations/${conversation.id}/messages`, { token: b.token, body: { clientId: crypto.randomUUID(), ciphertext: junk } })
  const { id } = await world.api('POST', '/v1/reports', { token: a.token, body: { targetKind: 'message', conversationId: conversation.id, messageId: message.id, reason, snapshot } })
  return { id: id as string, conversationId: conversation.id as string }
}

describe('volver a registrarse', () => {
  it('quien no fue denunciado se borra sin dejar marca y puede volver', async () => {
    const a = await world.person('ma_a', undefined, 'ma@example.com')
    const before = (await marks()).length
    await remove(a)
    expect(await marks()).toHaveLength(before)
    expect((await signIn('ma_a', 'ma@example.com')).status).toBe(200)
  })

  it('con una denuncia sin revisar la marca es provisional, y descartarla la quita', async () => {
    const a = await world.person('mb_a')
    const b = await world.person('mb_b', undefined, 'mb@example.com')
    const id = await report(a, b)
    await remove(b)
    expect((await marks())[0]).toMatchObject({ confirmed: false, days: 30 })
    expect(await signIn('mb_b')).toEqual({ status: 403, code: 'signup_blocked' })
    // The same email by another way in, in any case.
    expect(await signIn('mb_otra', 'MB@example.com')).toEqual({ status: 403, code: 'signup_blocked' })
    expect((await signIn('mb_otra', 'otra@example.com')).status).toBe(200)
    await resolve(id, 'dismissed')
    expect((await signIn('mb_b', 'mb@example.com')).status).toBe(200)
  })

  it('confirmada pasa a 12 meses, y cambiar la decisión la levanta', async () => {
    const a = await world.person('mc_a')
    const b = await world.person('mc_b')
    const [first, second] = [await report(a, b), await report(a, b, 'spam')]
    await remove(b)
    await resolve(first, 'dismissed')
    expect((await marks())[0]!.confirmed).toBe(false)
    await resolve(second, 'actioned')
    const mark = (await marks())[0]!
    expect(mark.confirmed).toBe(true)
    expect(mark.days).toBeGreaterThanOrEqual(365)
    expect((await signIn('mc_b')).code).toBe('signup_blocked')
    await resolve(second, 'dismissed')
    expect((await signIn('mc_b')).status).toBe(200)
  })

  it('una denuncia confirmada antes de borrarse cuenta; una descartada, no', async () => {
    const a = await world.person('md_a')
    const b = await world.person('md_b')
    const c = await world.person('md_c')
    await resolve(await report(a, b), 'actioned')
    await resolve(await report(a, c), 'dismissed')
    await remove(b)
    await remove(c)
    expect((await signIn('md_b')).code).toBe('signup_blocked')
    expect((await signIn('md_c')).status).toBe(200)
  })

  it('la marca caduca sola y no guarda ni el correo ni el identificador', async () => {
    const a = await world.person('me_a')
    const b = await world.person('me_b', undefined, 'secreto@example.com')
    await report(a, b)
    await remove(b)
    const stored = JSON.stringify([await rows('select * from public.account_marks'), await rows('select * from public.account_mark_prints')])
    expect(stored).not.toContain('secreto')
    expect(stored).not.toContain('me_b')
    await world.db.pg.query("update public.account_marks set expires_at = now() - interval '1 second'")
    expect((await signIn('me_b')).status).toBe(200)
    await purge(world.deps)
    expect(await marks()).toHaveLength(0)
    expect(await rows('select 1 from public.account_mark_prints')).toHaveLength(0)
  })

  it('si cambia la forma de entrar mientras se borra, no se borra a medias', async () => {
    const a = await world.person('mf_a')
    const sid = Buffer.from(await crypto.subtle.digest('SHA-256', new TextEncoder().encode(a.token))).toString('hex')
    await expect(world.db.call('cx_close_account', { p_sid: sid, p_prints: [], p_identities: 0 })).rejects.toThrow('account_changed')
    expect((await world.api('GET', '/v1/me', { token: a.token })).user.id).toBe(a.id)
  })
})

describe('cuentas suspendidas', () => {
  it('solo pueden borrarse, y el veto queda por 12 meses', async () => {
    const a = await world.person('sa_a')
    const b = await world.person('sa_b', undefined, 'sa@example.com')
    await resolve(await report(a, b), 'actioned', true)
    for (const path of ['/v1/me', '/v1/friends', '/v1/conversations']) expect((await world.refused('GET', path, { token: b.token })).code).toBe('suspended')
    // Still there: the same email cannot open a second account next to it.
    expect((await signIn('sa_otra', 'sa@example.com')).code).toBe('signup_blocked')
    // From a new phone it gets a session that is only good for leaving.
    const answer = await world.request('POST', '/v1/auth/dev', { body: { subject: 'sa_b' } })
    const refusal = (await answer.json()) as { code: string; token: string; user?: unknown }
    expect(answer.status).toBe(403)
    expect(refusal.code).toBe('suspended')
    expect(refusal.user).toBeUndefined()
    expect((await world.refused('GET', '/v1/me', { token: refusal.token })).code).toBe('suspended')
    expect((await world.refused('POST', '/v1/me/pin', { token: refusal.token })).code).toBe('suspended')
    const [session] = await rows("select max(expires_at) < now() + interval '61 minutes' as short from public.sessions where user_id = $1 and device_name = ''", [b.id])
    expect(session.short).toBe(true)
    expect((await world.api('DELETE', '/v1/me', { token: refusal.token })).ok).toBe(true)
    expect(await rows('select 1 from public.profiles where id = $1', [b.id])).toHaveLength(0)
    expect((await marks())[0]).toMatchObject({ confirmed: true })
    expect((await signIn('sa_b')).code).toBe('signup_blocked')
  })

  it('descartar otra denuncia no levanta el veto de una suspensión antigua', async () => {
    const a = await world.person('sc_a')
    const b = await world.person('sc_b')
    const old = await report(a, b)
    await resolve(old, 'actioned', true)
    await world.db.pg.query("update public.reports set resolved_at = now() - interval '2 years' where id = $1", [old])
    const other = await report(a, b, 'spam')
    await remove(b)
    await resolve(other, 'dismissed')
    expect((await signIn('sc_b')).code).toBe('signup_blocked')
  })

  it('suspender sin confirmar la denuncia no se puede', async () => {
    const a = await world.person('sb_a')
    const b = await world.person('sb_b')
    await expect(resolve(await report(a, b), 'dismissed', true)).rejects.toThrow('invalid_request')
  })
})

describe('denunciar un mensaje', () => {
  it('sin permiso para compartirlo llega sin el contenido', async () => {
    const { id } = await reportedMessage(await world.person('da_a'), await world.person('da_b'), 'spam', null)
    const [row] = await rows('select snapshot from public.reports where id = $1', [id])
    expect(row.snapshot.text).toBeUndefined()
    expect(row.snapshot.profile.username).toBe('da_b')
  })

  it('guarda la foto sin metadatos y el audio, y solo los de quien denuncia', async () => {
    const a = await world.person('db_a')
    const b = await world.person('db_b')
    const { id } = await reportedMessage(a, b)
    const path = `/v1/reports/${id}/media`
    await world.api('POST', path, { token: a.token, bytes: JPEG, type: 'image/jpeg' })
    await world.api('POST', path, { token: a.token, bytes: AUDIO, type: 'audio/mp4' })
    expect((await world.refused('POST', path, { token: b.token, bytes: JPEG, type: 'image/jpeg' })).code).toBe('not_found')
    for (const [bytes, type] of [[AUDIO, 'image/jpeg'], [JPEG, 'audio/mp4'], [JPEG, 'text/html']] as const) {
      expect((await world.refused('POST', path, { token: a.token, bytes, type })).code).toBe('invalid_media')
    }
    const files = await rows('select storage_path, content_type from public.report_media where report_id = $1 order by content_type desc', [id])
    expect(files.map((f) => f.content_type)).toEqual(['image/jpeg', 'audio/mp4'])
    expect(Buffer.from(world.storage.files.get(files[0].storage_path)!).includes('GP')).toBe(false)
    // Nobody reaches them through the API.
    const [{ id: mediaId }] = await rows('select id from public.report_media where report_id = $1 limit 1', [id])
    expect((await world.refused('GET', `/v1/media/${mediaId}`, { token: a.token })).code).toBe('not_found')
  })

  it('si el motivo es un menor, el servidor no acepta la imagen', async () => {
    const a = await world.person('dc_a')
    const { id } = await reportedMessage(a, await world.person('dc_b'), 'minor')
    const before = world.storage.files.size
    expect((await world.refused('POST', `/v1/reports/${id}/media`, { token: a.token, bytes: JPEG, type: 'image/jpeg' })).code).toBe('forbidden')
    expect(world.storage.files.size).toBe(before)
  })

  it('a los 30 días de resolverla se borra lo compartido, y si falla el borrado se reintenta', async () => {
    const a = await world.person('dd_a')
    const { id } = await reportedMessage(a, await world.person('dd_b'))
    await world.api('POST', `/v1/reports/${id}/media`, { token: a.token, bytes: JPEG, type: 'image/jpeg' })
    const [{ storage_path: path }] = await rows('select storage_path from public.report_media where report_id = $1', [id])
    const state = async () => ({
      file: world.storage.files.has(path),
      row: (await rows('select 1 from public.report_media where report_id = $1', [id])).length,
      snapshot: (await rows('select snapshot from public.reports where id = $1', [id]))[0].snapshot !== null,
    })
    await world.db.pg.query("update public.reports set created_at = now() - interval '90 days' where id = $1", [id])
    await purge(world.deps)
    expect(await state()).toEqual({ file: true, row: 1, snapshot: true })
    await resolve(id, 'dismissed')
    await purge(world.deps)
    expect(await state()).toEqual({ file: true, row: 1, snapshot: true })
    await world.db.pg.query("update public.reports set resolved_at = now() - interval '31 days' where id = $1", [id])
    const broken = { ...world.deps, storage: { put: async () => {}, get: async () => null, remove: async () => Promise.reject(new Error('sin red')) } }
    await purge(broken)
    expect(await state()).toMatchObject({ file: true, row: 1 })
    await purge(world.deps)
    expect(await state()).toEqual({ file: false, row: 0, snapshot: false })
  })

  it('en un chat directo el mensaje puede vivir solo en los teléfonos; fuera del chat o en un grupo, no', async () => {
    const a = await world.person('de_a')
    const b = await world.person('de_b')
    const c = await world.person('de_c')
    const { conversationId } = await reportedMessage(a, b)
    const body = { targetKind: 'message', conversationId, messageId: crypto.randomUUID(), reason: 'spam', snapshot: { text: 'hola' } }
    const { id } = await world.api('POST', '/v1/reports', { token: a.token, body })
    expect((await rows('select target_user_id from public.reports where id = $1', [id]))[0].target_user_id).toBe(b.id)
    expect((await world.refused('POST', '/v1/reports', { token: c.token, body })).code).toBe('not_found')
    const group = crypto.randomUUID()
    const keys = await Promise.all([a, b].map(async (m) => ({ userId: m.id, wrappedKey: await wrapGroupKey(a.keys.privateKey, m.keys.publicKey, new Uint8Array(32), group, 1, m.id) })))
    await world.api('POST', '/v1/groups', { token: a.token, body: { id: group, title: 'Grupo', memberIds: [b.id], keys } })
    expect((await world.refused('POST', '/v1/reports', { token: a.token, body: { ...body, conversationId: group } })).code).toBe('not_found')
  })
})

describe('altas por conexión', () => {
  it('diez cuentas nuevas al día; entrar en una que ya existe no cuenta', async () => {
    const ip = '203.0.113.7'
    for (let i = 0; i < 10; i += 1) expect((await signIn(`ip_${i}`, undefined, ip)).status).toBe(200)
    expect(await signIn('ip_10', undefined, ip)).toEqual({ status: 429, code: 'signup_limit' })
    expect((await signIn('ip_3', undefined, ip)).status).toBe(200)
    expect((await signIn('ip_10', undefined, '203.0.113.8')).status).toBe(200)
    expect(JSON.stringify(await rows('select * from public.rate_limits'))).not.toContain('203.0.113')
    await world.db.pg.query("update public.rate_limits set window_start = window_start - interval '3 days' where bucket like 'signup:%'")
    await purge(world.deps)
    expect(await rows("select 1 from public.rate_limits where bucket like 'signup:%'")).toHaveLength(0)
  })

  it('la huella cambia cada día, y una casa con IPv6 cuenta como una', async () => {
    const day = (d: string) => new Date(`${d}T10:00:00Z`)
    expect(await networkPrint(world.env, '203.0.113.7', day('2026-12-26'))).not.toBe(await networkPrint(world.env, '203.0.113.7', day('2026-12-27')))
    expect(networkOf('2001:db8:1:2:aaaa::1')).toBe(networkOf('2001:0DB8:1:2::9'))
    expect(networkOf('2001:db8:1:3::1')).not.toBe(networkOf('2001:db8:1:2::1'))
    expect(networkOf('2001:db8::1')).toBe('2001:db8:0:0::/64')
    expect(networkOf('::ffff:203.0.113.7')).toBe('203.0.113.7')
  })

  it('sin la clave del servidor nadie entra', async () => {
    await expect(identityPrints({}, [])).rejects.toMatchObject({ status: 503 })
    await expect(identityPrints({ TOKEN_SEAL_KEY: 'corta' }, [])).rejects.toMatchObject({ status: 503 })
  })
})
