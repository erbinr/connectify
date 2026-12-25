import { afterAll, beforeAll, describe, expect, it } from 'vitest'
import { directKey, groupMessageKey, openFile, openMessage, sealFile, sealMessage, unwrapGroupKey, wrapGroupKey } from '../src/e2e.ts'
import { World, type Person } from './harness.ts'

let world: World
beforeAll(async () => {
  world = await World.create()
})
afterAll(() => world.close())

const junk = (fill = 5) => Buffer.alloc(40, fill).toString('base64')

async function direct(a: Person, b: Person) {
  await world.befriend(a, b)
  const { conversation } = await world.api('POST', '/v1/conversations/direct', { token: a.token, body: { userId: b.id } })
  return conversation as Record<string, any>
}

function send(person: Person, conversationId: string, body: Record<string, unknown> = {}) {
  return world.api('POST', `/v1/conversations/${conversationId}/messages`, { token: person.token, body: { clientId: crypto.randomUUID(), ciphertext: junk(), ...body } })
}

describe('chats 1 a 1', () => {
  it('un mensaje cifrado en un teléfono solo lo abre el otro, y el servidor guarda solo el cifrado', async () => {
    const ana = await world.person('c_ana')
    const beto = await world.person('c_beto')
    const chat = await direct(ana, beto)
    const clientId = crypto.randomUUID()
    const anaKey = await directKey(ana.keys.privateKey, beto.keys.publicKey, chat.id)
    const ciphertext = await sealMessage(anaKey, { v: 1, kind: 'text', text: 'Hola Beto, ¿nos vemos a las 8?' }, chat.id, ana.id, clientId)
    const { message } = await world.api('POST', `/v1/conversations/${chat.id}/messages`, { token: ana.token, body: { clientId, ciphertext, keyVersions: [1, 1] } })

    const stored = await world.db.pg.query<{ ciphertext: string }>('select ciphertext from public.messages where id = $1', [message.id])
    expect(stored.rows[0]!.ciphertext).toBe(ciphertext)
    expect(Buffer.from(ciphertext, 'base64').toString('latin1')).not.toContain('Hola')

    const { messages } = await world.api('GET', `/v1/conversations/${chat.id}/messages`, { token: beto.token })
    const betoKey = await directKey(beto.keys.privateKey, ana.keys.publicKey, chat.id)
    expect(await openMessage(betoKey, messages[0].ciphertext, chat.id, messages[0].senderId, messages[0].clientId)).toEqual({ v: 1, kind: 'text', text: 'Hola Beto, ¿nos vemos a las 8?' })
    // Moved to another chat, or signed as someone else, it does not open.
    expect(await openMessage(betoKey, messages[0].ciphertext, crypto.randomUUID(), ana.id, clientId)).toBeNull()
    expect(await openMessage(betoKey, messages[0].ciphertext, chat.id, beto.id, clientId)).toBeNull()
    // A third account cannot derive the key.
    const eva = await world.person('c_eva')
    const evaKey = await directKey(eva.keys.privateKey, ana.keys.publicKey, chat.id)
    expect(await openMessage(evaKey, messages[0].ciphertext, chat.id, ana.id, clientId)).toBeNull()
  })

  it('enviar dos veces el mismo clientId no duplica, y el evento llega a los dos', async () => {
    const a = await world.person('d_a12')
    const b = await world.person('d_b12')
    const chat = await direct(a, b)
    const clientId = crypto.randomUUID()
    const first = await send(a, chat.id, { clientId })
    const second = await send(a, chat.id, { clientId })
    expect(second.message.id).toBe(first.message.id)
    expect((await world.api('GET', `/v1/conversations/${chat.id}/messages`, { token: b.token })).messages).toHaveLength(1)
    expect(world.live.of(b.id, 'message')).toHaveLength(1)
    expect(world.live.of(a.id, 'message')).toHaveLength(1)
  })

  it('quien no está en el chat no lee, no escribe y no ve sus archivos', async () => {
    const a = await world.person('e_a12')
    const b = await world.person('e_b12')
    const intruder = await world.person('e_x12')
    const chat = await direct(a, b)
    const { id: mediaId } = await world.api('POST', '/v1/media', { token: a.token, bytes: new Uint8Array(100).fill(1) })
    await send(a, chat.id, { mediaIds: [mediaId] })
    expect((await world.refused('GET', `/v1/conversations/${chat.id}/messages`, { token: intruder.token })).code).toBe('not_found')
    expect((await world.refused('POST', `/v1/conversations/${chat.id}/messages`, { token: intruder.token, body: { clientId: crypto.randomUUID(), ciphertext: junk() } })).code).toBe('not_found')
    expect((await world.refused('GET', `/v1/media/${mediaId}`, { token: intruder.token })).code).toBe('not_found')
    expect((await world.request('GET', `/v1/media/${mediaId}`, { token: b.token })).status).toBe(200)
    // Nobody can attach a file that is someone else's.
    expect((await world.refused('POST', `/v1/conversations/${chat.id}/messages`, { token: b.token, body: { clientId: crypto.randomUUID(), ciphertext: junk(), mediaIds: [mediaId] } })).code).toBe('invalid_media')
  })

  it('una foto viaja cifrada: el bucket no tiene la imagen y la clave va dentro del mensaje', async () => {
    const a = await world.person('p_a12')
    const b = await world.person('p_b12')
    const chat = await direct(a, b)
    const photo = new Uint8Array(Buffer.from('FOTO-ORIGINAL-'.repeat(50)))
    const { blob, key } = await sealFile(photo)
    const { id } = await world.api('POST', '/v1/media', { token: a.token, bytes: blob })
    expect(Buffer.from([...world.storage.files.values()].at(-1)!).includes('FOTO-ORIGINAL')).toBe(false)
    const clientId = crypto.randomUUID()
    const chatKey = await directKey(a.keys.privateKey, b.keys.publicKey, chat.id)
    const ciphertext = await sealMessage(chatKey, { v: 1, kind: 'photo', media: [{ id, key, mime: 'image/jpeg', width: 800, height: 600 }] }, chat.id, a.id, clientId)
    await world.api('POST', `/v1/conversations/${chat.id}/messages`, { token: a.token, body: { clientId, ciphertext, mediaIds: [id] } })
    const { messages } = await world.api('GET', `/v1/conversations/${chat.id}/messages`, { token: b.token })
    const payload = await openMessage(await directKey(b.keys.privateKey, a.keys.publicKey, chat.id), messages[0].ciphertext, chat.id, a.id, clientId)
    const downloaded = new Uint8Array(await (await world.request('GET', `/v1/media/${payload!.media![0]!.id}`, { token: b.token })).arrayBuffer())
    expect(await openFile(downloaded, payload!.media![0]!.key)).toEqual(photo)
  })

  it('entregado y leído: la lista cuenta los no leídos y el otro recibe el aviso', async () => {
    const a = await world.person('q_a12')
    const b = await world.person('q_b12')
    const chat = await direct(a, b)
    await send(a, chat.id)
    await send(a, chat.id)
    const list = async (who: Person) => (await world.api('GET', '/v1/conversations', { token: who.token })).conversations
    expect((await list(b))[0].unread).toBe(2)
    expect((await list(a))[0].unread).toBe(0)
    await world.api('POST', `/v1/conversations/${chat.id}/read`, { token: b.token, body: { read: false } })
    expect((await list(b))[0].unread).toBe(2)
    expect(world.live.of(a.id, 'receipt').at(-1)).toMatchObject({ userId: b.id, lastReadAt: null })
    await world.api('POST', `/v1/conversations/${chat.id}/read`, { token: b.token })
    expect((await list(b))[0].unread).toBe(0)
    expect(world.live.of(a.id, 'receipt').at(-1)!.lastReadAt).not.toBeNull()
    // Marking again with nothing new sends nothing.
    const before = world.live.of(a.id, 'receipt').length
    await world.api('POST', `/v1/conversations/${chat.id}/read`, { token: b.token })
    expect(world.live.of(a.id, 'receipt')).toHaveLength(before)
  })

  it('anular un mensaje lo vacía para todos y borra su archivo; solo quien lo envió puede', async () => {
    const a = await world.person('r_a12')
    const b = await world.person('r_b12')
    const chat = await direct(a, b)
    const { id: mediaId } = await world.api('POST', '/v1/media', { token: a.token, bytes: new Uint8Array(50).fill(3) })
    const { message } = await send(a, chat.id, { mediaIds: [mediaId] })
    expect((await world.refused('DELETE', `/v1/messages/${message.id}`, { token: b.token })).code).toBe('not_found')
    const files = world.storage.files.size
    const undone = await world.api('DELETE', `/v1/messages/${message.id}`, { token: a.token })
    expect(undone.message).toMatchObject({ ciphertext: null, mediaIds: [] })
    expect(undone.message.unsentAt).not.toBeNull()
    expect(world.storage.files.size).toBe(files - 1)
    expect((await world.refused('GET', `/v1/media/${mediaId}`, { token: b.token })).code).toBe('not_found')
  })

  it('borrar para mí y vaciar el chat solo afectan a quien lo hace', async () => {
    const a = await world.person('s_a12')
    const b = await world.person('s_b12')
    const chat = await direct(a, b)
    const one = (await send(a, chat.id)).message
    await send(b, chat.id)
    const read = async (who: Person) => (await world.api('GET', `/v1/conversations/${chat.id}/messages`, { token: who.token })).messages
    await world.api('POST', '/v1/messages/hide', { token: b.token, body: { ids: [one.id] } })
    expect(await read(b)).toHaveLength(1)
    expect(await read(a)).toHaveLength(2)
    await world.api('PATCH', `/v1/conversations/${chat.id}`, { token: a.token, body: { clear: true } })
    expect(await read(a)).toHaveLength(0)
    expect(await read(b)).toHaveLength(1)
    expect((await world.api('GET', '/v1/conversations', { token: a.token })).conversations).toHaveLength(0)
    await send(b, chat.id)
    expect((await world.api('GET', '/v1/conversations', { token: a.token })).conversations).toHaveLength(1)
    expect(await read(a)).toHaveLength(1)
  })

  it('silenciar quita el aviso de Apple pero no el mensaje; archivar se guarda', async () => {
    const a = await world.person('t_a12')
    const b = await world.person('t_b12')
    const chat = await direct(a, b)
    const until = new Date(Date.now() + 3600_000).toISOString()
    const prefs = await world.api('PATCH', `/v1/conversations/${chat.id}`, { token: b.token, body: { mutedUntil: until, archived: true } })
    expect(prefs.conversation).toMatchObject({ archived: true })
    expect(new Date(prefs.conversation.mutedUntil).getTime()).toBe(new Date(until).getTime())
    const raw = await world.db.call<any>('cx_send', {
      p_sid: await sid(a.token), p_conversation: chat.id, p_client_id: crypto.randomUUID(), p_ciphertext: junk(), p_epoch: 0, p_key_versions: [], p_media_ids: [], p_ephemeral: false,
    })
    expect(raw.push).toEqual([])
    await world.api('PATCH', `/v1/conversations/${chat.id}`, { token: b.token, body: { mutedUntil: null } })
    const loud = await world.db.call<any>('cx_send', {
      p_sid: await sid(a.token), p_conversation: chat.id, p_client_id: crypto.randomUUID(), p_ciphertext: junk(), p_epoch: 0, p_key_versions: [], p_media_ids: [], p_ephemeral: false,
    })
    expect(loud.push).toEqual([expect.objectContaining({ userId: b.id, kind: 'message', conversationId: chat.id })])
  })

  it('reacciones cifradas: una por persona, se cambia y se quita', async () => {
    const a = await world.person('u_a12')
    const b = await world.person('u_b12')
    const chat = await direct(a, b)
    const { message } = await send(a, chat.id)
    const put = (ciphertext: string | null) => world.api('PUT', `/v1/messages/${message.id}/reaction`, { token: b.token, body: { ciphertext } })
    expect((await put(junk(1))).message.reactions).toEqual([expect.objectContaining({ userId: b.id, ciphertext: junk(1) })])
    expect((await put(junk(2))).message.reactions).toEqual([expect.objectContaining({ userId: b.id, ciphertext: junk(2) })])
    expect((await put(null)).message.reactions).toEqual([])
  })

  it('una foto que caduca se borra del servidor cuando la abre quien la recibe', async () => {
    const a = await world.person('v_a12')
    const b = await world.person('v_b12')
    const chat = await direct(a, b)
    const { id: mediaId } = await world.api('POST', '/v1/media', { token: a.token, bytes: new Uint8Array(50).fill(4) })
    const { message } = await send(a, chat.id, { mediaIds: [mediaId], ephemeral: true })
    expect((await world.refused('POST', `/v1/messages/${message.id}/expire`, { token: a.token })).code).toBe('not_found')
    const files = world.storage.files.size
    const opened = await world.api('POST', `/v1/messages/${message.id}/expire`, { token: b.token })
    expect(opened.message.expiredAt).not.toBeNull()
    expect(opened.message.ciphertext).toBeNull()
    expect(world.storage.files.size).toBe(files - 1)
  })

  it('"escribiendo" se reenvía al otro sin guardarse', async () => {
    const a = await world.person('w_a12')
    const b = await world.person('w_b12')
    const chat = await direct(a, b)
    await world.api('POST', `/v1/conversations/${chat.id}/typing`, { token: a.token })
    expect(world.live.sent.filter((entry) => entry.userId === b.id && entry.event.type === 'typing')).toEqual([
      { userId: b.id, transient: true, event: { type: 'typing', conversationId: chat.id, userId: a.id } },
    ])
  })

  it('la página de mensajes va de 50 en 50 hacia atrás', async () => {
    const a = await world.person('x_a12')
    const b = await world.person('x_b12')
    const chat = await direct(a, b)
    for (let i = 0; i < 7; i++) await send(a, chat.id)
    const first = await world.api('GET', `/v1/conversations/${chat.id}/messages?limit=5`, { token: b.token })
    expect(first.messages).toHaveLength(5)
    expect(first.more).toBe(true)
    const rest = await world.api('GET', `/v1/conversations/${chat.id}/messages?limit=5&before=${first.messages.at(-1).seq}`, { token: b.token })
    expect(rest.messages).toHaveLength(2)
    expect(rest.more).toBe(false)
  })
})

describe('grupos', () => {
  async function wrapFor(by: Person, members: Person[], groupKey: Uint8Array<ArrayBuffer>, conversationId: string, epoch: number) {
    return Promise.all(members.map(async (member) => ({ userId: member.id, wrappedKey: await wrapGroupKey(by.keys.privateKey, member.keys.publicKey, groupKey, conversationId, epoch, member.id) })))
  }

  it('la clave del grupo llega envuelta a cada miembro y cambia cuando alguien sale', async () => {
    const owner = await world.person('y_own')
    const ben = await world.person('y_ben')
    const cam = await world.person('y_cam')
    await world.befriend(owner, ben)
    await world.befriend(owner, cam)

    // The app picks the group's id, so the first key is already sealed for it.
    const groupId = crypto.randomUUID()
    const key1 = crypto.getRandomValues(new Uint8Array(32))
    const created = await world.api('POST', '/v1/groups', {
      token: owner.token,
      body: { id: groupId, title: 'Viaje a Lisboa', avatarEmoji: '✈️', memberIds: [ben.id, cam.id], keys: await wrapFor(owner, [owner, ben, cam], key1, groupId, 1) },
    })
    const group = created.conversation
    expect(group).toMatchObject({ id: groupId, kind: 'group', title: 'Viaje a Lisboa', epoch: 1, needsRotation: false })
    expect(group.members.map((m: any) => [m.username, m.role])).toEqual([['y_own', 'owner'], ['y_ben', 'member'], ['y_cam', 'member']])
    expect(world.live.of(cam.id, 'conversation')).toHaveLength(1)
    // The same id twice is refused.
    expect((await world.refused('POST', '/v1/groups', { token: owner.token, body: { id: groupId, title: 'Otro', memberIds: [ben.id], keys: await wrapFor(owner, [owner, ben], key1, groupId, 1) } })).code).toBe('invalid_request')

    const key2 = crypto.getRandomValues(new Uint8Array(32))
    await world.api('POST', `/v1/groups/${group.id}/rotate`, { token: owner.token, body: { epoch: 2, keys: await wrapFor(owner, [owner, ben, cam], key2, group.id, 2) } })

    // Ben writes; Cam reads with the key she unwraps.
    const clientId = crypto.randomUUID()
    const ciphertext = await sealMessage(await groupMessageKey(key2, group.id), { v: 1, kind: 'text', text: '¿Quién lleva el coche?' }, group.id, ben.id, clientId)
    await world.api('POST', `/v1/conversations/${group.id}/messages`, { token: ben.token, body: { clientId, ciphertext, epoch: 2 } })
    const { keys } = await world.api('GET', `/v1/groups/${group.id}/keys`, { token: cam.token })
    const mine = keys.find((k: any) => k.epoch === 2)
    expect(mine.wrappedBy).toBe(owner.id)
    const unwrapped = await unwrapGroupKey(cam.keys.privateKey, owner.keys.publicKey, mine.wrappedKey, group.id, 2, cam.id)
    expect(unwrapped).toEqual(key2)
    const { messages } = await world.api('GET', `/v1/conversations/${group.id}/messages`, { token: cam.token })
    expect((await openMessage(await groupMessageKey(unwrapped!, group.id), messages[0].ciphertext, group.id, ben.id, clientId))!.text).toBe('¿Quién lleva el coche?')
    // Ben's wrapped copy does not open with Cam's key.
    expect(await unwrapGroupKey(cam.keys.privateKey, owner.keys.publicKey, (await wrapFor(owner, [ben], key2, group.id, 2))[0]!.wrappedKey, group.id, 2, cam.id)).toBeNull()

    // A message for an old epoch is refused.
    expect((await world.refused('POST', `/v1/conversations/${group.id}/messages`, { token: ben.token, body: { clientId: crypto.randomUUID(), ciphertext: junk(), epoch: 1 } })).code).toBe('stale_epoch')

    // Cam leaves: nobody can write until a member makes a new key, and Cam has no copy of it.
    await world.api('DELETE', `/v1/groups/${group.id}/members/${cam.id}`, { token: cam.token })
    expect(world.live.of(cam.id, 'conversation_gone')).toEqual([{ type: 'conversation_gone', conversationId: group.id }])
    expect((await world.refused('GET', `/v1/conversations/${group.id}/messages`, { token: cam.token })).code).toBe('not_found')
    expect((await world.api('GET', `/v1/conversations/${group.id}`, { token: ben.token })).conversation.needsRotation).toBe(true)
    expect((await world.refused('POST', `/v1/conversations/${group.id}/messages`, { token: ben.token, body: { clientId: crypto.randomUUID(), ciphertext: junk(), epoch: 2 } })).code).toBe('stale_epoch')
    const key3 = crypto.getRandomValues(new Uint8Array(32))
    // Keys for someone who is no longer in, or missing a member, are refused.
    expect((await world.refused('POST', `/v1/groups/${group.id}/rotate`, { token: ben.token, body: { epoch: 3, keys: await wrapFor(ben, [owner, ben, cam], key3, group.id, 3) } })).code).toBe('keys_mismatch')
    expect((await world.refused('POST', `/v1/groups/${group.id}/rotate`, { token: ben.token, body: { epoch: 3, keys: await wrapFor(ben, [ben], key3, group.id, 3) } })).code).toBe('keys_mismatch')
    await world.api('POST', `/v1/groups/${group.id}/rotate`, { token: ben.token, body: { epoch: 3, keys: await wrapFor(ben, [owner, ben], key3, group.id, 3) } })
    expect((await send(ben, group.id, { epoch: 3 })).message.epoch).toBe(3)
  })

  it('solo se añade a contactos propios, solo el dueño expulsa, y el grupo pasa a otro si el dueño se va', async () => {
    const owner = await world.person('z_own')
    const ben = await world.person('z_ben')
    const dora = await world.person('z_dor')
    const stranger = await world.person('z_str')
    await world.befriend(owner, ben)
    await world.befriend(ben, dora)
    const key = crypto.getRandomValues(new Uint8Array(32))
    const fake = (members: Person[]) => members.map((m) => ({ userId: m.id, wrappedKey: Buffer.concat([key, Buffer.alloc(16)]).toString('base64') }))
    expect((await world.refused('POST', '/v1/groups', { token: owner.token, body: { id: crypto.randomUUID(), title: 'Nope', memberIds: [stranger.id], keys: fake([owner, stranger]) } })).code).toBe('invalid_members')
    expect((await world.refused('POST', '/v1/groups', { token: owner.token, body: { id: crypto.randomUUID(), title: 'p u t a s', memberIds: [ben.id], keys: fake([owner, ben]) } })).code).toBe('title_not_allowed')
    const { conversation: group } = await world.api('POST', '/v1/groups', { token: owner.token, body: { id: crypto.randomUUID(), title: 'Equipo', memberIds: [ben.id], keys: fake([owner, ben]) } })
    // Ben adds Dora (his contact), with a new key for the three.
    const added = await world.api('POST', `/v1/groups/${group.id}/members`, { token: ben.token, body: { userIds: [dora.id], epoch: 2, keys: fake([owner, ben, dora]) } })
    expect(added.conversation.members).toHaveLength(3)
    expect(added.conversation.epoch).toBe(2)
    // Dora sees nothing from before she joined.
    expect((await world.api('GET', `/v1/groups/${group.id}/keys`, { token: dora.token })).keys.map((k: any) => k.epoch)).toEqual([2])
    expect((await world.refused('DELETE', `/v1/groups/${group.id}/members/${dora.id}`, { token: ben.token, body: { epoch: 3, keys: fake([owner, ben]) } })).code).toBe('forbidden')
    await world.api('DELETE', `/v1/groups/${group.id}/members/${dora.id}`, { token: owner.token, body: { epoch: 3, keys: fake([owner, ben]) } })
    await world.api('DELETE', `/v1/groups/${group.id}/members/${owner.id}`, { token: owner.token })
    const left = (await world.api('GET', `/v1/conversations/${group.id}`, { token: ben.token })).conversation
    expect(left.members.map((m: any) => [m.username, m.role])).toEqual([['z_ben', 'owner']])
    // The last one out deletes the group.
    await world.api('DELETE', `/v1/groups/${group.id}/members/${ben.id}`, { token: ben.token })
    expect((await world.db.pg.query('select 1 from public.conversations where id = $1', [group.id])).rows).toHaveLength(0)
  })
})

async function sid(token: string): Promise<string> {
  return Buffer.from(await crypto.subtle.digest('SHA-256', new TextEncoder().encode(token))).toString('hex')
}
