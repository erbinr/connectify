# Moderación

Todavía no hay panel. Mientras tanto, las denuncias se resuelven en el editor SQL de Supabase.

## Ver las abiertas

```sql
select id, created_at, target_kind, reason, details, snapshot, target_user_id
from public.reports where status = 'open' order by created_at;
```

`snapshot` trae el perfil denunciado y, si quien denuncia aceptó compartirlo, el texto del mensaje. Las fotos y
los audios están en el bucket `media`, en `reports/<id de la denuncia>/`:

```sql
select storage_path, content_type from public.report_media where report_id = '<id>';
```

El servidor no puede comprobar que el texto sea el que se envió: los chats van cifrados y la copia sale del
teléfono de quien denuncia. Conviene mirar si hay más denuncias antes de suspender.

## Resolver

```sql
select public.cx_resolve_report('<id>', 'dismissed');                       -- se descarta
select public.cx_resolve_report('<id>', 'actioned');                        -- se confirma, la cuenta sigue
select public.cx_resolve_report('<id>', 'actioned', true, 'Motivo breve');  -- se confirma y se suspende
```

Llamarla otra vez con la otra decisión la cambia. Así se levanta también el veto de una cuenta ya borrada.
Cambiarla a `dismissed` no quita una suspensión; para eso:

```sql
update public.profiles set status = 'active', suspended_reason = null where id = '<id de la cuenta>';
```

## Qué pasa con una cuenta denunciada que se borra

| Al borrarse | Marca | Duración |
| --- | --- | --- |
| Sin denuncias, o todas descartadas | Ninguna | |
| Denuncia sin revisar | Provisional | 30 días, o hasta descartarla |
| Denuncia confirmada en los últimos 12 meses | Confirmada | 12 meses desde la decisión |
| Suspendida | Confirmada | 12 meses desde que se borra |

La marca guarda huellas (HMAC-SHA256 con una clave derivada de `TOKEN_SEAL_KEY`) del correo y de cada forma de
entrar, nunca los datos. Cambiar `TOKEN_SEAL_KEY` deja sin efecto todas las marcas.

Lo que no cubre: quien entra con otra passkey o con otro correo es, para el servidor, otra persona.

## Plazos

La limpieza diaria borra, 30 días después de resolver, el `snapshot` y los archivos de la denuncia. Una denuncia
sin resolver no caduca: su contenido sigue guardado hasta que alguien decida.

## Límite conocido

Al suspender, el servidor rechaza todo lo que pida la cuenta, pero una conexión en vivo que ya estuviera abierta
sigue recibiendo avisos cifrados hasta que se corta. El panel tendrá que cerrarla.
