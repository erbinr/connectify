/**
 * The public pages: what the App Store listing and the app's settings link to.
 * Plain HTML with no scripts, no cookies and nothing loaded from elsewhere.
 *
 * The privacy policy says what the code does. If the code changes what is stored
 * or who can see it, this text changes in the same pull request.
 */

const UPDATED = '26 de diciembre de 2026'

function escape(value: string): string {
  return value.replace(/[&<>"']/g, (char) => ({ '&': '&amp;', '<': '&lt;', '>': '&gt;', '"': '&quot;', "'": '&#39;' })[char]!)
}

function contact(email: string | undefined): string {
  const address = email?.trim()
  if (!address) return 'el correo de contacto que aparece en la ficha de la app'
  return `<a href="mailto:${escape(address)}">${escape(address)}</a>`
}

function page(title: string, body: string): string {
  return `<!doctype html>
<html lang="es">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<title>${escape(title)} · Connectify Chat</title>
<style>
  :root { color-scheme: light dark; --ink: #16202a; --soft: #5b6b7a; --line: #dfe6ec; --paper: #ffffff; --accent: #1f8fd6; }
  @media (prefers-color-scheme: dark) { :root { --ink: #e8eef3; --soft: #9fb0bf; --line: #26323d; --paper: #0f161c; --accent: #5db8f0; } }
  * { box-sizing: border-box; }
  body { margin: 0; background: var(--paper); color: var(--ink); font: 17px/1.6 -apple-system, BlinkMacSystemFont, "Segoe UI", Roboto, sans-serif; }
  main { max-width: 42rem; margin: 0 auto; padding: 2.5rem 1.25rem 4rem; }
  nav { display: flex; flex-wrap: wrap; gap: 1rem; padding-bottom: 1rem; margin-bottom: 2rem; border-bottom: 1px solid var(--line); font-size: 0.95rem; }
  nav strong { margin-right: auto; }
  a { color: var(--accent); }
  h1 { font-size: 1.9rem; line-height: 1.2; margin: 0 0 0.25rem; }
  h2 { font-size: 1.2rem; margin: 2.25rem 0 0.5rem; }
  p, li { color: var(--ink); }
  .meta { color: var(--soft); margin: 0 0 2rem; }
  ul { padding-left: 1.25rem; }
  li { margin: 0.35rem 0; }
</style>
</head>
<body>
<main>
<nav><strong>Connectify Chat</strong><a href="/privacidad">Privacidad</a><a href="/normas">Normas de uso</a><a href="/soporte">Soporte</a></nav>
${body}
</main>
</body>
</html>`
}

export function landingPage(email: string | undefined): string {
  return page(
    'Inicio',
    `<h1>Connectify Chat</h1>
<p class="meta">Chat privado entre personas que se conocen.</p>
<p>Connectify Chat es una app para iPhone para hablar con tus contactos: mensajes, fotos, notas de voz, grupos y videollamadas. Los mensajes van cifrados de extremo a extremo: solo los pueden leer quienes están en el chat.</p>
<p>No hay buscador de personas ni perfiles públicos. Para hablar con alguien necesitas su usuario exacto o su PIN, y esa persona tiene que aceptar.</p>
<p>Sin publicidad y sin fines de lucro.</p>
<p>¿Dudas? Escribe a ${contact(email)}.</p>`,
  )
}

export function privacyPage(email: string | undefined): string {
  return page(
    'Política de privacidad',
    `<h1>Política de privacidad</h1>
<p class="meta">Última actualización: ${UPDATED}</p>
<p>Esta política explica qué datos guarda Connectify Chat, para qué los usa y cómo puedes borrarlos. Está escrita para que se entienda, y describe lo que hace la app de verdad.</p>

<h2>Lo esencial</h2>
<ul>
<li>Tus mensajes, fotos y notas de voz se cifran en tu teléfono antes de salir. Nuestros servidores solo manejan datos cifrados y no pueden leerlos. Nadie del equipo puede ver tus chats.</li>
<li>Los mensajes de los chats entre dos personas viven en los teléfonos, no en nuestros servidores. El servidor solo los tiene, cifrados, mientras esperan a ser entregados.</li>
<li>No guardamos tu ubicación, ni tu dirección IP (solo una huella temporal al crear cuentas, explicada más abajo), ni los datos que la cámara añade a las fotos.</li>
<li>No hay publicidad, ni herramientas de análisis de terceros, ni se venden o ceden datos.</li>
<li>Puedes borrar tu cuenta y todo lo que contiene desde la app, en cualquier momento.</li>
</ul>

<h2>Quién responde de tus datos</h2>
<p>Connectify Chat no es de una empresa. El responsable es Erbin Rodriguez, una persona, que la mantiene sin fines de lucro. Para cualquier asunto sobre tus datos escribe a ${contact(email)}.</p>

<h2>Qué datos guardamos</h2>
<ul>
<li><strong>Tu inicio de sesión.</strong> Entras con Apple, con Google o con una passkey. De Apple y Google recibimos un identificador de tu cuenta y, si lo compartes, tu correo. No recibimos tu contraseña. De una passkey guardamos solo su clave pública y su identificador: la parte privada se queda en tu llavero.</li>
<li><strong>Tu perfil.</strong> El usuario que eliges, y si quieres un nombre, una descripción y una foto. Lo ven las personas que te añaden o a las que añades.</li>
<li><strong>Tu fecha de nacimiento.</strong> Solo para comprobar que tienes la edad mínima (13 años). No se muestra a nadie.</li>
<li><strong>Tu PIN.</strong> Un código de 6 caracteres para que te añadan sin decir tu usuario. Puedes cambiarlo cuando quieras.</li>
<li><strong>Tus contactos dentro de la app.</strong> A quién has añadido, tus solicitudes pendientes, tus favoritos y a quién has bloqueado. No accedemos a la agenda de tu teléfono.</li>
<li><strong>Los mensajes de un chat entre dos personas, solo mientras se entregan.</strong> Cada mensaje, foto o nota de voz espera cifrado en el servidor hasta que llega a los dispositivos de las dos personas. En cuanto cada dispositivo confirma que lo tiene, lo borramos. Lo que no se llega a entregar se borra a los 30 días. Lo mismo pasa con lo que haces con un mensaje: editarlo, eliminarlo o reaccionar viaja cifrado y se borra al entregarse. A partir de ahí el mensaje solo existe en los teléfonos.</li>
<li><strong>Los mensajes de los grupos, cifrados.</strong> El contenido cifrado de cada mensaje, foto y nota de voz de un grupo se guarda en el servidor hasta que lo borres, para que llegue a todos sus miembros.</li>
<li><strong>Un registro breve de lo enviado.</strong> De cada mensaje de un chat entre dos personas guardamos 30 días quién lo envió, en qué chat y cuándo, sin su contenido. Sirve para no entregarlo dos veces y para comprobar que solo su autor lo edita o lo elimina.</li>
<li><strong>Datos de entrega.</strong> Aunque no podemos leer los mensajes, sí sabemos quién escribe a quién, en qué chat o grupo, a qué hora, y si el mensaje se entregó y se leyó. Hace falta para que el chat funcione.</li>
<li><strong>Los grupos.</strong> El nombre del grupo y sus participantes. El nombre no va cifrado.</li>
<li><strong>Tus dispositivos.</strong> El identificador que da Apple para enviarte avisos, el nombre del dispositivo con el que iniciaste sesión, y un identificador al azar que crea la app en cada dispositivo para saber a cuáles hay que entregar tus mensajes, con su modelo (por ejemplo, "iPhone") y la última vez que se conectó. Un dispositivo que no se conecta en 30 días deja de recibir mensajes y se borra de esa lista.</li>
<li><strong>Tu última conexión.</strong> La hora en la que usaste la app por última vez. Puedes ocultarla en Ajustes.</li>
<li><strong>Las llamadas.</strong> Quién llamó a quién, cuándo y cuánto duró. El video y el audio van de un teléfono al otro y no se graban ni se guardan.</li>
</ul>

<h2>Qué no guardamos</h2>
<ul>
<li>Tu ubicación.</li>
<li>Tu dirección IP. Nuestros proveedores de infraestructura la procesan para entregar cada petición, como en cualquier servicio de internet, pero no la guardamos. Para frenar la creación masiva de cuentas contamos cuántas se crean desde cada conexión con una huella: un código calculado con una clave secreta, del que no se puede sacar la dirección. Cambia cada día y se borra en dos días como mucho.</li>
<li>Los datos EXIF de tus fotos. La app los quita antes de enviar, y el servidor los vuelve a quitar de la foto de perfil.</li>
<li>Fotos que hiciste pero no enviaste.</li>
<li>El contenido de tus llamadas.</li>
<li>Tu agenda de contactos, tu galería o cualquier otro dato del teléfono que no envíes tú.</li>
</ul>

<h2>Cifrado de extremo a extremo</h2>
<p>Cada cuenta tiene una clave privada que se crea en tu teléfono y nunca sale de él, salvo a tu llavero de iCloud si lo tienes activado, para que puedas recuperar tus chats en un teléfono nuevo. Con esa clave se cifran los mensajes de modo que solo los pueden descifrar las personas del chat.</p>
<p>Si pierdes la clave (por ejemplo, cambias de teléfono sin llavero de iCloud), no podemos recuperar tus mensajes anteriores: no tenemos forma de leerlos.</p>
<p>Los mensajes de los chats entre dos personas se guardan en tu teléfono, cifrados otra vez con una clave que no sale de él. Por eso no aparecen en un teléfono nuevo ni si reinstalas la app: nosotros no tenemos copia. Cerrar sesión no los borra del teléfono; vuelven a verse cuando entras con la misma cuenta, y se borran si en ese teléfono entra otra cuenta o si eliminas la tuya.</p>
<p>Eliminar un mensaje para ti y vaciar un chat se avisan a tus otros dispositivos con un cifrado que solo abre tu cuenta: el servidor no sabe a qué mensajes se refieren.</p>
<p>El texto de los avisos se descifra en tu propio teléfono. Apple, que entrega el aviso, no recibe el contenido en claro.</p>
<p>Si activas la transcripción de notas de voz en un chat, el audio se pasa a texto en tu propio teléfono. No se envía a ningún servidor, tampoco a los de Apple.</p>

<h2>Denuncias y moderación</h2>
<p>Puedes denunciar a una persona, un mensaje o un grupo, y bloquear a cualquiera. Cuando denuncias un mensaje, la app te pregunta si quieres compartirlo con nosotros. Si aceptas, tu teléfono nos envía una copia sin cifrar de ese mensaje, con sus fotos o su nota de voz, y solo la usamos para analizar la denuncia. Si no aceptas, la denuncia llega sin el contenido. Es lo único de un chat que el equipo de moderación llega a ver.</p>
<p>Si el motivo es que hay un menor en riesgo, no aceptamos fotos ni audios: solo el texto y el motivo.</p>
<p>Para atender una denuncia, el equipo ve el perfil de la persona denunciada (usuario, nombre, descripción y foto) y puede suspender o eliminar su cuenta. Revisamos las denuncias en un plazo de 24 horas.</p>
<p>Una cuenta suspendida no puede usar la app, pero sí borrarse desde ella. Mientras exista, no se puede crear otra con el mismo correo.</p>
<p>El usuario, el nombre, la descripción y el nombre de los grupos pasan por un filtro automático de palabras no permitidas. Los mensajes y las fotos de los chats no se filtran: van cifrados.</p>

<h2>Para qué usamos los datos</h2>
<p>Solo para que la app funcione: identificarte, mostrar tu perfil a tus contactos, entregar tus mensajes y avisos, conectar tus llamadas, evitar abusos y atender denuncias. No los usamos para publicidad ni para crear perfiles.</p>

<h2>Con quién se comparten</h2>
<p>No vendemos ni cedemos datos. Para funcionar usamos estos proveedores, que procesan los datos por nuestra cuenta y con las mismas garantías:</p>
<ul>
<li><strong>Supabase</strong>: base de datos y almacenamiento de archivos.</li>
<li><strong>Cloudflare</strong>: servidores de la aplicación y conexión de las llamadas.</li>
<li><strong>Apple</strong>: inicio de sesión con Apple y entrega de avisos.</li>
<li><strong>Google</strong>: inicio de sesión con Google.</li>
</ul>
<p>Podemos entregar datos a una autoridad si la ley nos obliga. En ese caso solo existe lo que se describe aquí: el contenido de los chats está cifrado y no podemos leerlo.</p>

<h2>Cuánto tiempo se guardan</h2>
<ul>
<li>Tu perfil y los mensajes de tus grupos, mientras tengas la cuenta o hasta que los borres.</li>
<li>Los mensajes de un chat entre dos personas, hasta que se entregan y como mucho 30 días. El registro de quién envió qué, sin contenido, 30 días.</li>
<li>Un mensaje de un grupo que eliminas para todos se borra del servidor, con sus archivos. En un chat entre dos personas, eliminarlo para ambos lo borra de los teléfonos de las dos cuando reciben el aviso: si la otra persona ya lo había leído, queda en su lugar la nota de que fue eliminado; si no, no queda nada. Si su teléfono no se conecta en 30 días, el aviso caduca.</li>
<li>Los archivos subidos que no llegan a enviarse se borran al día siguiente.</li>
<li>Las sesiones caducan a los 90 días sin uso.</li>
<li>Los registros de errores técnicos se borran a los 30 días.</li>
<li>El contenido que alguien comparte al denunciar, y la copia del perfil denunciado, se borran como mucho un día después de cumplirse 30 días desde que resolvemos la denuncia.</li>
<li>La huella de una cuenta denunciada que se borró: 30 días si nadie llega a confirmar la denuncia, 12 meses si se confirma o si la cuenta estaba suspendida.</li>
</ul>

<h2>Cómo borrar tu cuenta y tus datos</h2>
<p>En la app: Ajustes, Cuenta, Eliminar cuenta. Se borran en el momento tu perfil, tus mensajes, tus fotos, tus notas de voz, tus contactos y tus sesiones, y se revoca el acceso con Apple. También se borra lo que la app guardaba en ese teléfono. No se puede deshacer.</p>
<p>Lo que enviaste en chats entre dos personas ya no está en nuestros servidores: está en los teléfonos de quienes lo recibieron, como una carta ya entregada, y borrar tu cuenta no lo quita de allí.</p>
<p>Las denuncias que otras personas hayan hecho sobre ti se conservan sin tu cuenta, para evitar abusos: el motivo, lo que escribió quien denunció y la decisión. El contenido denunciado se borra en el plazo indicado arriba. Las denuncias que hiciste tú se conservan sin tu nombre.</p>
<p>Si al borrar tu cuenta tenía denuncias sin revisar o confirmadas en los últimos 12 meses, o estaba suspendida, guardamos una huella de tu correo y de tu forma de entrar para que no sirvan para crear otra cuenta. No guardamos el correo ni el identificador: la huella es un código calculado con una clave secreta, que solo permite reconocerlos si se vuelven a usar. Si descartamos la denuncia, se borra. Lo hacemos por nuestro interés legítimo en proteger a las demás personas. Si crees que es un error, escribe a ${contact(email)} y una persona lo revisará.</p>
<p>Si creaste la clave de un grupo, queda guardada la clave pública con la que se selló, sin tu cuenta ni tu nombre, para que los demás miembros puedan seguir leyendo sus propios mensajes.</p>
<p>Si no puedes entrar en la app, escribe a ${contact(email)} y la borramos nosotros.</p>

<h2>Tus derechos</h2>
<p>Puedes pedir una copia de tus datos, corregirlos, borrarlos u oponerte a su uso escribiendo a ${contact(email)}. Si vives en la Unión Europea también puedes reclamar ante la autoridad de protección de datos de tu país.</p>

<h2>Edad</h2>
<p>Connectify Chat es para mayores de 13 años. Si sabemos que una cuenta es de alguien menor, la eliminamos.</p>

<h2>Cambios</h2>
<p>Si esta política cambia, lo avisaremos en la app antes de que el cambio se aplique.</p>

<h2>Contacto</h2>
<p>${contact(email)}</p>`,
  )
}

export function termsPage(email: string | undefined): string {
  return page(
    'Normas de uso',
    `<h1>Normas de uso</h1>
<p class="meta">Última actualización: ${UPDATED}</p>
<p>Al crear tu cuenta aceptas estas normas. Son pocas y se aplican a todo el mundo.</p>

<h2>Quién puede usar la app</h2>
<p>Necesitas tener al menos 13 años. Una persona, una cuenta: no te hagas pasar por otra persona.</p>

<h2>Lo que no se permite</h2>
<p>No hay tolerancia con el contenido ofensivo ni con el abuso. No puedes usar Connectify Chat para:</p>
<ul>
<li>Acosar, amenazar, intimidar o humillar a nadie.</li>
<li>Enviar contenido sexual a quien no lo ha pedido, ni contenido sexual de cualquier tipo en el que aparezcan menores.</li>
<li>Compartir imágenes íntimas de otra persona sin su permiso.</li>
<li>Promover el odio o la violencia contra personas por su origen, religión, género, orientación, discapacidad o cualquier otra condición.</li>
<li>Hacer spam, estafas o suplantar a otras personas o marcas.</li>
<li>Compartir contenido ilegal o que infrinja los derechos de otros.</li>
<li>Poner palabras ofensivas en tu usuario, tu nombre, tu descripción o el nombre de un grupo.</li>
</ul>

<h2>Denunciar y bloquear</h2>
<p>Puedes bloquear a cualquier persona desde su perfil: deja de poder escribirte, llamarte y enviarte solicitudes. Puedes denunciar a una persona, un mensaje o un grupo manteniendo pulsado el mensaje o desde el perfil.</p>
<p>Revisamos cada denuncia en un plazo de 24 horas. Si se confirma, retiramos el contenido y suspendemos o eliminamos la cuenta responsable. En ese caso no podrá volver a registrarse durante 12 meses con el mismo correo o la misma forma de entrar, aunque borre la cuenta. Si crees que nos equivocamos, escribe a ${contact(email)}.</p>

<h2>Tu contenido</h2>
<p>Lo que envías es tuyo y tú respondes de ello. Va cifrado y no podemos leerlo; solo vemos lo que alguien nos envía al denunciarlo.</p>

<h2>El servicio</h2>
<p>Connectify Chat es gratis y no tiene fines de lucro. Se ofrece tal cual: procuramos que funcione siempre, pero no podemos garantizar que nunca falle ni recuperar mensajes si pierdes tu clave de cifrado.</p>
<p>Podemos suspender una cuenta que incumpla estas normas. Puedes dejar de usar la app y borrar tu cuenta cuando quieras.</p>

<h2>Contacto</h2>
<p>${contact(email)}</p>`,
  )
}

export function supportPage(email: string | undefined): string {
  return page(
    'Soporte',
    `<h1>Soporte</h1>
<p class="meta">Respondemos en un plazo de 24 horas.</p>
<p>Para cualquier duda, problema o denuncia, escribe a ${contact(email)}.</p>

<h2>Preguntas frecuentes</h2>
<h2>¿Cómo añado a alguien?</h2>
<p>En Contactos, toca Añadir y escribe su usuario exacto o su PIN. Esa persona recibe una solicitud y tiene que aceptarla.</p>
<h2>¿Cómo bloqueo o denuncio a alguien?</h2>
<p>Abre su perfil y toca Bloquear o Denunciar. Para denunciar un mensaje concreto, mantenlo pulsado y elige Denunciar.</p>
<h2>¿Cómo borro mi cuenta?</h2>
<p>En Ajustes, Cuenta, Eliminar cuenta. Se borra todo en el momento y no se puede deshacer. Si no puedes entrar en la app, escríbenos y la borramos nosotros.</p>
<h2>He cambiado de teléfono y no veo mis mensajes</h2>
<p>Los mensajes de los chats entre dos personas viven solo en los teléfonos: nuestros servidores los borran en cuanto se entregan, así que en un teléfono nuevo esos chats empiezan vacíos. Siguen en tu teléfono anterior mientras conserves la app.</p>
<p>Los mensajes de los grupos sí vuelven a aparecer. Están cifrados con una clave que vive en tu teléfono: si tenías el llavero de iCloud activado, se recupera sola al entrar con el mismo Apple ID. Si no, los mensajes anteriores no se pueden leer.</p>
<h2>¿Puedo editar o eliminar un mensaje que ya envié?</h2>
<p>Mantén pulsado el mensaje. En un chat entre dos personas puedes editar el texto durante 15 minutos, eliminarlo para ambos o eliminarlo solo para ti. Después de cada una de esas acciones tienes 5 segundos para deshacerla.</p>`,
  )
}
