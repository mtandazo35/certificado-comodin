# certificado-comodin

Un certificado **comodín de Let's Encrypt** (`*.int.ejemplo.com`) para varias webs **internas** con
nginx y **IPs privadas**, emitido una sola vez y repartido a todos los servidores. Funciona con el DNS
en **DirectAdmin, cPanel o Cloudflare**.

Sin dominio, `ip.sh` saca un certificado de Let's Encrypt para una **IP pública** (ver
«Certificado para una IP pública, sin dominio»).

## ⚡ Instalación rápida (one-liner)

Una línea por modo, como root. Descarga o actualiza los scripts en `/root/certificado-comodin` y
lanza el modo.

**IP pública sin dominio** (IPv4 y/o IPv6). En el servidor que tiene esas IPs:

```bash
# 1. Prueba contra el staging de Let's Encrypt (no instala el certificado)
curl -fsSL https://raw.githubusercontent.com/mtandazo35/certificado-comodin/main/instalar.sh | sudo bash -s -- ip --prueba --correo admin@ejemplo.com 198.51.100.7 2001:db8::7
# 2. El real, instalado y con renovación automática
curl -fsSL https://raw.githubusercontent.com/mtandazo35/certificado-comodin/main/instalar.sh | sudo bash -s -- ip 198.51.100.7 2001:db8::7
```

**Comodín `*.dominio` por DNS-01** (IPs privadas o públicas). En el servidor de gestión:

```bash
# 1. Prepara todo, pide y comprueba las credenciales del DNS (paso 1) y explica cómo autorizar la clave SSH
curl -fsSL https://raw.githubusercontent.com/mtandazo35/certificado-comodin/main/instalar.sh | sudo bash -s -- comodin --proveedor cloudflare --dominio int.ejemplo.com --correo admin@ejemplo.com
# 2. Con la clave ya autorizada en los nginx: prueba contra el staging
curl -fsSL https://raw.githubusercontent.com/mtandazo35/certificado-comodin/main/instalar.sh | sudo bash -s -- comodin --proveedor cloudflare --dominio int.ejemplo.com --correo admin@ejemplo.com --servidores "10.0.0.20 10.0.0.21" --prueba
# 3. El real, repartido y con renovación automática
curl -fsSL https://raw.githubusercontent.com/mtandazo35/certificado-comodin/main/instalar.sh | sudo bash -s -- comodin --proveedor cloudflare --dominio int.ejemplo.com --correo admin@ejemplo.com
```

`--proveedor` puede ser `directadmin`, `cpanel` o `cloudflare`. Si `/root/certificado-comodin` ya
es de otro dominio, el nuevo va solo a `/root/certificado-comodin-<dominio>`.

**Actualizar los scripts** (todas las carpetas, sin tocar configuración, credenciales ni
certificados):

```bash
curl -fsSL https://raw.githubusercontent.com/mtandazo35/certificado-comodin/main/instalar.sh | sudo bash -s -- actualizar
```

**¿IP privada sin dominio?** Ninguna CA pública la firma: usa
[step-ca-installer](https://github.com/mtandazo35/step-ca-installer), una CA propia cuya raíz se
instala en los equipos.

Lo de abajo explica cada paso y sirve para hacerlo a mano.

- **Validación DNS-01** con la API del proveedor del DNS. Let's Encrypt no se conecta a ningún
  servidor: comprueba un registro TXT `_acme-challenge.int.ejemplo.com` en el DNS público. Por eso
  sirve con IPs privadas, y es el único desafío que admite comodines.
- **Un único servidor de gestión** guarda las credenciales del DNS y emite. Los servidores nginx solo
  reciben el certificado. Es lo que recomienda la documentación de Let's Encrypt: no repartir las
  credenciales del DNS por todos los servidores web.
- **Renovación automática:** un cron propio renueva cada ~60 días y llama a `distribuir.sh`, que copia
  el certificado por SSH, comprueba con `nginx -t` y recarga. Si `nginx -t` falla en un servidor, en
  ese servidor se deja el certificado anterior.
- **Funciona en todos los equipos sin instalarles nada**, porque la firma es de Let's Encrypt.

```
        DirectAdmin / cPanel / Cloudflare (TXT _acme-challenge)        Let's Encrypt
                          ▲                                                  │ comprueba el TXT
                          │ API                                              ▼
  servidor de gestión ── emitir.sh / acme.sh ────────────────────────────────┘
        │  distribuir.sh (SSH)
        ├──► nginx 10.0.0.20   web.int.ejemplo.com
        ├──► nginx 10.0.0.21   app.int.ejemplo.com
        └──► nginx 10.0.0.22   …
```

## Qué nombres usar

El comodín cubre **un solo nivel**: `*.int.ejemplo.com` vale para `web.int.ejemplo.com` pero no para
`int.ejemplo.com` (por eso se emite también ese nombre) ni para `a.web.int.ejemplo.com`.

Conviene usar un **subdominio dedicado** (`int.`) y no `*.ejemplo.com`. La clave privada del comodín
va copiada en todos los servidores internos. Con `*.ejemplo.com`, quien la robe en cualquiera de
ellos podría suplantar también la web y el correo públicos del dominio.

## Paso 1. Credenciales del DNS (según el proveedor)

**Primero, comprobar quién sirve el DNS del dominio:** `dig +short NS ejemplo.com`. Las credenciales
tienen que ser de **ese** proveedor. Si se crean en otro panel, el TXT queda donde nadie lo ve y la
validación falla.

### DirectAdmin

1. Entra con el usuario dueño del dominio.
2. Ve a **Advanced Features → Login Keys → Create key**:
   - **Key Name:** `acme-dns01`. **Key Value:** una clave larga, guardada en tu gestor de contraseñas.
   - **Expires:** con fecha.
   - **Commands:** solo **`CMD_API_DNS_CONTROL`** y **`CMD_API_SHOW_DOMAINS`**.
   - **Allowed IPs:** la IP **pública** con la que el servidor de gestión sale a internet.
3. `emitir.sh` te pedirá: `https://USUARIO:LOGIN_KEY@SERVIDOR-DIRECTADMIN:2222`.

### cPanel

1. Entra en cPanel con la cuenta del dominio.
2. Ve a **Seguridad → Manage API Tokens → Create**:
   - **Nombre:** `acme-dns01`.
   - **Caducidad:** con fecha.
3. Copia el token: solo se muestra una vez.
4. `emitir.sh` te pedirá:
   - el **usuario** de cPanel;
   - el **token**;
   - el **servidor**: `https://SERVIDOR-CPANEL:2083`.

**Ojo:** un token de cPanel **no se puede limitar al DNS**. Da acceso a toda la cuenta (web, correo,
archivos). Por eso no debe salir del servidor de gestión y conviene que caduque.

### Cloudflare

1. En Cloudflare ve a **My Profile → API Tokens → Create Token** y usa la plantilla **Edit zone DNS**.
2. Configura el token:
   - **Permissions:** `Zone → DNS → Edit`.
   - **Zone Resources:** `Include → Specific zone → ejemplo.com`.
   - **Client IP Address Filtering:** la IP **pública** del servidor de gestión.
   - **TTL:** con fecha de fin.
3. Crea el token y cópialo.
4. Copia también el **Zone ID**: está en la página **Overview** de la zona, en la columna derecha.
5. `emitir.sh` te pedirá el **token** y el **Zone ID**.

No uses la **Global API Key**: da acceso a toda la cuenta de Cloudflare.

## Paso 2. Servidor de gestión

Cualquier Debian/Ubuntu interno con salida a internet que llegue por SSH a los servidores nginx.
Mejor una VM de gestión que un servidor en producción.

```bash
cd /root
git clone https://github.com/mtandazo35/certificado-comodin.git
cd certificado-comodin
cp comodin.conf.ejemplo comodin.conf          # editar: PROVEEDOR, DOMINIO, CORREO
cp servidores.txt.ejemplo servidores.txt      # editar: una IP por línea

# Clave SSH solo para repartir el certificado (una para todos los dominios)
[ -f /root/.ssh/comodin ] || ssh-keygen -t ed25519 -f /root/.ssh/comodin -N '' -C certificado-comodin
cat /root/.ssh/comodin.pub
```

## Paso 3. Autorizar la clave en cada servidor nginx

En **cada** servidor nginx, añade a `/root/.ssh/authorized_keys` la clave pública **limitada a la IP
interna del servidor de gestión**:

```
from="10.0.0.5" ssh-ed25519 AAAA...resto-de-la-clave... certificado-comodin
```

Con `from=`, aunque alguien robe la clave no puede usarla desde otra máquina. Pruébalo desde el
servidor de gestión:
`ssh -i /root/.ssh/comodin root@10.0.0.20 nginx -v`.

## Paso 4. Emitir y repartir

Tres pasos, en este orden:

```bash
cd /root/certificado-comodin
./emitir.sh --verificar   # 1. solo comprueba las credenciales (segundos)
./emitir.sh --prueba      # 2. emisión completa contra el staging de Let's Encrypt
./emitir.sh               # 3. el certificado real, repartido y con renovación
```

- **`--verificar`** hace una llamada de lectura a la API del proveedor: comprueba que el token o la
  Login Key funciona y que la zona de esa cuenta contiene `DOMINIO`. `emitir.sh` lo hace también
  siempre antes de emitir, así que un token mal copiado da error al instante y no tras esperar
  `ESPERA_DNS`. Unas credenciales que no pasan esta comprobación no se guardan.
- **`--prueba`** recorre todo el proceso real (API, TXT, propagación, validación) contra el
  **staging** de Let's Encrypt, que no tiene los límites de emisión del real. El certificado de
  prueba queda en `./prueba/`. No se reparte, no toca el real ni crea el cron, y los navegadores
  no lo aceptan. Repite `--prueba` las veces que haga falta hasta que salga bien. Así los intentos
  fallidos no gastan el límite del real, que bloquea el dominio durante horas.
- **La primera vez pide las credenciales del paso 1.** Lo secreto no se ve al escribirlo.
  Las guarda acme.sh en `./acme/` (solo root). Esa carpeta es exclusiva de este dominio: si otro
  dominio usa otra cuenta del mismo proveedor, sus credenciales no se mezclan.
- **Espera `ESPERA_DNS` segundos** (300 por defecto) a que el TXT se propague antes de validar.
  Según Let's Encrypt, en algunos proveedores tarda hasta una hora. Si falla con "TXT no
  encontrado", sube `ESPERA_DNS`.
- **Reparte el certificado** a todos los servidores de `servidores.txt`.
- **Deja la renovación diaria** en `/etc/cron.d/certificado-comodin-<dominio>`.

En cada servidor nginx quedan:

| Archivo | Qué es |
|---|---|
| `/etc/nginx/ssl/int.ejemplo.com/fullchain.pem` y `key.pem` | el certificado y su clave |
| `/etc/nginx/snippets/ssl-int.ejemplo.com.conf` | las líneas `ssl_certificate` listas para incluir |

## Paso 5. Activar HTTPS en cada sitio

En cada servidor, **respaldo primero**:
`tar -czf /root/backups/nginx-pre-ssl-$(date +%F-%H%M).tar.gz /etc/nginx`.

Después edita el sitio (`/etc/nginx/sites-available/<sitio>`). El bloque del 80 pasa al 443 y el 80
queda solo para redirigir:

```nginx
server {
    listen 80;
    server_name web.int.ejemplo.com;
    return 301 https://$host$request_uri;
}

server {
    listen 443 ssl;
    server_name web.int.ejemplo.com;
    include snippets/ssl-int.ejemplo.com.conf;

    # Aquí va todo lo que tenía el bloque del 80: root, index, location, proxy_pass…
}
```

```bash
nginx -t && systemctl reload nginx
```

Si `nginx -t` da error, no recargues: corrige o restaura el respaldo.

## Paso 6. Nombres en el DNS interno

Cada nombre tiene que resolver a la IP privada de su servidor **en el DNS que usan los equipos**. Por
ejemplo, en Pi-hole → **Settings → Local DNS Records**:

| Dominio | IP |
|---|---|
| `web.int.ejemplo.com` | `10.0.0.20` |
| `app.int.ejemplo.com` | `10.0.0.21` |

No hace falta publicarlos en el panel del dominio: Let's Encrypt solo mira el TXT. Si los publicas
igualmente:
- **En Cloudflare**, déjalos en **DNS only** (nube gris). El proxy no llega a una IP privada.
- **Protección contra DNS rebinding.** Los resolvers que la tienen (Unbound con `private-address`,
  dnsmasq) descartan esas respuestas. Hay que añadir `private-domain: "int.ejemplo.com"` en Unbound o
  `rebind-domain-ok=/int.ejemplo.com/` en dnsmasq.

## Certificado para una IP pública, sin dominio (`ip.sh`)

Si no hay dominio, Let's Encrypt también firma una **IP pública** (desde enero de 2026). Funciona
distinto del comodín:

| | Comodín (`emitir.sh`) | IP (`ip.sh`) |
|---|---|---|
| Validación | DNS-01 (registro TXT) | **HTTP-01**: Let's Encrypt entra al **puerto 80 de la IP** desde internet |
| Dónde se ejecuta | servidor de gestión, que reparte por SSH | **en el mismo servidor** que recibe el tráfico de esa IP |
| Duración | 90 días, se renueva a los 60 | **~6 días** (perfil `shortlived`), se renueva a los 3 |
| IPs privadas | sí, con un nombre | **no**: ninguna CA pública firma IPs privadas (para eso, [step-ca-installer](https://github.com/mtandazo35/step-ca-installer)) |

Requisitos:
- La IP es pública y su puerto 80 llega a este servidor desde internet. Vale con NAT, si el 80 se
  reenvía hasta aquí.
- El 80 está abierto en el firewall y **sin geobloqueo**: Let's Encrypt valida desde varios países.
- **IPv4 e IPv6.** Varias IPs en la misma orden dan **un solo certificado** que las cubre todas
  (lo normal: la IPv4 y la IPv6 del servidor). Let's Encrypt valida cada una por separado, así que
  el 80 tiene que llegar por todas.
- La IPv6 se pasa a la forma canónica (`2606:4700:4700:0:0:0:0:1111` → `2606:4700:4700::1111`),
  que es como la espera Let's Encrypt y como la compara nginx en `server_name`.

```bash
cd /root/certificado-comodin
./ip.sh --prueba --correo admin@ejemplo.com 198.51.100.7 2001:db8::7   # staging
./ip.sh 198.51.100.7 2001:db8::7                                       # el real
```

(Las IPs de los ejemplos son de documentación; `ip.sh` las rechaza a propósito.)

**Si el servidor tiene nginx activo**, `ip.sh` lo prepara para el desafío:
1. Respalda `/etc/nginx` en `/root/backups/`.
2. Crea `/etc/nginx/conf.d/certificado-ip-<IP>.conf`: un `server {}` del puerto 80 (y `[::]:80`
   si hay IPv6) para `Host: <IP>` / `Host: [<IPv6>]` que entrega el desafío y redirige el resto a
   `https://`. En los nombres de archivo los `:` de la IPv6 pasan a `_`.
3. Comprueba en local que nginx entrega el desafío **antes** de pedir nada a Let's Encrypt.

Si otro `server {}` ya tiene `server_name <IP>`, no se toca. El script indica qué `location` hay
que añadirle.

Quedan instalados:
- `/etc/nginx/ssl/<IP>/fullchain.pem` y `key.pem`;
- `/etc/nginx/snippets/ssl-<IP>.conf`.

Cada renovación ejecuta `nginx -t` y recarga. Para servir el HTTPS, añade el bloque del 443 como
en el paso 5, con `server_name <IP>;` e `include snippets/ssl-<IP>.conf;`.

**Si no hay nginx**, usa el modo *standalone* de acme.sh:
- El puerto 80 tiene que estar **libre**. `ip.sh` instala `socat`, que lo necesita acme.sh.
- El certificado queda en `/etc/ssl/certificado-ip/<IP>/`.
- Con `--recarga "comando"` se ejecuta ese comando tras cada renovación. Por ejemplo:
  `./ip.sh --recarga "systemctl reload haproxy" <IP>`.

**Renovación y alerta.**
- El cron `/etc/cron.d/certificado-ip` corre dos veces al día. Si una renovación falla, quedan unos
  3 días de reintentos antes de que caduque.
- Por eso la alerta es **obligatoria** con este modo. Cron + push de Kuma, como en
  «Alerta si la renovación falla»:
  `./ip.sh --alerta 2 >/dev/null 2>&1 && curl -fsS -m 10 "https://KUMA/api/push/CLAVE?status=up&msg=OK"`.
- `./ip.sh --estado` muestra las IPs de este servidor y lo que les queda.

## Varios dominios o varios proveedores

**Una carpeta por dominio.** Cada carpeta tiene su `comodin.conf`, su `servidores.txt`, sus
credenciales (`./acme/`) y su cron. La clave SSH es la misma para todas.

```bash
cp -r /root/certificado-comodin /root/certificado-comodin-otrodominio
cd /root/certificado-comodin-otrodominio
rm -rf acme actual                 # que no herede credenciales ni certificado del otro
# editar comodin.conf (PROVEEDOR, DOMINIO) y servidores.txt
./emitir.sh
```

Un mismo servidor nginx puede recibir certificados de varios dominios: cada uno va a su carpeta
y a su snippet (`ssl-<dominio>.conf`).

## Día a día

```bash
./estado.sh                      # vencimiento por servidor, si está al día y cuántos sitios lo usan
./distribuir.sh                  # reparte donde falte o esté desactualizado
./distribuir.sh 10.0.0.23        # solo a un servidor (por ejemplo, uno nuevo)
./distribuir.sh --forzar         # vuelve a copiar a todos
/root/.acme.sh/acme.sh --list --config-home ./acme    # fecha de la próxima renovación
```

**Agregar un servidor nuevo:**
1. Pasos 3, 5 y 6 en ese servidor.
2. Añadir su IP a `servidores.txt`.
3. `./distribuir.sh <IP>`.

Registro de todo: `/var/log/certificado-comodin.log`.

### Alerta si la renovación falla

Una renovación que falla (por ejemplo, porque caducó la credencial del DNS) solo queda en el log.
`estado.sh --alerta DÍAS` sale con código 1 y una línea `ALERTA: ...` en estos casos:
- el certificado de gestión o el de algún servidor vence en menos de DÍAS días;
- algún servidor no tiene el certificado actual o no tiene ninguno;
- algún servidor no responde por SSH.

Si todo está bien, escribe `OK: ...` y sale con 0. Se renueva a los 60 días de 90, así que con
`--alerta 20` el aviso llega cuando ya han fallado unos diez días de intentos.

Con **Uptime Kuma**, crea un monitor de tipo **Push** con intervalo de 1 día y deja un cron en el
servidor de gestión:

```bash
cat > /etc/cron.d/certificado-comodin-alerta <<'EOF'
30 8 * * * root /root/certificado-comodin/estado.sh --alerta 20 >/dev/null 2>&1 && curl -fsS -m 10 "https://KUMA/api/push/CLAVE?status=up&msg=OK" >/dev/null
EOF
```

Si `estado.sh` da alerta, no se hace el push y Kuma marca el monitor como caído. En Zabbix sirve
lo mismo con un `UserParameter` que devuelva el código de salida.

## Problemas conocidos

| Síntoma | Causa | Arreglo |
|---|---|---|
| Error de la API al crear el TXT | credencial caducada o sin permisos; IP de salida no permitida (DirectAdmin, Cloudflare); Zone ID de otra zona | revisar la credencial del paso 1 |
| Validación falla: TXT no encontrado | el DNS público aún no tiene el TXT, o los NS del dominio no son de ese proveedor | subir `ESPERA_DNS`; comprobar `dig NS` |
| Cambió la credencial (caducó, se revocó) | acme.sh sigue usando la guardada | borrar `./acme/account.conf` **no**: editar ahí la variable o borrar solo esa línea y repetir `./emitir.sh` |
| `SIN ACCESO por SSH` | falta la clave en `authorized_keys`, o el `from=` no coincide con la IP del servidor de gestión | paso 3 |
| `nginx -t falló` | error en la configuración del sitio | el certificado anterior queda en su sitio; corregir y `./distribuir.sh <IP>` |
| El navegador muestra otro certificado | el sitio no incluye el snippet del dominio, o el nombre no es del comodín | paso 5 y la columna de sitios de `estado.sh` |
| Caduca sin aviso | la credencial del DNS caducó y la renovación falla en silencio | `estado.sh --alerta 20` en cron con Kuma (ver «Alerta si la renovación falla»); `./emitir.sh --verificar` tras renovar la credencial |
| `--prueba` funciona pero el real falla por límite | demasiados intentos reales fallidos en poco tiempo | esperar lo que indique el error; probar siempre antes con `--prueba` |
