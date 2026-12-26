import { afterAll, beforeAll, describe, expect, it } from 'vitest'
import { World, type Person } from './harness.ts'

let world: World
beforeAll(async () => {
  world = await World.create()
})
afterAll(() => world.close())

const junk = (fill = 5) => Buffer.alloc(40, fill).toString('base64')

/** A group: what the server still stores. A 1 to 1 chat never reaches /sync. */
async function group(owner: Person, others: Person[]) {
  const { conversation } = await world.api('POST', '/v1/groups', { token: owner.token, body: await groupBody(owner, others) })
  return conversation as Record<string, any>
}

async function send(person: Person, conversationId: string, epoch = 1) {
  const { message } = await world.api('POST', `/v1/conversations/${conversationId}/messages`, { token: person.token, body: { clientId: crypto.randomUUID(), ciphertext: junk(), epoch } })
  return message as Record<string, any>
}

const query = (cursor: Record<string, any>, limit?: number) =>
  `/v1/sync?since=${encodeURIComponent(cursor.since)}&after=${cursor.after}${limit ? `&limit=${limit}` : ''}`

describe('sincronizar los grupos con el teléfono', () => {
  it('sin punto de partida no trae mensajes, solo desde dónde seguir', async () => {
    const a = await world.person('s_a01')
    const b = await world.person('s_b01')
    const chat = await group(a, [b])
    await send(a, chat.id)
    const start = await world.api('GET', '/v1/sync', { token: b.token })
    expect(start.messages).toEqual([])
    expect(start.more).toBe(false)
    expect(Date.parse(start.since)).toBeLessThan(Date.now())
  })

  it('trae lo nuevo y lo que cambió, por páginas y sin saltarse nada', async () => {
    const a = await world.person('s_a02')
    const b = await world.person('s_b02')
    const chat = await group(a, [b])
    const sent = []
    for (let i = 0; i < 5; i++) sent.push(await send(a, chat.id))
    let cursor: Record<string, any> = { since: new Date(Date.now() - 3600_000).toISOString(), after: 0 }
    const seen: string[] = []
    for (let page = 0; page < 10; page++) {
      const answer = await world.api('GET', query(cursor, 2), { token: b.token })
      seen.push(...answer.messages.map((m: any) => m.id))
      cursor = answer
      if (!answer.more) break
    }
    expect(seen).toEqual(sent.map((m) => m.id))

    // Unsending and reacting bring the message back as a change.
    const quiet = { since: new Date(Date.now() + 1).toISOString(), after: 0 }
    await new Promise((done) => setTimeout(done, 5))
    expect((await world.api('GET', query(quiet), { token: b.token })).messages).toEqual([])
    await world.api('DELETE', `/v1/messages/${sent[0]!.id}`, { token: a.token })
    await world.api('PUT', `/v1/messages/${sent[1]!.id}/reaction`, { token: b.token, body: { ciphertext: junk(7) } })
    const changed = await world.api('GET', query(quiet), { token: b.token })
    expect(changed.messages.map((m: any) => m.id)).toEqual([sent[0]!.id, sent[1]!.id])
    expect(changed.messages[0].unsentAt).not.toBeNull()
    expect(changed.messages[1].reactions).toHaveLength(1)
    await world.api('PUT', `/v1/messages/${sent[1]!.id}/reaction`, { token: b.token, body: { ciphertext: null } })
    const again = await world.api('GET', query(quiet), { token: a.token })
    expect(again.messages.at(-1).id).toBe(sent[1]!.id)
    expect(again.messages.at(-1).reactions).toEqual([])
  })

  it('no trae chats ajenos, ni lo vaciado, ni lo eliminado para mí; y avisa de ambos', async () => {
    const a = await world.person('s_a03')
    const b = await world.person('s_b03')
    const c = await world.person('s_c03')
    const chat = await group(a, [b])
    const other = await group(a, [c])
    const since = { since: new Date(Date.now() - 3600_000).toISOString(), after: 0 }
    const first = await send(a, chat.id)
    const second = await send(a, chat.id)
    await send(a, other.id)
    expect((await world.api('GET', query(since), { token: b.token })).messages.map((m: any) => m.id)).toEqual([first.id, second.id])

    await world.api('POST', '/v1/messages/hide', { token: b.token, body: { ids: [first.id] } })
    const hidden = await world.api('GET', query(since), { token: b.token })
    expect(hidden.messages.map((m: any) => m.id)).toEqual([second.id])
    expect(hidden.hidden).toEqual([first.id])
    expect((await world.api('GET', `/v1/conversations/${chat.id}/seqs`, { token: b.token })).seqs).toEqual([second.seq])
    expect((await world.api('GET', `/v1/conversations/${chat.id}/seqs`, { token: a.token })).seqs).toEqual([first.seq, second.seq])
    expect((await world.api('GET', `/v1/conversations/${chat.id}/seqs?from=${second.seq}`, { token: a.token })).seqs).toEqual([second.seq])

    await world.api('PATCH', `/v1/conversations/${chat.id}`, { token: b.token, body: { clear: true } })
    const cleared = await world.api('GET', query(since), { token: b.token })
    expect(cleared.messages).toEqual([])
    expect(cleared.cleared.map((x: any) => x.conversationId)).toEqual([chat.id])
    const standing = await world.api('GET', `/v1/conversations/${chat.id}/seqs`, { token: b.token })
    expect(standing.seqs).toEqual([])
    expect(standing.clearedAt).not.toBeNull()
    // The other side keeps everything.
    expect((await world.api('GET', query(since), { token: a.token })).messages).toHaveLength(3)
  })

  it('quien no es del chat no puede preguntar qué mensajes siguen en pie', async () => {
    const a = await world.person('s_a04')
    const b = await world.person('s_b04')
    const c = await world.person('s_c04')
    const chat = await group(a, [b])
    await expect(world.api('GET', `/v1/conversations/${chat.id}/seqs`, { token: c.token })).rejects.toThrow()
    await expect(world.api('GET', '/v1/sync?since=ayer', { token: a.token })).rejects.toThrow()
  })

  it('al cerrar su cuenta quien escribió, sus mensajes dejan de estar en pie', async () => {
    const a = await world.person('s_a05')
    const b = await world.person('s_b05')
    const c = await world.person('s_c05')
    const { conversation: group } = await world.api('POST', '/v1/groups', { token: a.token, body: await groupBody(a, [b, c]) })
    const mine = await send(a, group.id, group.epoch)
    const theirs = await send(b, group.id, group.epoch)
    await world.api('DELETE', '/v1/me', { token: b.token })
    const { seqs } = await world.api('GET', `/v1/conversations/${group.id}/seqs`, { token: a.token })
    expect(seqs).toContain(mine.seq)
    expect(seqs).not.toContain(theirs.seq)
  })
})

async function groupBody(owner: Person, others: Person[]) {
  for (const other of others) await world.befriend(owner, other)
  return { id: crypto.randomUUID(), title: 'Grupo', memberIds: others.map((p) => p.id), keys: [owner, ...others].map((p) => ({ userId: p.id, wrappedKey: junk(9) })) }
}
