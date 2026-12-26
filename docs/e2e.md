# Cifrado de extremo a extremo (protocolo v1)

Los teléfonos cifran y descifran. El servidor guarda y entrega cajas cerradas: no tiene ninguna clave que las abra.

## Piezas

| Pieza | Cómo es |
| --- | --- |
| Identidad | Un par de claves X25519 por cuenta. La pública (32 bytes, base64) está en el perfil. La privada vive en el llavero del iPhone, sincronizada por iCloud si la persona lo tiene activado. |
| Clave de un chat 1 a 1 | `HKDF-SHA256(X25519(mi privada, su pública), salt = id del chat, info = "connectify/v1/direct")`, 32 bytes. |
| Clave de un grupo | 32 bytes aleatorios por época. Cada miembro recibe su copia sellada con `HKDF-SHA256(X25519(quien la creó, miembro), salt = id del chat, info = "connectify/v1/group-wrap")`. Los mensajes usan `HKDF-SHA256(clave del grupo, salt = id del chat, info = "connectify/v1/group")`. |
| Sellado | AES-256-GCM con un nonce aleatorio de 12 bytes. La caja es `0x01 ‖ nonce ‖ texto cifrado ‖ etiqueta`, en base64 cuando viaja en JSON. |
| Archivos | Cada foto o nota de voz se sella con su propia clave aleatoria, que viaja dentro del mensaje. Datos asociados: `connectify/v1/file`. |

Los ids se pasan a minúsculas antes de usarlos como salt o como datos asociados.

## Datos asociados

Atan cada caja al sitio al que pertenece. Movida a otro chat, a otro autor o a otro mensaje, no se abre.

| Caja | Datos asociados |
| --- | --- |
| Mensaje | `idChat|idAutor|clientId` |
| Reacción | `idChat|idQuienReacciona|idMensaje|reaction` |
| Clave de grupo para un miembro | `idChat|época|idMiembro|wrap` |

## Lo que va dentro de un mensaje

```json
{ "v": 1, "kind": "text", "text": "Hola", "replyTo": "<id>", "effect": "beso" }
{ "v": 1, "kind": "photo", "media": [{ "id": "<id del archivo>", "key": "<base64>", "mime": "image/jpeg", "width": 1200, "height": 900, "thumbhash": "…" }] }
{ "v": 1, "kind": "voice", "media": [{ "id": "<id>", "key": "<base64>", "mime": "audio/mp4", "durationMs": 4200, "waveform": [3, 9, 14] }] }
```

## Grupos

- Cada cambio de miembros trae una época nueva. Quien añade o expulsa envía la clave nueva sellada para todos los que quedan, en la misma petición.
- Quien sale no puede crear la clave de los demás. El grupo queda marcado (`needsRotation`) y el siguiente miembro que escribe crea la época nueva antes de enviar.
- Si alguien cambia de clave de identidad, sus copias de las claves de grupo dejan de servirle y sus grupos quedan marcados igual.
- Con cada copia, el servidor anota la clave pública con la que se selló. Así un teléfono nuevo abre las claves de un grupo aunque quien las creó haya salido, cambiado de clave o borrado su cuenta. Si el teléfono no conocía esa clave pública, la del grupo le sirve solo para leer: antes de escribir crea una época nueva.
- Un miembro nuevo no recibe las claves de épocas anteriores: no puede leer lo que se dijo antes de entrar.

## Lo que el servidor sí ve

Quién escribe a quién, en qué chat, a qué hora, el tamaño de cada caja, si se entregó y se leyó, el nombre de los grupos y los perfiles. No ve el texto, las fotos, las notas de voz ni las reacciones.

## Denuncias

El servidor no puede leer un mensaje denunciado. El teléfono de quien denuncia envía la copia descifrada junto con el motivo. Es lo único que llega a ver la moderación.

## Límites conocidos

- No hay cambio de clave en cada mensaje (ratchet). Si la clave privada de alguien se filtra, quien la tenga puede abrir los mensajes pasados de sus chats que consiga del servidor.
- La clave pública de cada persona la entrega el servidor. La app avisa cuando la clave de un contacto cambia, aunque el servidor no suba el número de versión, pero no hay todavía una pantalla para comparar claves en persona.
- Si se pierde la clave privada (teléfono nuevo sin llavero de iCloud), el historial anterior no se puede recuperar.
