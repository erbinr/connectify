import { afterAll, beforeAll, describe, expect, it } from 'vitest'
import { directKey, openMessage, sealMessage } from '../src/e2e.ts'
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

async function send(person: Person, conversationId: string, body: Record<string, unknown> = {}) {
  const { message } = await world.api('POST', `/v1/conversations/${conversationId}/messages`, { token: person.token, body: { clientId: crypto.randomUUID(), ciphertext: junk(), ...body } })
  return message as Record<string, any>
}

function act(person: Person, conversationId: string, body: Record<string, unknown>) {
  return world.api('POST', `/v1/conversations/${conversationId}/actions`, { token: person.token, body: { clientId: crypto.randomUUID(), ...body } })
}

function refusedAct(person: Person, conversationId: string, body: Record<string, unknown>) {
  return world.refused('POST', `/v1/conversations/${conversationId}/actions`, { token: person.token, body: { clientId: crypto.randomUUID(), ...body } })
}

/** Receives everything pending and confirms it, as a phone does. */
async function receive(person: Person) {
  const items = await world.pending(person)
  if (items.length > 0) await world.ack(person, items)
  return items
}

const rows = async (sql: string, params: unknown[] = []) => (await world.db.pg.query<any>(sql, params)).rows

describe('la cola de cada dispositivo', () => {
  it('cada dispositivo recibe su copia y confirma la suya; quien envía no recibe la propia', async () => {
    const a = await world.person('qa_a')
    const b = await world.person('qa_b')
    const tablet = await world.anotherDevice(b)
    const laptop = await world.anotherDevice(a)
    const chat = await direct(a, b)
    const message = await send(a, chat.id)
    expect(await world.pending(a)).toEqual([])
    expect((await world.pending(laptop)).map((i) => i.id)).toEqual([message.id])
    expect((await world.pending(b)).map((i) => i.id)).toEqual([message.id])
    expect((await world.pending(tablet)).map((i) => i.id)).toEqual([message.id])
    await receive(b)
    expect(await world.pending(b)).toEqual([])
    expect(await world.pending(tablet)).toHaveLength(1)
    expect(await world.pending(laptop)).toHaveLength(1)
  })

  it('llega en orden, por páginas, y lo confirmado no vuelve', async () => {
    const a = await world.person('qb_a')
    const b = await world.person('qb_b')
    const chat = await direct(a, b)
    const sent = []
    for (let i = 0; i < 5; i++) sent.push(await send(a, chat.id))
    const first = await world.api('GET', '/v1/queue?limit=2', { token: b.token })
    expect(first.items.map((i: any) => i.id)).toEqual([sent[0]!.id, sent[1]!.id])
    expect(first.more).toBe(true)
    const second = await world.api('GET', `/v1/queue?limit=2&after=${first.after}`, { token: b.token })
    expect(second.items.map((i: any) => i.id)).toEqual([sent[2]!.id, sent[3]!.id])
    await world.ack(b, first.items)
    const rest = await world.api('GET', '/v1/queue', { token: b.token })
    expect(rest.items.map((i: any) => i.id)).toEqual([sent[2]!.id, sent[3]!.id, sent[4]!.id])
    expect(rest.more).toBe(false)
    expect(sent.map((m) => m.seq)).toEqual([...sent.map((m) => m.seq)].sort((x, y) => x - y))
  })

  it('un dispositivo nuevo no recibe lo anterior; cerrar sesión y volver en el mismo no pierde nada', async () => {
    const a = await world.person('qc_a')
    const b = await world.person('qc_b')
    const chat = await direct(a, b)
    const before = await send(a, chat.id)
    const fresh = await world.anotherDevice(b)
    expect(await world.pending(fresh)).toEqual([])
    const after = await send(a, chat.id)
    expect((await world.pending(fresh)).map((i) => i.id)).toEqual([after.id])
    // The first phone signs out; what arrives meanwhile waits for it.
    await world.api('POST', '/v1/sign-out', { token: b.token })
    const meanwhile = await send(a, chat.id)
    const back = await world.anotherDevice(b, b.deviceId)
    expect((await world.pending(back)).map((i) => i.id)).toEqual([before.id, after.id, meanwhile.id])
  })

  it('una sesión sin dispositivo registrado no envía ni recibe mensajes 1 a 1', async () => {
    const a = await world.person('qd_a')
    const b = await world.person('qd_b')
    const chat = await direct(a, b)
    const bare = await world.api('POST', '/v1/auth/dev', { body: { subject: a.username } })
    expect((await world.refused('GET', '/v1/queue', { token: bare.token })).code).toBe('device_required')
    expect((await world.refused('POST', `/v1/conversations/${chat.id}/messages`, { token: bare.token, body: { clientId: crypto.randomUUID(), ciphertext: junk() } })).code).toBe('device_required')
    expect((await world.refused('PUT', '/v1/device', { token: bare.token, body: { id: 'no-es-un-id' } })).status).toBe(400)
  })

  it('si la cuenta se quedó sin dispositivos, lo que llega espera al primero que se registre', async () => {
    const a = await world.person('qe_a')
    const b = await world.person('qe_b')
    const chat = await direct(a, b)
    await world.db.pg.query('delete from public.devices where user_id = $1', [b.id])
    const message = await send(a, chat.id)
    expect(await rows('select device_id from public.queue where user_id = $1', [b.id])).toEqual([{ device_id: null }])
    const phone = await world.anotherDevice(b)
    expect((await world.pending(phone)).map((i) => i.id)).toEqual([message.id])
  })

  it('a los 30 días sin recoger se borra, con su archivo, y el dispositivo que no volvió también', async () => {
    const a = await world.person('qf_a')
    const b = await world.person('qf_b')
    const chat = await direct(a, b)
    const { id: mediaId } = await world.api('POST', '/v1/media', { token: a.token, bytes: new Uint8Array(60).fill(8) })
    const message = await send(a, chat.id, { mediaIds: [mediaId] })
    // A file waiting in a queue survives the daily cleanup, however old.
    await world.db.pg.query(`update public.media set created_at = now() - interval '3 days' where id = $1`, [mediaId])
    expect((await world.db.call<any>('cx_purge', {})).deletePaths).toEqual([])
    expect((await world.request('GET', `/v1/media/${mediaId}`, { token: b.token })).status).toBe(200)

    await world.db.pg.query(`update public.queue set expires_at = now() - interval '1 minute' where item_id = $1`, [message.id])
    expect(await world.pending(b)).toEqual([])
    expect((await world.refused('GET', `/v1/media/${mediaId}`, { token: b.token })).code).toBe('not_found')
    await world.db.pg.query(`update public.devices set last_seen_at = now() - interval '31 days' where user_id = $1`, [b.id])
    await world.db.pg.query(`update public.sent set created_at = now() - interval '31 days' where item_id = $1`, [message.id])
    const purged = await world.db.call<any>('cx_purge', {})
    expect(purged.deletePaths).toHaveLength(1)
    expect(await rows('select 1 from public.queue where item_id = $1', [message.id])).toEqual([])
    expect(await rows('select 1 from public.devices where user_id = $1', [b.id])).toEqual([])
    expect(await rows('select 1 from public.sent where item_id = $1', [message.id])).toEqual([])
  })

  it('un dispositivo que lleva 30 días sin verse no recibe nada nuevo, pero no pierde lo que ya esperaba', async () => {
    const a = await world.person('qi_a')
    const b = await world.person('qi_b')
    const tablet = await world.anotherDevice(b)
    const chat = await direct(a, b)
    const before = await send(a, chat.id)
    await world.db.pg.query(`update public.devices set last_seen_at = now() - interval '31 days' where user_id = $1 and id = $2`, [b.id, b.deviceId])
    // Its owner was away, not gone: the daily cleanup leaves the device while something waits for it.
    await world.db.call<any>('cx_purge', {})
    expect(await rows('select 1 from public.devices where user_id = $1 and id = $2', [b.id, b.deviceId])).toHaveLength(1)

    const after = await send(a, chat.id)
    expect((await world.pending(tablet)).map((i) => i.id)).toEqual([before.id, after.id])
    expect(await rows('select item_id from public.queue where user_id = $1 and device_id = $2', [b.id, b.deviceId])).toEqual([{ item_id: before.id }])
    // Back: it gets what was waiting, and from then on everything again.
    expect((await world.pending(b)).map((i) => i.id)).toEqual([before.id])

    // Nobody of that account seen in 30 days: what arrives waits for the first device that shows up.
    await world.db.pg.query(`update public.devices set last_seen_at = now() - interval '31 days' where user_id = $1`, [b.id])
    const alone = await send(a, chat.id)
    expect(await rows('select device_id from public.queue where user_id = $1 and item_id = $2', [b.id, alone.id])).toEqual([{ device_id: null }])
    await world.api('PUT', '/v1/device', { token: tablet.token, body: { id: tablet.deviceId } })
    expect((await world.pending(tablet)).map((i) => i.id)).toEqual([before.id, after.id, alone.id])
  })

  it('al eliminar la cuenta, lo suyo que seguía en camino se borra y lo que le esperaba también', async () => {
    const a = await world.person('qg_a')
    const b = await world.person('qg_b')
    const chat = await direct(a, b)
    await send(a, chat.id)
    await send(b, chat.id)
    await world.api('DELETE', '/v1/me', { token: a.token })
    expect(await rows('select 1 from public.queue where conversation_id = $1', [chat.id])).toEqual([])
    expect(await rows('select 1 from public.sent where conversation_id = $1', [chat.id])).toEqual([])
    expect(await rows('select 1 from public.devices where user_id = $1', [a.id])).toEqual([])
    expect(await world.pending(b)).toEqual([])
  })

  it('como mucho diez dispositivos por cuenta: el que lleva más sin verse sale', async () => {
    const a = await world.person('qh_a')
    await world.db.pg.query(`update public.devices set last_seen_at = now() - interval '2 days' where user_id = $1`, [a.id])
    for (let i = 0; i < 10; i++) await world.anotherDevice(a)
    const left = await rows('select id from public.devices where user_id = $1', [a.id])
    expect(left).toHaveLength(10)
    expect(left.map((d) => d.id)).not.toContain(a.deviceId)
  })
})

describe('editar, borrar y reaccionar en un chat 1 a 1', () => {
  it('editar: solo quien lo escribió, sellado, y durante 15 minutos', async () => {
    const a = await world.person('ea_a')
    const b = await world.person('ea_b')
    const chat = await direct(a, b)
    const keyA = await directKey(a.keys.privateKey, b.keys.publicKey, chat.id)
    const keyB = await directKey(b.keys.privateKey, a.keys.publicKey, chat.id)
    const message = await send(a, chat.id)
    await receive(b)

    const clientId = crypto.randomUUID()
    const sealed = await sealMessage(keyA, { v: 1, kind: 'edit', target: message.id, text: 'Texto corregido' }, chat.id, a.id, clientId)
    const done = await world.api('POST', `/v1/conversations/${chat.id}/actions`, { token: a.token, body: { kind: 'edit', clientId, messageId: message.id, ciphertext: sealed, keyVersions: [1, 1] } })
    expect(done.item).toMatchObject({ id: clientId, kind: 'edit', messageId: message.id, senderId: a.id })
    const items = await world.pending(b)
    expect(items).toEqual([expect.objectContaining({ id: clientId, kind: 'edit', messageId: message.id, senderId: a.id, clientId, ciphertext: sealed, keyVersions: [1, 1] })])
    expect(await openMessage(keyB, items[0]!.ciphertext, chat.id, items[0]!.senderId, items[0]!.clientId)).toEqual({ v: 1, kind: 'edit', target: message.id, text: 'Texto corregido' })
    // The same edit sent twice is delivered once.
    await world.ack(b, items)
    await world.api('POST', `/v1/conversations/${chat.id}/actions`, { token: a.token, body: { kind: 'edit', clientId, messageId: message.id, ciphertext: sealed } })
    expect(await world.pending(b)).toEqual([])

    // The other person cannot edit it, nobody edits what does not exist, and an edit needs its sealed text.
    expect((await refusedAct(b, chat.id, { kind: 'edit', messageId: message.id, ciphertext: junk() })).code).toBe('not_found')
    expect((await refusedAct(a, chat.id, { kind: 'edit', messageId: crypto.randomUUID(), ciphertext: junk() })).code).toBe('not_found')
    expect((await refusedAct(a, chat.id, { kind: 'edit', messageId: message.id })).status).toBe(400)
    // Nor a message of another chat through this one.
    const c = await world.person('ea_c')
    const other = await direct(a, c)
    expect((await refusedAct(a, other.id, { kind: 'edit', messageId: message.id, ciphertext: junk() })).code).toBe('not_found')

    await world.db.pg.query(`update public.sent set created_at = now() - interval '17 minutes' where item_id = $1`, [message.id])
    expect((await refusedAct(a, chat.id, { kind: 'edit', messageId: message.id, ciphertext: junk() })).code).toBe('too_late')
  })

  it('borrar para ambos: lo que no había llegado nunca llega, y su archivo se borra', async () => {
    const a = await world.person('eb_a')
    const b = await world.person('eb_b')
    const tablet = await world.anotherDevice(b)
    const chat = await direct(a, b)
    const { id: mediaId } = await world.api('POST', '/v1/media', { token: a.token, bytes: new Uint8Array(50).fill(3) })
    const message = await send(a, chat.id, { mediaIds: [mediaId] })
    await receive(b)

    // Only the author. The other person's attempt changes nothing.
    expect((await refusedAct(b, chat.id, { kind: 'delete', messageId: message.id, ciphertext: junk() })).code).toBe('not_found')
    expect((await world.pending(tablet)).map((i) => i.kind)).toEqual(['message'])

    const files = world.storage.files.size
    await act(a, chat.id, { kind: 'delete', messageId: message.id, ciphertext: junk(6) })
    // The phone that had it gets the order to delete; the tablet that did not gets only that order, never the message.
    expect((await world.pending(b)).map((i) => [i.kind, i.messageId])).toEqual([['delete', message.id]])
    expect((await world.pending(tablet)).map((i) => [i.kind, i.messageId])).toEqual([['delete', message.id]])
    expect(world.storage.files.size).toBe(files - 1)
    expect((await world.refused('GET', `/v1/media/${mediaId}`, { token: tablet.token })).code).toBe('not_found')
    expect(JSON.stringify(await rows('select body from public.queue where conversation_id = $1', [chat.id]))).not.toContain(message.ciphertext)
  })

  it('borrar para ambos se lleva también las ediciones y reacciones que iban detrás', async () => {
    const a = await world.person('ec_a')
    const b = await world.person('ec_b')
    const chat = await direct(a, b)
    const message = await send(a, chat.id)
    await act(a, chat.id, { kind: 'edit', messageId: message.id, ciphertext: junk(2) })
    const laptop = await world.anotherDevice(a)
    await act(b, chat.id, { kind: 'reaction', messageId: message.id, ciphertext: junk(3) })
    expect((await world.pending(b)).map((i) => i.kind)).toEqual(['message', 'edit'])
    expect((await world.pending(a)).map((i) => i.kind)).toEqual(['reaction'])
    await act(a, chat.id, { kind: 'delete', messageId: message.id, ciphertext: junk(4) })
    expect((await world.pending(b)).map((i) => i.kind)).toEqual(['delete'])
    expect((await world.pending(a)).map((i) => i.kind)).toEqual([])
    expect((await world.pending(laptop)).map((i) => i.kind)).toEqual(['delete'])
  })

  it('reacciones cifradas: llegan a los dos, solo cuenta la última, y bloqueado no se reacciona', async () => {
    const a = await world.person('ed_a')
    const b = await world.person('ed_b')
    const chat = await direct(a, b)
    const message = await send(a, chat.id)
    await receive(b)
    await act(b, chat.id, { kind: 'reaction', messageId: message.id, ciphertext: junk(1) })
    await act(b, chat.id, { kind: 'reaction', messageId: message.id, ciphertext: junk(2) })
    expect(await world.pending(a)).toEqual([expect.objectContaining({ kind: 'reaction', messageId: message.id, senderId: b.id, ciphertext: junk(2) })])
    await act(b, chat.id, { kind: 'reaction', messageId: message.id, ciphertext: null })
    expect((await world.pending(a)).map((i) => i.ciphertext)).toEqual([null])
    expect(await world.pending(b)).toEqual([])

    await world.api('PUT', `/v1/blocks/${b.id}`, { token: a.token })
    expect((await refusedAct(b, chat.id, { kind: 'reaction', messageId: message.id, ciphertext: junk(3) })).code).toBe('cannot_send')
    expect((await act(b, chat.id, { kind: 'reaction', messageId: message.id, ciphertext: null })).ok).toBe(true)
    // Blocked, the author still deletes for both but no longer edits.
    expect((await refusedAct(a, chat.id, { kind: 'edit', messageId: message.id, ciphertext: junk() })).code).toBe('cannot_send')
    expect((await act(a, chat.id, { kind: 'delete', messageId: message.id, ciphertext: junk() })).ok).toBe(true)
  })

  it('borrar para mí y vaciar el chat solo llegan a los otros dispositivos de quien lo hace', async () => {
    const a = await world.person('ee_a')
    const b = await world.person('ee_b')
    const tablet = await world.anotherDevice(b)
    const chat = await direct(a, b)
    const one = await send(a, chat.id)
    const two = await send(a, chat.id)
    await receive(b)
    await receive(tablet)
    const events = world.live.of(a.id, 'item').length

    // Which messages, only the same person's devices can read: it goes sealed and the server is not told.
    const hidden = junk(120)
    const hide = await act(b, chat.id, { kind: 'hide', ciphertext: hidden })
    expect(await world.pending(b)).toEqual([])
    expect(await world.pending(tablet)).toEqual([expect.objectContaining({ id: hide.item.id, kind: 'hide', messageId: null, senderId: b.id, ciphertext: hidden })])
    expect(JSON.stringify(await world.pending(tablet))).not.toContain(one.id)
    await receive(tablet)
    expect((await refusedAct(b, chat.id, { kind: 'hide', messageIds: [one.id, two.id], ciphertext: junk() })).status).toBe(400)
    expect((await refusedAct(b, chat.id, { kind: 'hide' })).status).toBe(400)

    const emptied = junk()
    await act(tablet, chat.id, { kind: 'clear', ciphertext: emptied })
    expect(await world.pending(tablet)).toEqual([])
    expect(await world.pending(b)).toEqual([expect.objectContaining({ kind: 'clear', conversationId: chat.id, messageId: null, ciphertext: emptied })])
    expect((await refusedAct(b, chat.id, { kind: 'clear' })).status).toBe(400)

    // The other person hears nothing of either.
    expect(await world.pending(a)).toEqual([])
    expect(world.live.of(a.id, 'item')).toHaveLength(events)
    // Emptied, it leaves the list until something new arrives.
    expect((await world.api('GET', '/v1/conversations', { token: b.token })).conversations).toHaveLength(0)
    await send(a, chat.id)
    expect((await world.api('GET', '/v1/conversations', { token: b.token })).conversations).toHaveLength(1)
  })

  it('una foto que caduca: la abre quien la recibe, y lo que quedaba en camino se borra', async () => {
    const a = await world.person('ef_a')
    const b = await world.person('ef_b')
    const tablet = await world.anotherDevice(b)
    const chat = await direct(a, b)
    const { id: mediaId } = await world.api('POST', '/v1/media', { token: a.token, bytes: new Uint8Array(50).fill(4) })
    const message = await send(a, chat.id, { mediaIds: [mediaId], ephemeral: true })
    await receive(b)
    expect((await refusedAct(a, chat.id, { kind: 'expire', messageId: message.id })).code).toBe('not_found')
    const files = world.storage.files.size
    await act(b, chat.id, { kind: 'expire', messageId: message.id })
    expect(world.storage.files.size).toBe(files - 1)
    expect(await world.pending(a)).toEqual([expect.objectContaining({ kind: 'expire', messageId: message.id, senderId: b.id })])
    expect((await world.pending(tablet)).map((i) => i.kind)).toEqual(['expire'])
  })

  it('nada de esto vale en un grupo ni para quien no está en el chat', async () => {
    const a = await world.person('eg_a')
    const b = await world.person('eg_b')
    const x = await world.person('eg_x')
    const chat = await direct(a, b)
    const message = await send(a, chat.id)
    for (const kind of ['edit', 'delete', 'reaction', 'expire']) {
      expect((await refusedAct(x, chat.id, { kind, messageId: message.id, ciphertext: junk() })).code).toBe('not_found')
    }
    expect((await refusedAct(x, chat.id, { kind: 'hide', ciphertext: junk() })).code).toBe('not_found')
    expect((await refusedAct(x, chat.id, { kind: 'clear', ciphertext: junk() })).code).toBe('not_found')
    expect((await refusedAct(a, chat.id, { kind: 'unsend', messageId: message.id })).status).toBe(400)
    const { conversation: group } = await world.api('POST', '/v1/groups', {
      token: a.token,
      body: { id: crypto.randomUUID(), title: 'Grupo', memberIds: [b.id], keys: [a, b].map((p) => ({ userId: p.id, wrappedKey: junk(9) })) },
    })
    expect((await refusedAct(a, group.id, { kind: 'delete', messageId: message.id, ciphertext: junk() })).code).toBe('invalid_request')
  })
})
