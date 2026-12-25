import { readFileSync } from 'node:fs'
import { describe, expect, it } from 'vitest'
import { directKey, generateKeyPair, groupMessageKey, importKeyPair, messageAad, openBytes, openFile, openMessage, sealBytes, sealMessage, unwrapGroupKey } from '../src/e2e.ts'

/** The same file the iOS tests read: both sides have to agree on every byte. */
const vectors = JSON.parse(readFileSync(new URL('../../docs/e2e-vectors.json', import.meta.url), 'utf8'))
const bytes = (base64: string) => Uint8Array.from(Buffer.from(base64, 'base64'))

describe('cifrado de extremo a extremo, vectores fijos', () => {
  it('la clave pública sale de la privada', async () => {
    expect((await importKeyPair(vectors.alice.privateKey)).publicKey).toBe(vectors.alice.publicKey)
    expect((await importKeyPair(vectors.bob.privateKey)).publicKey).toBe(vectors.bob.publicKey)
  })

  it('los dos lados derivan la misma clave del chat y Bob abre lo que selló Alice', async () => {
    const alice = await importKeyPair(vectors.alice.privateKey)
    const bob = await importKeyPair(vectors.bob.privateKey)
    const bobKey = await directKey(bob.privateKey, alice.publicKey, vectors.conversationId)
    expect(await openMessage(bobKey, vectors.direct.ciphertext, vectors.conversationId, vectors.alice.id, vectors.clientId)).toEqual(vectors.direct.payload)
    // With the same nonce, sealing gives the same bytes: the format is pinned.
    const aliceKey = await directKey(alice.privateKey, bob.publicKey, vectors.conversationId)
    const again = await sealBytes(aliceKey, new TextEncoder().encode(JSON.stringify(vectors.direct.payload)), messageAad(vectors.conversationId, vectors.alice.id, vectors.clientId), bytes(vectors.direct.nonce))
    expect(Buffer.from(again).toString('base64')).toBe(vectors.direct.ciphertext)
    // The chat id is compared in lowercase, whatever case the phone holds it in.
    expect(await openMessage(bobKey, vectors.direct.ciphertext, vectors.conversationId.toUpperCase(), vectors.alice.id.toUpperCase(), vectors.clientId)).toEqual(vectors.direct.payload)
  })

  it('Bob desenvuelve la clave del grupo y abre un mensaje del grupo', async () => {
    const bob = await importKeyPair(vectors.bob.privateKey)
    const groupKey = await unwrapGroupKey(bob.privateKey, vectors.alice.publicKey, vectors.group.wrappedForBobByAlice, vectors.conversationId, vectors.group.epoch, vectors.bob.id)
    expect(Buffer.from(groupKey!).toString('base64')).toBe(vectors.group.groupKey)
    expect(await unwrapGroupKey(bob.privateKey, vectors.alice.publicKey, vectors.group.wrappedForBobByAlice, vectors.conversationId, vectors.group.epoch + 1, vectors.bob.id)).toBeNull()
    const key = await groupMessageKey(groupKey!, vectors.conversationId)
    expect(await openMessage(key, vectors.group.ciphertext, vectors.conversationId, vectors.alice.id, vectors.clientId)).toEqual(vectors.group.payload)
  })

  it('un archivo se abre con su clave y con ninguna otra', async () => {
    expect(new TextDecoder().decode((await openFile(bytes(vectors.file.blob), vectors.file.key))!)).toBe(vectors.file.plaintextUtf8)
    expect(await openFile(bytes(vectors.file.blob), Buffer.alloc(32, 1).toString('base64'))).toBeNull()
  })
})

describe('cifrado de extremo a extremo, propiedades', () => {
  it('cada sellado usa un nonce nuevo: el mismo texto no da dos veces lo mismo', async () => {
    const a = await generateKeyPair()
    const b = await generateKeyPair()
    const id = crypto.randomUUID()
    const key = await directKey(a.privateKey, b.publicKey, id)
    const one = await sealMessage(key, { v: 1, kind: 'text', text: 'igual' }, id, 'a', 'c')
    const two = await sealMessage(key, { v: 1, kind: 'text', text: 'igual' }, id, 'a', 'c')
    expect(one).not.toBe(two)
  })

  it('un bit cambiado, una versión desconocida o una caja corta no se abren', async () => {
    const a = await generateKeyPair()
    const b = await generateKeyPair()
    const key = await directKey(a.privateKey, b.publicKey, 'chat')
    const box = await sealBytes(key, new TextEncoder().encode('hola'), 'aad')
    expect(new TextDecoder().decode((await openBytes(key, box, 'aad'))!)).toBe('hola')
    const flipped = box.slice()
    flipped[20]! ^= 1
    expect(await openBytes(key, flipped, 'aad')).toBeNull()
    const versioned = box.slice()
    versioned[0] = 2
    expect(await openBytes(key, versioned, 'aad')).toBeNull()
    expect(await openBytes(key, box.slice(0, 20), 'aad')).toBeNull()
    expect(await openBytes(key, box, 'otro')).toBeNull()
  })

  it('la clave de un chat no sirve en otro chat de las mismas dos personas', async () => {
    const a = await generateKeyPair()
    const b = await generateKeyPair()
    const one = await directKey(a.privateKey, b.publicKey, 'chat-1')
    const other = await directKey(b.privateKey, a.publicKey, 'chat-2')
    const sealed = await sealMessage(one, { v: 1, kind: 'text', text: 'x' }, 'chat-1', 'a', 'c')
    expect(await openMessage(other, sealed, 'chat-1', 'a', 'c')).toBeNull()
  })
})
