export type ErrorDetail = {
  /** Where in the code it happened, for the error log. */
  point?: string
  upstream?: string
  context?: Record<string, unknown>
  /** Stable code for the app, such as "username_taken". Not the HTTP status. */
  code?: string
  cause?: unknown
}

export class HttpError extends Error {
  readonly status: number
  readonly point?: string
  readonly upstream?: string
  readonly context?: Record<string, unknown>
  readonly code?: string

  constructor(status: number, message: string, detail?: ErrorDetail) {
    super(message, detail?.cause === undefined ? undefined : { cause: detail.cause })
    this.name = 'HttpError'
    this.status = status
    this.point = detail?.point
    this.upstream = detail?.upstream
    this.context = detail?.context
    this.code = detail?.code
  }
}

/** What the app shows for each code the database raises. Latin American Spanish. */
const RULES: Record<string, [status: number, message: string]> = {
  unauthorized: [401, 'Tu sesión ha caducado. Vuelve a entrar.'],
  suspended: [403, 'Esta cuenta está suspendida. Escríbenos si crees que es un error.'],
  signup_blocked: [403, 'No puedes crear una cuenta nueva con este acceso. Escríbenos si crees que es un error.'],
  signup_limit: [429, 'Se crearon muchas cuentas desde esta conexión. Inténtalo mañana o desde otra red.'],
  account_changed: [409, 'Tu cuenta cambió mientras tanto. Inténtalo otra vez.'],
  onboarding_required: [409, 'Termina de crear tu perfil para continuar.'],
  already_onboarded: [409, 'Tu perfil ya está creado.'],
  terms_required: [400, 'Tienes que aceptar las normas de uso para continuar.'],
  invalid_birth_date: [400, 'Revisa tu fecha de nacimiento.'],
  too_young: [403, 'Necesitas tener al menos 13 años para usar Connectify.'],
  username_format: [400, 'El usuario debe tener entre 3 y 20 letras minúsculas, números o guion bajo.'],
  username_not_allowed: [400, 'Ese usuario no está permitido. Prueba con otro.'],
  username_taken: [409, 'Ese usuario ya está en uso. Prueba con otro.'],
  name_not_allowed: [400, 'Ese nombre no está permitido.'],
  bio_not_allowed: [400, 'Esa descripción no está permitida.'],
  title_not_allowed: [400, 'Ese nombre de grupo no está permitido.'],
  invalid_color: [400, 'Ese color no es válido.'],
  invalid_key: [400, 'La clave de cifrado no es válida.'],
  invalid_token: [400, 'El identificador del dispositivo no es válido.'],
  invalid_request: [400, 'La solicitud no es válida.'],
  invalid_members: [400, 'Solo puedes añadir a tus contactos, hasta 50 personas por grupo.'],
  invalid_media: [400, 'El archivo adjunto no es válido.'],
  keys_mismatch: [409, 'El grupo cambió mientras tanto. Inténtalo otra vez.'],
  stale_epoch: [409, 'El grupo cambió mientras tanto. Inténtalo otra vez.'],
  device_required: [409, 'Actualiza la app para seguir recibiendo mensajes.'],
  too_late: [409, 'Ya pasó el tiempo para editar este mensaje.'],
  cannot_send: [403, 'Ya no puedes escribir en este chat.'],
  forbidden: [403, 'No tienes permiso para hacer eso.'],
  challenge_expired: [400, 'Tardó demasiado. Vuelve a intentarlo.'],
  passkey_invalid: [400, 'No pudimos comprobar tu passkey. Inténtalo otra vez.'],
  passkey_limit: [400, 'Ya tienes el máximo de passkeys. Quita una para añadir otra.'],
  last_sign_in: [409, 'Es tu única forma de entrar. Añade otra antes de quitarla.'],
  not_found: [404, 'No lo hemos encontrado.'],
  rate_limited: [429, 'Demasiados intentos. Espera un poco y vuelve a probar.'],
}

export function ruleError(code: string, point: string): HttpError {
  const rule = RULES[code]
  if (rule) return new HttpError(rule[0], rule[1], { code, point })
  return new HttpError(500, 'Algo ha fallado.', { code, point, context: { unknownRule: code } })
}
