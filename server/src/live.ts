/** Reaching the open apps of an account: its Inbox object in production, a list in tests. */

import { INBOX_ORIGIN, OWNER_HEADER, type InboxNamespace, type Presence } from './inbox.ts'

export type LiveEvent = { type: string; [key: string]: unknown }
export type Addressed = { to: string; event: LiveEvent }

export interface Live {
  /** transient: typing and presence, which are not worth numbering. */
  deliver(userId: string, events: LiveEvent[], transient?: boolean): Promise<void>
  /** watcher: that account is told when this one comes and goes, for two minutes. */
  presence(userId: string, watcher: string | null): Promise<Presence>
  connect(userId: string, request: Request): Promise<Response>
  /** The account is gone: closes its connections and erases what was noted about it. */
  forget(userId: string): Promise<void>
}

export class InboxLive implements Live {
  private readonly namespace: InboxNamespace
  constructor(namespace: InboxNamespace) {
    this.namespace = namespace
  }

  private stub(userId: string) {
    return this.namespace.get(this.namespace.idFromName(userId))
  }

  async deliver(userId: string, events: LiveEvent[], transient = false): Promise<void> {
    const response = await this.stub(userId).fetch(`${INBOX_ORIGIN}/notify`, {
      method: 'POST',
      headers: { 'content-type': 'application/json' },
      body: JSON.stringify({ events, transient }),
    })
    await response.body?.cancel()
  }

  async presence(userId: string, watcher: string | null): Promise<Presence> {
    const response = watcher
      ? await this.stub(userId).fetch(`${INBOX_ORIGIN}/watch`, { method: 'POST', headers: { 'content-type': 'application/json' }, body: JSON.stringify({ watcher }) })
      : await this.stub(userId).fetch(`${INBOX_ORIGIN}/presence`)
    return (await response.json()) as Presence
  }

  async forget(userId: string): Promise<void> {
    const response = await this.stub(userId).fetch(`${INBOX_ORIGIN}/forget`, { method: 'POST' })
    await response.body?.cancel()
    if (!response.ok) throw new Error(`Inbox respondió ${response.status}`)
  }

  connect(userId: string, request: Request): Promise<Response> {
    const headers = new Headers({ upgrade: request.headers.get('upgrade') ?? '', [OWNER_HEADER]: userId })
    for (const name of ['connection', 'sec-websocket-key', 'sec-websocket-version', 'sec-websocket-protocol', 'sec-websocket-extensions']) {
      const value = request.headers.get(name)
      if (value) headers.set(name, value)
    }
    return this.stub(userId).fetch(new Request(`${INBOX_ORIGIN}/connect`, { headers }))
  }
}

export class MemoryLive implements Live {
  readonly sent: Array<{ userId: string; event: LiveEvent; transient: boolean }> = []
  readonly online = new Set<string>()
  readonly forgotten: string[] = []

  async deliver(userId: string, events: LiveEvent[], transient = false): Promise<void> {
    for (const event of events) this.sent.push({ userId, event, transient })
  }

  async presence(userId: string): Promise<Presence> {
    return { online: this.online.has(userId), lastSeenAt: null }
  }

  async connect(): Promise<Response> {
    return Response.json({ error: 'WebSocket no disponible aquí.' }, { status: 501 })
  }

  async forget(userId: string): Promise<void> {
    this.forgotten.push(userId)
  }

  /** Events of one type that reached one account, oldest first. */
  of(userId: string, type: string): LiveEvent[] {
    return this.sent.filter((entry) => entry.userId === userId && entry.event.type === type).map((entry) => entry.event)
  }
}

/** Groups {to, event} pairs by account, keeping their order. */
export function byAccount(events: Addressed[]): Map<string, LiveEvent[]> {
  const grouped = new Map<string, LiveEvent[]>()
  for (const { to, event } of events) {
    const list = grouped.get(to)
    if (list) list.push(event)
    else grouped.set(to, [event])
  }
  return grouped
}
