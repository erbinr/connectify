import { afterAll, beforeAll, describe, expect, it } from 'vitest'
import { World } from './harness.ts'

let world: World
beforeAll(async () => {
  world = await World.create()
})
afterAll(() => world.close())

describe('contactos', () => {
  it('se añade por usuario exacto o por PIN, y la otra persona acepta', async () => {
    const ana = await world.person('f_ana')
    const beto = await world.person('f_beto')
    const sent = await world.api('POST', '/v1/friends/requests', { token: ana.token, body: { username: '@F_Beto' } })
    expect(sent.status).toBe('sent')
    expect(world.live.of(beto.id, 'friend_request')).toHaveLength(1)
    expect((await world.api('GET', '/v1/friends', { token: beto.token })).incoming.map((u: any) => u.id)).toEqual([ana.id])
    expect((await world.api('GET', '/v1/friends', { token: ana.token })).outgoing.map((u: any) => u.id)).toEqual([beto.id])
    // Not friends yet: no chat.
    expect((await world.refused('POST', '/v1/conversations/direct', { token: ana.token, body: { userId: beto.id } })).code).toBe('not_found')
    const accepted = await world.api('POST', `/v1/friends/${ana.id}/respond`, { token: beto.token, body: { accept: true } })
    expect(accepted.status).toBe('friends')
    expect(world.live.of(ana.id, 'friend_accepted')).toHaveLength(1)
    expect((await world.api('GET', '/v1/friends', { token: ana.token })).friends.map((u: any) => u.id)).toEqual([beto.id])
  })

  it('no hay búsqueda por partes: medio usuario no encuentra a nadie', async () => {
    const ana = await world.person('g_ana')
    await world.person('g_bernardo')
    expect((await world.refused('POST', '/v1/friends/requests', { token: ana.token, body: { username: 'g_bern' } })).code).toBe('not_found')
    expect((await world.refused('POST', '/v1/friends/requests', { token: ana.token, body: { username: 'g_ana' } })).code).toBe('not_found')
    expect((await world.refused('POST', '/v1/friends/requests', { token: ana.token, body: {} })).status).toBe(400)
    expect((await world.refused('POST', '/v1/friends/requests', { token: ana.token, body: { username: 'a', pin: 'b' } })).status).toBe(400)
  })

  it('si los dos se piden, la segunda solicitud acepta la primera', async () => {
    const a = await world.person('h_a12')
    const b = await world.person('h_b12')
    await world.api('POST', '/v1/friends/requests', { token: a.token, body: { username: b.username } })
    expect((await world.api('POST', '/v1/friends/requests', { token: b.token, body: { pin: a.pin } })).status).toBe('friends')
  })

  it('rechazar borra la solicitud y se puede volver a pedir', async () => {
    const a = await world.person('i_a12')
    const b = await world.person('i_b12')
    await world.api('POST', '/v1/friends/requests', { token: a.token, body: { username: b.username } })
    expect((await world.api('POST', `/v1/friends/${a.id}/respond`, { token: b.token, body: { accept: false } })).status).toBe('declined')
    expect((await world.api('GET', '/v1/friends', { token: a.token })).outgoing).toEqual([])
    expect((await world.api('POST', '/v1/friends/requests', { token: a.token, body: { username: b.username } })).status).toBe('sent')
    // Nobody can accept their own request.
    expect((await world.refused('POST', `/v1/friends/${b.id}/respond`, { token: a.token, body: { accept: true } })).code).toBe('not_found')
  })

  it('cinco PIN fallados bloquean más intentos durante un rato, también con el PIN bueno', async () => {
    const a = await world.person('j_a12')
    const b = await world.person('j_b12')
    for (let i = 0; i < 5; i++) {
      expect((await world.refused('POST', '/v1/friends/requests', { token: a.token, body: { pin: 'ZZZZZ' + i } })).code).toBe('not_found')
    }
    expect(await world.refused('POST', '/v1/friends/requests', { token: a.token, body: { pin: b.pin } })).toEqual({ status: 429, code: 'rate_limited' })
    // Someone else is not affected.
    expect((await world.api('POST', '/v1/friends/requests', { token: b.token, body: { pin: a.pin } })).status).toBe('sent')
  })

  it('veinte solicitudes al día como mucho', async () => {
    const a = await world.person('k_a12')
    for (let i = 0; i < 20; i++) {
      const other = await world.person(`k_o${i}`)
      await world.api('POST', '/v1/friends/requests', { token: a.token, body: { username: other.username } })
    }
    const last = await world.person('k_last')
    expect((await world.refused('POST', '/v1/friends/requests', { token: a.token, body: { username: last.username } })).code).toBe('rate_limited')
  })

  it('bloquear corta la amistad, el chat y las solicitudes, sin delatar el bloqueo', async () => {
    const a = await world.person('l_a12')
    const b = await world.person('l_b12')
    await world.befriend(a, b)
    const { conversation } = await world.api('POST', '/v1/conversations/direct', { token: a.token, body: { userId: b.id } })
    const send = (token: string) =>
      world.refused('POST', `/v1/conversations/${conversation.id}/messages`, { token, body: { clientId: crypto.randomUUID(), ciphertext: Buffer.alloc(40, 2).toString('base64') } })
    expect((await send(b.token)).status).toBe(200)
    await world.api('PUT', `/v1/blocks/${b.id}`, { token: a.token })
    expect((await world.api('GET', '/v1/blocks', { token: a.token })).blocked.map((u: any) => u.id)).toEqual([b.id])
    expect((await world.api('GET', '/v1/friends', { token: b.token })).friends).toEqual([])
    expect((await send(b.token)).code).toBe('cannot_send')
    expect((await send(a.token)).code).toBe('cannot_send')
    // The blocked person gets the same answer as for someone who does not exist, by username and by PIN.
    expect((await world.refused('POST', '/v1/friends/requests', { token: b.token, body: { username: a.username } })).code).toBe('not_found')
    expect((await world.refused('POST', '/v1/friends/requests', { token: b.token, body: { pin: a.pin } })).code).toBe('not_found')
    expect((await world.api('GET', `/v1/conversations/${conversation.id}`, { token: b.token })).conversation.canSend).toBe(false)
    // Unblocking does not bring the friendship back.
    await world.api('DELETE', `/v1/blocks/${b.id}`, { token: a.token })
    expect((await world.api('GET', '/v1/friends', { token: a.token })).friends).toEqual([])
    expect((await world.api('POST', '/v1/friends/requests', { token: b.token, body: { username: a.username } })).status).toBe('sent')
  })

  it('favoritos solo entre contactos', async () => {
    const a = await world.person('m_a12')
    const b = await world.person('m_b12')
    expect((await world.refused('PUT', `/v1/friends/${b.id}/favorite`, { token: a.token, body: { on: true } })).code).toBe('not_found')
    await world.befriend(a, b)
    await world.api('PUT', `/v1/friends/${b.id}/favorite`, { token: a.token, body: { on: true } })
    expect((await world.api('GET', '/v1/friends', { token: a.token })).friends[0].favorite).toBe(true)
    expect((await world.api('GET', '/v1/friends', { token: b.token })).friends[0].favorite).toBe(false)
  })

  it('denunciar a una persona, un mensaje o un grupo guarda lo que envía quien denuncia', async () => {
    const a = await world.person('n_a12')
    const b = await world.person('n_b12')
    await world.befriend(a, b)
    // A group message: the server keeps its row. A 1 to 1 message lives only on the phones.
    const { conversation } = await world.api('POST', '/v1/groups', {
      token: a.token,
      body: { id: crypto.randomUUID(), title: 'Grupo', memberIds: [b.id], keys: [a, b].map((p) => ({ userId: p.id, wrappedKey: Buffer.alloc(40, 9).toString('base64') })) },
    })
    const { message } = await world.api('POST', `/v1/conversations/${conversation.id}/messages`, {
      token: b.token,
      body: { clientId: crypto.randomUUID(), ciphertext: Buffer.alloc(40, 3).toString('base64'), epoch: conversation.epoch },
    })
    const report = await world.api('POST', '/v1/reports', {
      token: a.token,
      body: { targetKind: 'message', conversationId: conversation.id, messageId: message.id, reason: 'harassment', details: 'Me insulta', snapshot: { text: 'texto descifrado' } },
    })
    const row = await world.db.pg.query<any>('select * from public.reports where id = $1', [report.id])
    expect(row.rows[0]).toMatchObject({ reporter_id: a.id, target_user_id: b.id, target_kind: 'message', reason: 'harassment', status: 'open' })
    expect(row.rows[0].snapshot).toMatchObject({ text: 'texto descifrado', profile: { username: 'n_b12' } })
    // Your own message, or one from a chat you are not in, cannot be reported.
    const c = await world.person('n_c12')
    const base = { targetKind: 'message', conversationId: conversation.id, messageId: message.id, reason: 'spam' }
    expect((await world.refused('POST', '/v1/reports', { token: b.token, body: base })).code).toBe('not_found')
    expect((await world.refused('POST', '/v1/reports', { token: c.token, body: base })).code).toBe('not_found')
    expect((await world.api('POST', '/v1/reports', { token: c.token, body: { targetKind: 'user', targetUserId: a.id, reason: 'spam' } })).ok).toBe(true)
    expect((await world.refused('POST', '/v1/reports', { token: c.token, body: { targetKind: 'user', targetUserId: a.id, reason: 'porque sí' } })).status).toBe(400)
  })
})
