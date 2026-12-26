# Cifrado de extremo a extremo (protocolo v1)

Los teléfonos cifran y descifran. El servidor entrega cajas cerradas: no tiene ninguna clave que las abra. Las de los grupos las guarda; las de los chats 1 a 1 solo las tiene mientras esperan a ser entregadas (ver "Chats 1 a 1: solo en los dispositivos").

## Piezas

| Pieza | Cómo es |
| --- | --- |
| Identidad | Un par de claves X25519 por cuenta. La pública (32 bytes, base64) está en el perfil. La privada vive en el llavero del iPhone, sincronizada por iCloud si la persona lo tiene activado. |
| Clave de un chat 1 a 1 | `HKDF-SHA256(X25519(mi privada, su pública), salt = id del chat, info = "connectify/v1/direct")`, 32 bytes. |
| Clave propia de un chat | `HKDF-SHA256(X25519(mi privada, mi pública), salt = id del chat, info = "connectify/v1/self")`, 32 bytes. Solo la puede calcular quien tiene la clave privada de la cuenta: sirve para lo que un dispositivo le dice a los demás dispositivos de la misma persona. |
| Clave de un grupo | 32 bytes aleatorios por época. Cada miembro recibe su copia sellada con `HKDF-SHA256(X25519(quien la creó, miembro), salt = id del chat, info = "connectify/v1/group-wrap")`. Los mensajes usan `HKDF-SHA256(clave del grupo, salt = id del chat, info = "connectify/v1/group")`. |
| Sellado | AES-256-GCM con un nonce aleatorio de 12 bytes. La caja es `0x01 ‖ nonce ‖ texto cifrado ‖ etiqueta`, en base64 cuando viaja en JSON. |
| Archivos | Cada foto o nota de voz se sella con su propia clave aleatoria, que viaja dentro del mensaje. Datos asociados: `connectify/v1/file`. |

Los ids se pasan a minúsculas antes de usarlos como salt o como datos asociados.

## Datos asociados

Atan cada caja al sitio al que pertenece. Movida a otro chat, a otro autor o a otro mensaje, no se abre.

| Caja | Datos asociados |
| --- | --- |
| Mensaje, edición o borrado | `idChat|idAutor|clientId` (cada edición y cada borrado llevan un `clientId` propio) |
| Reacción | `idChat|idQuienReacciona|idMensaje|reaction` |
| Clave de grupo para un miembro | `idChat|época|idMiembro|wrap` |

## Lo que va dentro de un mensaje

```json
{ "v": 1, "kind": "text", "text": "Hola", "replyTo": "<id>", "effect": "beso" }
{ "v": 1, "kind": "photo", "media": [{ "id": "<id del archivo>", "key": "<base64>", "mime": "image/jpeg", "width": 1200, "height": 900, "thumbhash": "…" }] }
{ "v": 1, "kind": "voice", "media": [{ "id": "<id>", "key": "<base64>", "mime": "audio/mp4", "durationMs": 4200, "waveform": [3, 9, 14] }] }
```

En un chat 1 a 1, lo que se hace con un mensaje ya enviado viaja sellado igual que un mensaje:

```json
{ "v": 1, "kind": "edit", "target": "<id del mensaje>", "text": "Texto nuevo" }
{ "v": 1, "kind": "delete", "target": "<id del mensaje>" }
{ "v": 1, "kind": "hide", "targets": ["<id>", "<id>"] }
{ "v": 1, "kind": "clear", "through": 1798230000.123 }
```

`edit` y `delete` (eliminar para ambos) se sellan con la clave del chat. `hide` (eliminar para mí) y `clear` (vaciar el chat, hasta la fecha del mensaje más nuevo que tenía el dispositivo, en segundos Unix) se sellan con la clave propia del chat y solo van a los demás dispositivos de quien lo hace.

## Chats 1 a 1: solo en los dispositivos

El servidor no guarda los mensajes de un chat 1 a 1. Tiene una cola por dispositivo:

1. Cada dispositivo se da un id al azar, lo guarda en su llavero y se lo dice al servidor (`PUT /v1/device`).
2. Al enviar, el servidor deja la caja en la cola de cada dispositivo de las dos personas, menos el que envía.
3. Cada dispositivo pide su cola (`GET /v1/queue`), guarda el mensaje y sus archivos en disco y solo entonces lo confirma (`POST /v1/queue/ack`). El servidor borra esa fila, y el archivo cuando ya nadie lo espera.
4. Lo que no se confirma caduca a los 30 días. Un dispositivo que no aparece en 30 días deja de recibir cosas nuevas y se borra cuando ya no le espera nada; si vuelve, recoge lo que aún no había caducado. Si ningún dispositivo de la persona ha aparecido en ese tiempo, lo nuevo espera al primero que lo haga.

Del mensaje, al servidor le queda 30 días una línea sin contenido (autor, chat, fecha) para no entregar dos veces el mismo envío y para rechazar una edición o un borrado que no venga del autor o llegue pasados los 15 minutos de edición.

Editar, eliminar para ambos, reaccionar, eliminar para mí, vaciar el chat y abrir una foto que caduca pasan por la misma cola (`POST /v1/conversations/:id/actions`) y se borran al entregarse.

### Lo que comprueba cada dispositivo

El servidor entrega, pero su palabra sola no cambia ni borra nada. Antes de aplicar algo, el dispositivo comprueba:

| Llega | Se aplica solo si |
| --- | --- |
| Mensaje | El chat y el autor que dice la cola coinciden con los del mensaje, y no hay ya un mensaje con ese id. Una copia repetida nunca sustituye a la que está. |
| Edición | La caja se abre con la clave del chat a nombre de quien la envía, dice `edit` y apunta a ese mensaje; el mensaje es de esa misma persona, es de texto y no han pasado 15 minutos (más uno de margen). |
| Eliminar para ambos | La caja se abre a nombre de quien la envía, dice `delete` y apunta a ese mensaje, que es suyo. Si quien lo recibió ya lo había leído queda la marca "mensaje eliminado"; si no, desaparece. |
| Reacción | Quien la envía está en el chat. Va sellada a su nombre, así que nadie reacciona por otro. |
| Eliminar para mí, vaciar | La caja se abre con la clave propia del chat. Ni la otra persona ni el servidor pueden fabricarla, y el servidor no sabe a qué mensajes se refiere. |
| Foto que caduca abierta | La envía quien la recibió, no su autor, y el mensaje era de los que caducan. |

Un mensaje eliminado no vuelve aunque llegue tarde una copia: el dispositivo recuerda 45 días los ids eliminados.

Lo que dice la sincronización de los grupos (`/v1/sync`, historial, comprobación de lo que sigue existiendo) no toca nunca un chat 1 a 1.

### La base local

Un archivo SQLite por dispositivo, pensado para que otra plataforma (web, Android) pueda usar el mismo formato:

| Tabla | Columnas |
| --- | --- |
| `messages` | `id`, `conversation`, `seq`, `created` (segundos Unix), `sender`, `gone` (1 si solo queda la marca), `body` |
| `buried` | `id`, `by` (quién lo eliminó; vacío si fue "para mí"), `at` |
| `device_only` | `conversation`: los chats que solo viven en los dispositivos |
| `notes` | `name`, `value`: dueño de la base, cursor de sincronización, hasta cuándo se vació cada chat |

`body` es el mensaje en JSON tal como viajó (todavía cifrado de extremo a extremo), más la última edición (`edit`) y las reacciones, sellado otra vez con AES-256-GCM con una clave que solo tiene ese dispositivo y el id del mensaje como datos asociados. Fuera del sello solo está lo que el índice necesita.

Los archivos se guardan aparte, cada uno sellado con la misma clave del dispositivo.

Cerrar sesión no borra la base: se vuelve a abrir cuando entra la misma cuenta. Se borra si entra otra cuenta o si se elimina la cuenta. Hoy no se copia a ningún sitio: un teléfono nuevo empieza con los chats 1 a 1 vacíos.

## Grupos

- Cada cambio de miembros trae una época nueva. Quien añade o expulsa envía la clave nueva sellada para todos los que quedan, en la misma petición.
- Quien sale no puede crear la clave de los demás. El grupo queda marcado (`needsRotation`) y el siguiente miembro que escribe crea la época nueva antes de enviar.
- Si alguien cambia de clave de identidad, sus copias de las claves de grupo dejan de servirle y sus grupos quedan marcados igual.
- Con cada copia, el servidor anota la clave pública con la que se selló. Así un teléfono nuevo abre las claves de un grupo aunque quien las creó haya salido, cambiado de clave o borrado su cuenta. Si el teléfono no conocía esa clave pública, la del grupo le sirve solo para leer: antes de escribir crea una época nueva.
- Un miembro nuevo no recibe las claves de épocas anteriores: no puede leer lo que se dijo antes de entrar.

## Lo que el servidor sí ve

Quién escribe a quién, en qué chat, a qué hora, el tamaño de cada caja, si se entregó y se leyó, el nombre de los grupos y los perfiles. En un chat 1 a 1 ve también que alguien editó, eliminó para ambos o reaccionó a qué mensaje (por su id), y que alguien eliminó algo para sí o vació el chat, sin saber qué. No ve el texto, las fotos, las notas de voz ni las reacciones.

## Denuncias

El servidor no puede leer un mensaje denunciado. El teléfono de quien denuncia envía la copia descifrada junto con el motivo. Es lo único que llega a ver la moderación.

## Límites conocidos

- No hay cambio de clave en cada mensaje (ratchet). Si la clave privada de alguien se filtra, quien la tenga puede abrir los mensajes pasados de sus chats que consiga. De los chats 1 a 1 el servidor ya no tiene los entregados, así que solo quedarían expuestos los que estén en cola.
- En un chat 1 a 1 las dos personas comparten la misma clave, y los mensajes no llevan firma. Que un mensaje, una edición o un borrado es de quien dice lo garantizan dos cosas juntas: el servidor, que solo acepta lo que envía la sesión de su autor, y el sello, que solo pueden hacer las dos personas del chat. Un servidor comprometido no puede fabricar nada; tendría que ponerse de acuerdo con la otra persona del chat.
- Abrir una foto que caduca no va sellado: un servidor comprometido podría hacer que desapareciera antes de tiempo, nada más.
- La fecha de una edición la pone el servidor. Si mintiera, podría hacer pasar una edición hecha por su autor fuera de los 15 minutos.
- Un servidor comprometido puede no entregar o retrasar mensajes, como en cualquier servicio de mensajería, y volver a entregar una edición anterior del mismo autor para deshacer una posterior.
- La base local no tiene copia de seguridad todavía. Perder o cambiar el teléfono es perder los chats 1 a 1.
- La clave pública de cada persona la entrega el servidor. La app avisa cuando la clave de un contacto cambia, aunque el servidor no suba el número de versión, pero no hay todavía una pantalla para comparar claves en persona.
- Si se pierde la clave privada (teléfono nuevo sin llavero de iCloud), el historial anterior no se puede recuperar.
