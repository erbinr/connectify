import { afterAll, beforeAll, describe, expect, it } from 'vitest'
import { generateKeyPair } from '../src/e2e.ts'
import { World } from './harness.ts'

let world: World
beforeAll(async () => {
  world = await World.create()
})
afterAll(() => world.close())

describe('cuenta', () => {
  it('sin sesión no entra a nada, y un token inventado tampoco', async () => {
    expect(await world.refused('GET', '/v1/me')).toEqual({ status: 401, code: 'unauthorized' })
    expect(await world.refused('GET', '/v1/friends', { token: 'x'.repeat(43) })).toEqual({ status: 401, code: 'unauthorized' })
  })

  it('el primer inicio de sesión crea la cuenta sin perfil, y hasta crearlo no puede usar la app', async () => {
    const session = await world.api('POST', '/v1/auth/dev', { body: { subject: 'nueva' } })
    expect(session.isNew).toBe(true)
    expect(session.user.onboarded).toBe(false)
    expect(session.user.username).toBeNull()
    expect(await world.refused('GET', '/v1/friends', { token: session.token })).toEqual({ status: 409, code: 'onboarding_required' })
    const again = await world.api('POST', '/v1/auth/dev', { body: { subject: 'nueva' } })
    expect(again.isNew).toBe(false)
    expect(again.user.id).toBe(session.user.id)
  })

  it('crear el perfil pide usuario válido, 13 años, clave y aceptar las normas', async () => {
    const { token } = await world.api('POST', '/v1/auth/dev', { body: { subject: 'perfil' } })
    const { publicKey } = await generateKeyPair()
    const base = { username: 'perfil_ok', birthDate: '2000-01-31', displayName: 'Perfil', publicKey, acceptTerms: true }
    const young = new Date()
    young.setFullYear(young.getFullYear() - 12)
    expect((await world.refused('POST', '/v1/me/onboard', { token, body: { ...base, acceptTerms: false } })).code).toBe('terms_required')
    expect((await world.refused('POST', '/v1/me/onboard', { token, body: { ...base, birthDate: young.toISOString().slice(0, 10) } })).code).toBe('too_young')
    expect((await world.refused('POST', '/v1/me/onboard', { token, body: { ...base, birthDate: '2000-02-31' } })).code).toBe('invalid_birth_date')
    expect((await world.refused('POST', '/v1/me/onboard', { token, body: { ...base, username: 'No Vale' } })).code).toBe('username_format')
    expect((await world.refused('POST', '/v1/me/onboard', { token, body: { ...base, username: 'admin' } })).code).toBe('username_not_allowed')
    expect((await world.refused('POST', '/v1/me/onboard', { token, body: { ...base, username: 'p0rn0_fan' } })).code).toBe('username_not_allowed')
    for (const username of ['admin1', 'soporte1', 'adminoficial', 'el_admin', 'supp0rt_team', 'ana_oficial', 'm0derador']) {
      expect((await world.refused('POST', '/v1/me/onboard', { token, body: { ...base, username } })).code, username).toBe('username_not_allowed')
    }
    for (const username of ['badminton_ana', 'economista', 'conocer_mundo']) {
      expect((await world.api('GET', `/v1/username-free?u=${username}`, { token })).free, username).toBe(true)
    }
    expect((await world.refused('POST', '/v1/me/onboard', { token, body: { ...base, publicKey: 'corta' } })).code).toBe('invalid_key')
    const done = await world.api('POST', '/v1/me/onboard', { token, body: base })
    expect(done.user).toMatchObject({ username: 'perfil_ok', displayName: 'Perfil', onboarded: true, birthDate: '2000-01-31', keyVersion: 1 })
    expect(done.user.pin).toMatch(/^[0-9AEIOU]{6}$/)
    expect((await world.refused('POST', '/v1/me/onboard', { token, body: base })).code).toBe('already_onboarded')
  })

  it('justo 13 años cumplidos hoy entra', async () => {
    const { token } = await world.api('POST', '/v1/auth/dev', { body: { subject: 'trece' } })
    const { publicKey } = await generateKeyPair()
    const day = new Date()
    day.setFullYear(day.getFullYear() - 13)
    const done = await world.api('POST', '/v1/me/onboard', { token, body: { username: 'trece', birthDate: day.toISOString().slice(0, 10), publicKey, acceptTerms: true } })
    expect(done.user.onboarded).toBe(true)
  })

  it('un usuario ocupado no se puede repetir, y el perfil se edita con el filtro de palabras', async () => {
    const ana = await world.person('ana')
    const { token } = await world.api('POST', '/v1/auth/dev', { body: { subject: 'otra' } })
    expect(await world.api('GET', '/v1/username-free?u=ana', { token })).toEqual({ free: false, reason: 'taken' })
    expect(await world.api('GET', '/v1/username-free?u=ana_2', { token })).toEqual({ free: true })
    const edited = await world.api('PATCH', '/v1/me', { token: ana.token, body: { displayName: 'Ana María', bio: 'Hola a todos', accentColor: '#FF8800', showLastSeen: false } })
    expect(edited.user).toMatchObject({ displayName: 'Ana María', bio: 'Hola a todos', accentColor: '#ff8800', showLastSeen: false })
    expect((await world.refused('PATCH', '/v1/me', { token: ana.token, body: { bio: 'vendo p.o.r.n.o barato' } })).code).toBe('bio_not_allowed')
    expect((await world.refused('PATCH', '/v1/me', { token: ana.token, body: { displayName: 'P U T A' } })).code).toBe('name_not_allowed')
    // Ordinary words that merely contain a banned one go through.
    for (const bio of ['Me encanta conocer gente', 'Estudio economía', 'Vendo artículos', 'Fan de Dickens y de las uvas (grapes)', 'Ignazio, de Scunthorpe', 'Me llamo Vergara']) {
      await world.api('PATCH', '/v1/me', { token: ana.token, body: { bio } })
    }
    for (const bio of ['desnudos gratis', 'los CULOS', 'superporno', 'c-u-l-o', 'put@s', 'p_u_t_a', 'Soy moderadora de Connectify']) {
      expect((await world.refused('PATCH', '/v1/me', { token: ana.token, body: { bio } })).code, bio).toBe('bio_not_allowed')
    }
    expect((await world.refused('PATCH', '/v1/me', { token: ana.token, body: { accentColor: 'rojo' } })).code).toBe('invalid_color')
  })

  it('la fecha de nacimiento y el PIN no salen en lo que ven los demás', async () => {
    const bea = await world.person('bea')
    const carl = await world.person('carl')
    await world.befriend(bea, carl)
    const { friends } = await world.api('GET', '/v1/friends', { token: carl.token })
    const seen = friends.find((friend: any) => friend.id === bea.id)
    expect(seen.username).toBe('bea')
    expect(seen.publicKey).toBe(bea.keys.publicKey)
    expect(seen).not.toHaveProperty('birthDate')
    expect(seen).not.toHaveProperty('pin')
    expect(seen).not.toHaveProperty('role')
  })

  it('el PIN se puede cambiar y el anterior deja de servir', async () => {
    const dani = await world.person('dani')
    const eva = await world.person('eva')
    const { user } = await world.api('POST', '/v1/me/pin', { token: dani.token })
    expect(user.pin).toMatch(/^[0-9AEIOU]{6}$/)
    expect(user.pin).not.toBe(dani.pin)
    expect((await world.refused('POST', '/v1/friends/requests', { token: eva.token, body: { pin: dani.pin } })).code).toBe('not_found')
    expect((await world.api('POST', '/v1/friends/requests', { token: eva.token, body: { pin: user.pin.toLowerCase() } })).status).toBe('sent')
  })

  it('cerrar sesión invalida el token', async () => {
    const fer = await world.person('fer')
    await world.api('POST', '/v1/sign-out', { token: fer.token })
    expect((await world.refused('GET', '/v1/me', { token: fer.token })).status).toBe(401)
  })

  it('la foto de perfil se guarda sin los datos de la cámara', async () => {
    const gala = await world.person('gala')
    const exif = Buffer.concat([Buffer.from('Exif\0\0'), Buffer.from('GPS 40.4168,-3.7038 iPhone')])
    const segment = (marker: number, data: Buffer) => Buffer.concat([Buffer.from([0xff, marker, (data.length + 2) >> 8, (data.length + 2) & 0xff]), data])
    const jpeg = Buffer.concat([
      Buffer.from([0xff, 0xd8]),
      segment(0xe0, Buffer.from('JFIF\0\x01\x01\0\0\x01\0\x01\0\0', 'latin1')),
      segment(0xe1, exif),
      segment(0xfe, Buffer.from('un comentario')),
      segment(0xdb, Buffer.alloc(65, 1)),
      segment(0xda, Buffer.from([1, 2, 3])),
      Buffer.from([9, 9, 9, 0xff, 0xd9]),
    ])
    const { user } = await world.api('PUT', '/v1/me/avatar', { token: gala.token, bytes: new Uint8Array(jpeg) })
    expect(user.avatarId).toMatch(/^[0-9a-f-]{36}$/)
    const stored = Buffer.from([...world.storage.files.values()].at(-1)!)
    expect(stored.includes('GPS')).toBe(false)
    expect(stored.includes('comentario')).toBe(false)
    expect(stored.includes('JFIF')).toBe(true)
    expect(stored.subarray(-2)).toEqual(Buffer.from([0xff, 0xd9]))
    const served = await world.request('GET', `/v1/media/${user.avatarId}`, { token: gala.token })
    expect(served.status).toBe(200)
    expect(served.headers.get('content-type')).toBe('image/jpeg')
    expect((await world.refused('PUT', '/v1/me/avatar', { token: gala.token, bytes: new Uint8Array([1, 2, 3, 4]) })).code).toBe('invalid_media')
    // Changing the photo deletes the one before from the bucket.
    const before = world.storage.files.size
    await world.api('PUT', '/v1/me/avatar', { token: gala.token, bytes: new Uint8Array(jpeg) })
    expect(world.storage.files.size).toBe(before)
  })

  it('borrar la cuenta se lleva perfil, sesiones, mensajes y archivos', async () => {
    const hugo = await world.person('hugo')
    const iris = await world.person('iris')
    await world.befriend(hugo, iris)
    const { conversation } = await world.api('POST', '/v1/conversations/direct', { token: hugo.token, body: { userId: iris.id } })
    const { id: mediaId } = await world.api('POST', '/v1/media', { token: hugo.token, bytes: new Uint8Array(64).fill(7) })
    await world.api('POST', `/v1/conversations/${conversation.id}/messages`, {
      token: hugo.token,
      body: { clientId: crypto.randomUUID(), ciphertext: Buffer.alloc(40, 1).toString('base64'), mediaIds: [mediaId] },
    })
    const files = world.storage.files.size
    const gone = await world.api('DELETE', '/v1/me', { token: hugo.token })
    expect(gone).toEqual({ ok: true })
    expect(world.live.forgotten).toEqual([hugo.id])
    expect(world.storage.files.size).toBe(files - 1)
    expect((await world.refused('GET', '/v1/me', { token: hugo.token })).status).toBe(401)
    for (const table of ['profiles', 'identities', 'sessions', 'messages', 'media']) {
      const column = table === 'profiles' ? 'id' : table === 'messages' ? 'sender_id' : table === 'media' ? 'owner_id' : 'user_id'
      const left = await world.db.pg.query<{ n: number }>(`select count(*)::int as n from public.${table} where ${column} = $1`, [hugo.id])
      expect(left.rows[0]!.n, table).toBe(0)
    }
    expect((await world.api('GET', '/v1/friends', { token: iris.token })).friends).toEqual([])
    expect(world.live.of(iris.id, 'user_gone')).toEqual([{ type: 'user_gone', userId: hugo.id }])
    // The same sign-in afterwards is a brand new account.
    const back = await world.api('POST', '/v1/auth/dev', { body: { subject: 'hugo' } })
    expect(back.isNew).toBe(true)
    expect(back.user.id).not.toBe(hugo.id)
  })
})
