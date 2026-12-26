import { afterAll, beforeAll, describe, expect, it } from 'vitest'
import { groupMessageKey, openMessage, sealMessage, unwrapGroupKey, wrapGroupKey } from '../src/e2e.ts'
import { World, type Person } from './harness.ts'

let world: World
beforeAll(async () => {
  world = await World.create()
})
afterAll(() => world.close())

const junk = (fill = 5) => Buffer.alloc(40, fill).toString('base64')
const get = (path: string, who: Person) => world.api('GET', path, { token: who.token })

function send(person: Person, conversationId: string, body: Record<string, unknown> = {}) {
  return world.api('POST', `/v1/conversations/${conversationId}/messages`, { token: person.token, body: { clientId: crypto.randomUUID(), ciphertext: junk(), ...body } })
}

async function direct(a: Person, b: Person) {
  await world.befriend(a, b)
  return (await world.api('POST', '/v1/conversations/direct', { token: a.token, body: { userId: b.id } })).conversation as Record<string, any>
}

async function wrapFor(by: Person, members: Person[], key: Uint8Array<ArrayBuffer>, id: string, epoch: number) {
  return Promise.all(members.map(async (m) => ({ userId: m.id, wrappedKey: await wrapGroupKey(by.keys.privateKey, m.keys.publicKey, key, id, epoch, m.id) })))
}

async function group(owner: Person, others: Person[]) {
  for (const other of others) await world.befriend(owner, other)
  const id = crypto.randomUUID()
  const key = crypto.getRandomValues(new Uint8Array(32))
  await world.api('POST', '/v1/groups', { token: owner.token, body: { id, title: 'Grupo', memberIds: others.map((o) => o.id), keys: await wrapFor(owner, [owner, ...others], key, id, 1) } })
  return { id, key }
}

describe('claves de grupo', () => {
  it('si quien creó la clave borra su cuenta, los demás siguen abriendo sus mensajes desde un teléfono nuevo', async () => {
    const ana = await world.person('ra_ana')
    const ben = await world.person('ra_ben')
    const cam = await world.person('ra_cam')
    const { id, key } = await group(ana, [ben, cam])
    const clientId = crypto.randomUUID()
    await send(ben, id, { clientId, epoch: 1, ciphertext: await sealMessage(await groupMessageKey(key, id), { v: 1, kind: 'text', text: 'Sigo aquí' }, id, ben.id, clientId) })
    await world.api('DELETE', '/v1/me', { token: ana.token })
    const { keys } = await get(`/v1/groups/${id}/keys`, cam)
    expect(keys).toEqual([expect.objectContaining({ epoch: 1, wrappedBy: null, wrapperKey: ana.keys.publicKey })])
    const opened = await unwrapGroupKey(cam.keys.privateKey, keys[0].wrapperKey, keys[0].wrappedKey, id, 1, cam.id)
    const { messages } = await get(`/v1/conversations/${id}/messages`, cam)
    expect((await openMessage(await groupMessageKey(opened!, id), messages[0].ciphertext, id, ben.id, clientId))!.text).toBe('Sigo aquí')
  })

  it('cambiar de clave llega a todo el grupo, también a quien no es contacto', async () => {
    const owner = await world.person('rb_own')
    const ben = await world.person('rb_ben')
    const cam = await world.person('rb_cam')
    const { id } = await group(owner, [ben, cam])
    const before = world.live.of(cam.id, 'conversation').length
    const publicKey = Buffer.alloc(32, 9).toString('base64')
    await world.api('PUT', '/v1/me/public-key', { token: ben.token, body: { publicKey } })
    const told = world.live.of(cam.id, 'conversation').slice(before) as any[]
    expect(told).toHaveLength(1)
    expect(told[0].conversation).toMatchObject({ id, needsRotation: true })
    expect(told[0].conversation.members.find((m: any) => m.id === ben.id).publicKey).toBe(publicKey)
    // The copy sealed by the owner still names the owner's key.
    expect((await get(`/v1/groups/${id}/keys`, cam)).keys[0].wrapperKey).toBe(owner.keys.publicKey)
  })
})

describe('quién ve qué', () => {
  it('quien está bloqueado, o ya no es contacto, no puede reaccionar, pero sí quitar su reacción', async () => {
    const a = await world.person('rc_a')
    const b = await world.person('rc_b')
    const chat = await direct(a, b)
    const { message } = await send(a, chat.id)
    const react = (ciphertext: string | null) => ({ token: b.token, body: { kind: 'reaction', clientId: crypto.randomUUID(), messageId: message.id, ciphertext } })
    const path = `/v1/conversations/${chat.id}/actions`
    await world.api('POST', path, react(junk(1)))
    await world.api('PUT', `/v1/blocks/${b.id}`, { token: a.token })
    expect((await world.refused('POST', path, react(junk(2)))).code).toBe('cannot_send')
    expect((await world.api('POST', path, react(null))).item).toMatchObject({ kind: 'reaction', ciphertext: null })
    await world.api('DELETE', `/v1/blocks/${b.id}`, { token: a.token })
    expect((await world.refused('POST', path, react(junk(2)))).code).toBe('cannot_send')
  })

  it('la última conexión solo la ven los contactos, y deja de verse con un bloqueo', async () => {
    const a = await world.person('rd_a')
    const b = await world.person('rd_b')
    for (const who of [a, b]) await world.db.call('cx_seen', { p_user: who.id })
    const sent = await world.api('POST', '/v1/friends/requests', { token: a.token, body: { username: b.username } })
    expect(sent.user.lastSeenAt).toBeNull()
    expect((world.live.of(b.id, 'friend_request')[0] as any).user.lastSeenAt).toBeNull()
    expect((await get('/v1/friends', a)).outgoing[0].lastSeenAt).toBeNull()
    expect((await get('/v1/friends', b)).incoming[0].lastSeenAt).toBeNull()
    await world.api('POST', `/v1/friends/${a.id}/respond`, { token: b.token, body: { accept: true } })
    expect((await get('/v1/friends', a)).friends[0].lastSeenAt).not.toBeNull()
    const { conversation } = await world.api('POST', '/v1/conversations/direct', { token: a.token, body: { userId: b.id } })
    const seenByB = async () => (await get(`/v1/conversations/${conversation.id}`, b)).conversation.members.find((m: any) => m.id === a.id).lastSeenAt
    expect(await seenByB()).not.toBeNull()
    await world.api('PUT', `/v1/blocks/${b.id}`, { token: a.token })
    expect(await seenByB()).toBeNull()
  })

  it('quien entra en un grupo no recibe nada de antes: ni el último mensaje, ni un archivo, ni puede reaccionar', async () => {
    const owner = await world.person('re_own')
    const ben = await world.person('re_ben')
    const dora = await world.person('re_dor')
    const { id } = await group(owner, [ben])
    await world.befriend(owner, dora)
    const { id: mediaId } = await world.api('POST', '/v1/media', { token: owner.token, bytes: new Uint8Array(40).fill(1) })
    const { message } = await send(owner, id, { epoch: 1, mediaIds: [mediaId] })
    const key = crypto.getRandomValues(new Uint8Array(32))
    await world.api('POST', `/v1/groups/${id}/members`, { token: owner.token, body: { userIds: [dora.id], epoch: 2, keys: await wrapFor(owner, [owner, ben, dora], key, id, 2) } })
    expect((await get(`/v1/conversations/${id}`, dora)).conversation.lastMessage).toBeNull()
    expect((await get(`/v1/conversations/${id}`, ben)).conversation.lastMessage.id).toBe(message.id)
    expect((await world.refused('GET', `/v1/media/${mediaId}`, { token: dora.token })).code).toBe('not_found')
    expect((await world.request('GET', `/v1/media/${mediaId}`, { token: ben.token })).status).toBe(200)
    expect((await world.refused('PUT', `/v1/messages/${message.id}/reaction`, { token: dora.token, body: { ciphertext: junk(), epoch: 2 } })).code).toBe('not_found')
  })
})
