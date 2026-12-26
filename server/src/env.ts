import type { InboxNamespace } from './inbox.ts'

/** Worker variables and secrets. Secrets are set in Cloudflare, never in the repo. */
export type AppEnv = {
  /** Supabase project of Connectify (secrets). Without them the Worker answers 503. */
  SUPABASE_URL?: string
  SUPABASE_SERVICE_ROLE_KEY?: string
  /** Bundle id of the iOS app: the audience of Apple's identity tokens and the APNs topic. */
  APPLE_BUNDLE_ID?: string
  APPLE_TEAM_ID?: string
  /** Sign in with Apple key (.p8 and its Key ID), to exchange and revoke grants (secrets). */
  APPLE_SIGNIN_KEY?: string
  APPLE_SIGNIN_KEY_ID?: string
  /** The domain passkeys belong to, such as connectify.erbinr.com. It must serve the association file with the app. Without it there are no passkeys. */
  PASSKEY_RP_ID?: string
  /** Google OAuth client ids that may sign in, separated by commas (the app's and the admin panel's). */
  GOOGLE_CLIENT_IDS?: string
  /**
   * 32 random bytes in base64 (secret): seals Apple's refresh tokens before they are stored, and gives
   * the key of the prints (prints.ts). Nobody can sign in without it. Changing it lifts every mark left by a deleted account.
   */
  TOKEN_SEAL_KEY?: string
  /** Apple push key (.p8, Key ID) (secrets). Without them nobody gets a notice. */
  APNS_KEY?: string
  APNS_KEY_ID?: string
  /** Cloudflare Realtime TURN key (secrets): the relay for calls. */
  TURN_KEY_ID?: string
  TURN_KEY_API_TOKEN?: string
  /** Shown in the legal pages and in the app. */
  CONTACT_EMAIL?: string
  /** "1" only on a laptop and in tests: lets /v1/auth/dev sign in without Apple or Google. */
  DEV_LOGIN?: string
  /** Durable Object binding (wrangler.jsonc). */
  INBOX?: InboxNamespace
}

export const SESSION_TTL_SECONDS = 90 * 24 * 60 * 60
/** What cx_sign_in gives a suspended account, only to delete itself. */
export const SUSPENDED_TTL_SECONDS = 60 * 60
export const MAX_BLOB_BYTES = 25 * 1024 * 1024
export const MAX_AVATAR_BYTES = 1024 * 1024
