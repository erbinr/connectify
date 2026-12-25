# Connectify Chat

Chat privado para iPhone entre personas que se conocen: mensajes, fotos, notas de voz, grupos y videollamadas, cifrados de extremo a extremo. Sin publicidad y sin fines de lucro.

- No hay buscador de personas. Se añade a alguien por su usuario exacto o por su PIN, y esa persona acepta.
- El servidor guarda los mensajes cifrados y no puede leerlos. No guarda ubicación, IP ni datos EXIF.
- Bloquear, denunciar y borrar la cuenta están dentro de la app.

## Qué hay en este repo

| Carpeta | Qué es |
| --- | --- |
| `server/` | La API: un Worker de Cloudflare (Hono) con un Durable Object por cuenta para el tiempo real, sobre Postgres (Supabase). |
| `server/supabase/migrations/` | Las tablas y las reglas, como funciones SQL. Se aplican a mano, nunca de forma automática. |
| `ios/Packages/ConnectifyCore` | El núcleo de la app: API, cifrado y conexión en vivo. Sus tests también corren en Linux (`swift test`); con `CONNECTIFY_TEST_URL=http://127.0.0.1:8787` hacen el recorrido completo contra `npm run dev`. |
| `ios/Connectify` | Las pantallas (SwiftUI, iOS 17 o posterior). |
| `docs/` | El protocolo de cifrado y sus vectores de prueba. |

El panel de administración es una web aparte, en el repo `connectify-admin`.

## App

El proyecto de Xcode se genera con [XcodeGen](https://github.com/yonaskolb/XcodeGen) y no se guarda en el repo:

```sh
cd ios
xcodegen generate
open Connectify.xcodeproj
```

Para usar el servidor local, activa la variable `CONNECTIFY_API` en el esquema. La pantalla de entrada enseña entonces un campo para cuentas de pruebas, sin Apple ni Google.

## Servidor

```sh
cd server
npm install
npm test          # arranca un Postgres en memoria con las migraciones reales
npm run dev       # API en http://127.0.0.1:8787, con datos en memoria
npm run build     # comprueba tipos y empaqueta el Worker sin desplegar
```

Cada petición es una llamada a una función SQL (`cx_*`) que recibe el hash de la sesión, así que cada petición es una transacción y las reglas están en un solo sitio. Los tests corren ese mismo SQL en [PGlite](https://pglite.dev), un Postgres dentro de Node.

### Configuración

Las variables van en `wrangler.jsonc`. Los secretos se ponen en Cloudflare (`wrangler secret put`) y nunca en el repo:

| Secreto | Para qué |
| --- | --- |
| `SUPABASE_URL`, `SUPABASE_SERVICE_ROLE_KEY` | La base de datos y el bucket privado. |
| `APPLE_SIGNIN_KEY`, `APPLE_SIGNIN_KEY_ID` | Revocar el acceso de Apple al borrar una cuenta. |
| `TOKEN_SEAL_KEY` | 32 bytes aleatorios en base64. Sella lo que se guarda del acceso de Apple. |
| `APNS_KEY`, `APNS_KEY_ID` | Enviar avisos al iPhone. |
| `TURN_KEY_ID`, `TURN_KEY_API_TOKEN` | El relay de las llamadas (Cloudflare Realtime). |

### Páginas públicas

`/privacidad`, `/normas` y `/soporte` las sirve el propio Worker. La política de privacidad describe lo que hace el código: si un cambio altera qué se guarda o quién puede verlo, el texto cambia en el mismo PR.

## Cifrado

Está descrito en [docs/e2e.md](docs/e2e.md). La implementación de referencia es `server/src/e2e.ts` y la app tiene que dar los mismos resultados para `docs/e2e-vectors.json`.
