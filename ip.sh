#!/usr/bin/env bash
# Certificado de Let's Encrypt para IPs PÚBLICAS (IPv4 y/o IPv6), sin dominio.
#
# Se ejecuta EN el servidor que recibe el tráfico de esas IPs: Let's Encrypt
# valida por HTTP-01 conectando desde internet al puerto 80 de cada IP (DNS-01 no
# vale para IPs). Perfil "shortlived": dura 160 horas (~6 días) y se renueva a los 3.
#
#   ./ip.sh IP [IP...]               emite, instala y deja la renovación en cron
#                                    (varias IPs = un solo certificado, ej. la v4 y la v6)
#   ./ip.sh --prueba IP [IP...]      lo mismo contra el staging, sin instalar nada
#   ./ip.sh --correo admin@x.com IP  correo de la cuenta (solo la primera vez)
#   ./ip.sh --recarga "CMD" IP       sin nginx: comando tras cada renovación
#   ./ip.sh --estado                 vencimiento de los certificados de este servidor
#   ./ip.sh --alerta 2               sale con 1 si alguno vence en menos de 2 días
set -Eeuo pipefail

DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ACME=/root/.acme.sh/acme.sh
ACME_CONF="$DIR/acme-ip"              # config-home propio: no se mezcla con el comodín
REG="$ACME_CONF/instalados.txt"       # IP-principal|modo|carpeta|todas las IPs
LOG=/var/log/certificado-ip.log
WEBROOT=/var/www/certificado-ip
DIAS_RENOVAR=3                        # la mitad de la vida del certificado (recomendación de LE)

die() { echo "ERROR: $*" >&2; exit 1; }
ayuda() { sed -n '2,15p' "$0" | sed 's/^# \{0,1\}//'; }

# ---------------------------------------------------------------- argumentos
modo=normal; correo=""; recarga=""; umbral=""; args=()
while [[ $# -gt 0 ]]; do
  case "$1" in
    --prueba)  modo=prueba; shift ;;
    --estado)  modo=estado; shift ;;
    --alerta)  [[ "${2:-}" =~ ^[0-9]+$ ]] || die "--alerta necesita un número de días (ej. --alerta 2)"
               modo=estado; umbral="$2"; shift 2 ;;
    --correo)  [[ -n "${2:-}" ]] || die "--correo necesita una dirección"; correo="$2"; shift 2 ;;
    --recarga) [[ -n "${2:-}" ]] || die "--recarga necesita un comando"; recarga="$2"; shift 2 ;;
    -h|--help) ayuda; exit 0 ;;
    -*)        die "opción desconocida: $1 (ver --help)" ;;
    *)         args+=("$1"); shift ;;
  esac
done

# ---------------------------------------------------------------- IPs
# Cada función deja la forma canónica en IP_NORMAL y devuelve
# 0 = pública, 1 = no es una dirección válida, 2 = privada o reservada.
# Let's Encrypt rechaza las privadas y las reservadas: se cortan aquí para no gastar intentos.
ipv4() {
  local a b c d
  [[ "$1" =~ ^([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})$ ]] || return 1
  a=$((10#${BASH_REMATCH[1]})); b=$((10#${BASH_REMATCH[2]}))
  c=$((10#${BASH_REMATCH[3]})); d=$((10#${BASH_REMATCH[4]}))
  (( a <= 255 && b <= 255 && c <= 255 && d <= 255 )) || return 1
  IP_NORMAL="$a.$b.$c.$d"                                    # 008.8.8.8 -> 8.8.8.8
  (( a == 0 || a == 10 || a == 127 || a >= 224 )) && return 2
  (( a == 100 && b >= 64 && b <= 127 )) && return 2          # CGNAT
  (( a == 169 && b == 254 )) && return 2
  (( a == 172 && b >= 16 && b <= 31 )) && return 2
  (( a == 192 && b == 168 )) && return 2
  (( a == 192 && b == 0 && ( c == 0 || c == 2 ) )) && return 2
  (( a == 198 && ( b == 18 || b == 19 ) )) && return 2
  (( a == 198 && b == 51 && c == 100 )) && return 2
  (( a == 203 && b == 0 && c == 113 )) && return 2
  return 0
}

# IPv6 a la forma canónica del RFC 5952 (minúsculas, sin ceros a la izquierda, "::"
# en la racha de ceros más larga), que es como la espera el identificador ACME.
ipv6() {
  local s="${1,,}" izq der i n p=() a=() b=()
  [[ "$s" =~ ^[0-9a-f:]+$ && "$s" == *:*:* ]] || return 1    # sin zona (%eth0) ni IPv4 embebida
  [[ "$s" != *:::* && "$s" != *::*::* ]] || return 1
  [[ ! "$s" =~ ^:[^:] && ! "$s" =~ [^:]:$ ]] || return 1
  if [[ "$s" == *::* ]]; then
    izq="${s%%::*}"; der="${s#*::}"
    [[ -n "$izq" ]] && IFS=: read -ra a <<<"$izq"
    [[ -n "$der" ]] && IFS=: read -ra b <<<"$der"
    n=$((8 - ${#a[@]} - ${#b[@]}))
    (( n >= 1 )) || return 1
    p=("${a[@]}")
    for ((i = 0; i < n; i++)); do p+=(0); done
    p+=("${b[@]}")
  else
    IFS=: read -ra p <<<"$s"
  fi
  (( ${#p[@]} == 8 )) || return 1
  for i in "${!p[@]}"; do
    [[ "${p[i]}" =~ ^[0-9a-f]{1,4}$ ]] || return 1
    p[i]=$((16#${p[i]}))
  done
  local h0=${p[0]} h1=${p[1]}
  # Racha de ceros más larga (de 2 o más; si empatan, la primera) -> "::"
  local mi=-1 mn=0 ci=-1 cn=0
  for i in 0 1 2 3 4 5 6 7; do
    if (( p[i] == 0 )); then
      (( cn == 0 )) && ci=$i
      cn=$((cn + 1))
      (( cn > mn )) && { mn=$cn; mi=$ci; }
    else cn=0; fi
  done
  local hex=() izqs ders
  for i in 0 1 2 3 4 5 6 7; do hex+=("$(printf '%x' "${p[i]}")"); done
  if (( mn >= 2 )); then
    izqs="$(IFS=:; echo "${hex[*]:0:mi}")"
    ders="$(IFS=:; echo "${hex[*]:mi+mn}")"
    IP_NORMAL="$izqs::$ders"
  else
    IP_NORMAL="$(IFS=:; echo "${hex[*]}")"
  fi
  (( h0 < 0x2000 || h0 > 0x3fff )) && return 2               # fuera de 2000::/3 (ULA, link-local, ::1, mapeadas...)
  (( h0 == 0x2001 && h1 == 0x0db8 )) && return 2             # documentación
  (( h0 == 0x2001 && h1 < 0x0200 )) && return 2              # 2001::/23 uso especial (Teredo, benchmarking, ORCHID)
  (( h0 == 0x2002 )) && return 2                             # 6to4
  (( h0 == 0x3fff && h1 < 0x1000 )) && return 2              # 3fff::/20 documentación
  return 0
}

# Nombre de la IP en la cabecera Host (y en server_name de nginx): la IPv6 va entre corchetes.
host_de() { if [[ "$1" == *:* ]]; then echo "[$1]"; else echo "$1"; fi; }

# ---------------------------------------------------------------- estado / alerta
if [[ $modo == estado ]]; then
  [[ ${#args[@]} -eq 0 ]] || die "--estado y --alerta no llevan IPs"
  [[ -s "$REG" ]] || { echo "No hay certificados de IP instalados en este servidor."; [[ -z "$umbral" ]] && exit 0; echo "ALERTA: ningún certificado de IP instalado"; exit 1; }
  alertas=()
  printf '%-40s %-10s %-26s %s\n' "IP(S)" MODO VENCE QUEDAN
  while IFS='|' read -r principal m carpeta todas; do
    [[ -n "$principal" ]] || continue
    nombre="${todas:-$principal}"
    f="$carpeta/fullchain.pem"
    if [[ ! -s "$f" ]]; then
      printf '%-40s %-10s %s\n' "$nombre" "$m" "SIN CERTIFICADO en $carpeta"; alertas+=("$nombre sin certificado"); continue
    fi
    vence="$(openssl x509 -enddate -noout -in "$f" | cut -d= -f2)"
    horas=$(( ( $(date -d "$vence" +%s) - $(date +%s) ) / 3600 ))
    printf '%-40s %-10s %-26s %dd %dh\n' "$nombre" "$m" "$vence" $((horas / 24)) $((horas % 24))
    [[ -n "$umbral" ]] && (( horas < umbral * 24 )) && alertas+=("$nombre vence en ${horas} h")
  done < "$REG"
  [[ -z "$umbral" ]] && exit 0
  echo
  if [[ ${#alertas[@]} -gt 0 ]]; then
    echo "ALERTA: certificados de IP: $(IFS=';'; echo "${alertas[*]}" | sed 's/;/; /g')"; exit 1
  fi
  echo "OK: certificados de IP al día (umbral $umbral días)"; exit 0
fi

# ---------------------------------------------------------------- comprobaciones
[[ ${#args[@]} -ge 1 ]] || die "indicar al menos una IP pública: ./ip.sh <IP> [<IP>...]; ver --help"
IPS=()
for x in "${args[@]}"; do
  r=0
  if [[ "$x" == *:* ]]; then ipv6 "$x" || r=$?; else ipv4 "$x" || r=$?; fi
  [[ $r -ne 1 ]] || die "'$x' no es una dirección IPv4 ni IPv6 válida"
  [[ $r -ne 2 ]] || die "$IP_NORMAL es privada o reservada: Let's Encrypt no la firma. Para IPs privadas: dominio + emitir.sh (DNS-01) o una CA propia"
  [[ " ${IPS[*]} " == *" $IP_NORMAL "* ]] || IPS+=("$IP_NORMAL")
done
PRINCIPAL="${IPS[0]}"
NOMBRE="${PRINCIPAL//:/_}"            # para rutas y archivos: sin ":"
hay_v6=0; for x in "${IPS[@]}"; do [[ "$x" == *:* ]] && hay_v6=1; done
[[ $EUID -eq 0 ]] || die "hay que ejecutarlo como root"
command -v curl >/dev/null || die "falta curl (apt install curl)"

if command -v nginx >/dev/null && systemctl is-active --quiet nginx; then
  MODO=nginx
  DESTINO="/etc/nginx/ssl/$NOMBRE"
  SNIPPET="/etc/nginx/snippets/ssl-$NOMBRE.conf"
  [[ -z "$recarga" ]] || die "--recarga es para servidores sin nginx: con nginx se recarga solo"
  recarga="nginx -t && systemctl reload nginx"
else
  MODO=standalone
  DESTINO="/etc/ssl/certificado-ip/$NOMBRE"
  quien="$(ss -ltnpH 'sport = :80' 2>/dev/null | head -1)"
  [[ -z "$quien" ]] || die "el puerto 80 está ocupado y no es un nginx activo: $quien
  Let's Encrypt tiene que poder conectar al 80. Para el modo standalone el 80 tiene que estar libre."
fi

exec > >(tee -a "$LOG") 2>&1
echo "== $(date '+%F %T') ip.sh $modo: ${IPS[*]} ($MODO)"

for x in "${IPS[@]}"; do
  if [[ "$x" == *:* ]]; then
    ip -6 -o addr show scope global 2>/dev/null | grep -q " inet6 $x/" ||
      echo "AVISO: $x no está configurada en este servidor: el puerto 80 de esa IPv6 tiene que llegar aquí."
  else
    ip -4 -o addr show 2>/dev/null | grep -q " inet $x/" ||
      echo "AVISO: $x no está configurada en este servidor. Si hay NAT, el puerto 80 de $x tiene que llegar aquí."
  fi
done
if command -v ufw >/dev/null && ufw status 2>/dev/null | grep -q '^Status: active'; then
  ufw status 2>/dev/null | grep -Eq '^(80|80/tcp|Nginx Full|Nginx HTTP|WWW)[[:space:]].*ALLOW' ||
    echo "AVISO: UFW activo y no se ve el 80 abierto. Let's Encrypt valida desde varios países: sin el 80 abierto (y sin geobloqueo en él) falla."
  if [[ $hay_v6 -eq 1 ]] && ! grep -qs '^IPV6=yes' /etc/default/ufw; then
    echo "AVISO: UFW con IPV6 distinto de yes en /etc/default/ufw: las reglas no se aplican a IPv6."
  fi
fi

# ---------------------------------------------------------------- acme.sh
if [[ ! -x "$ACME" ]]; then
  echo "Instalando acme.sh..."
  curl -fsSL https://get.acme.sh | sh -s ${correo:+email="$correo"}
fi
install -d -m 700 "$ACME_CONF"
acme() { "$ACME" --home /root/.acme.sh --config-home "$ACME_CONF" "$@"; }
acme --set-default-ca --server letsencrypt
[[ -n "$correo" ]] && acme --update-account --accountemail "$correo" >/dev/null 2>&1 || true
if [[ $MODO == standalone ]] && ! command -v socat >/dev/null; then
  echo "Instalando socat (lo necesita acme.sh en modo standalone)..."
  apt-get install -y -qq socat >/dev/null
fi
DOMS=(); for x in "${IPS[@]}"; do DOMS+=(-d "$x"); done

# ---------------------------------------------------------------- nginx: desafío
# Let's Encrypt pide http://IP/.well-known/acme-challenge/<token> con Host: IP
# (Host: [IPv6] para IPv6). Se crea un server {} para esos Host que solo sirve el
# desafío y manda el resto a https. Si otro server {} ya tiene uno de esos
# server_name, no se toca: basta con que sirva la carpeta del desafío (se
# comprueba abajo con una petición local por cada IP).
if [[ $MODO == nginx ]]; then
  install -d -m 755 "$WEBROOT/.well-known/acme-challenge"
  conf="/etc/nginx/conf.d/certificado-ip-$NOMBRE.conf"
  ajeno=""
  for x in "${IPS[@]}"; do
    if [[ "$x" == *:* ]]; then
      f="$(grep -rlF "[$x]" /etc/nginx 2>/dev/null | grep -vx "$conf" | xargs -r grep -lE 'server_name' | head -1 || true)"
    else
      f="$(grep -rlE "server_name[^;]*[[:space:]]${x//./\\.}([[:space:];]|$)" /etc/nginx 2>/dev/null | grep -vx "$conf" | head -1 || true)"
    fi
    [[ -n "$f" ]] && ajeno="$f"
  done
  if [[ -z "$ajeno" && ! -f "$conf" ]]; then
    nombres=""; for x in "${IPS[@]}"; do nombres+=" $(host_de "$x")"; done
    escucha="    listen 80;"
    [[ $hay_v6 -eq 1 ]] && escucha+=$'\n'"    listen [::]:80;"
    install -d -m 700 /root/backups
    tar -czf "/root/backups/nginx-certificado-ip-$(date +%F-%H%M%S).tar.gz" /etc/nginx 2>/dev/null
    cat > "$conf" <<EOF
# Generado por certificado-comodin/ip.sh: desafío HTTP-01 de Let's Encrypt para ${IPS[*]}.
server {
$escucha
    server_name$nombres;
    location ^~ /.well-known/acme-challenge/ {
        root $WEBROOT;
        default_type text/plain;
    }
    location / {
        return 301 https://\$host\$request_uri;
    }
}
EOF
    if ! nginx -t >/dev/null 2>&1; then
      rm -f "$conf"; nginx -t || true
      die "nginx -t falla con $conf; se ha quitado y nginx sigue como estaba"
    fi
    systemctl reload nginx
    echo "Creado $conf (respaldo previo de /etc/nginx en /root/backups/)"
  fi
  # Prueba local: si nginx no entrega el desafío, Let's Encrypt tampoco lo verá.
  testigo="comprobacion-$RANDOM$RANDOM"
  echo "$testigo" > "$WEBROOT/.well-known/acme-challenge/$testigo"
  fallan=()
  for x in "${IPS[@]}"; do
    visto="$(curl -s -m 5 -H "Host: $(host_de "$x")" "http://127.0.0.1/.well-known/acme-challenge/$testigo" || true)"
    [[ "$visto" == "$testigo" ]] || fallan+=("$(host_de "$x")")
  done
  rm -f "$WEBROOT/.well-known/acme-challenge/$testigo"
  if [[ ${#fallan[@]} -gt 0 ]]; then
    die "nginx no entrega el desafío para Host: ${fallan[*]}.${ajeno:+ El server {} de $ajeno ya usa ese nombre: añádele}
    location ^~ /.well-known/acme-challenge/ { root $WEBROOT; default_type text/plain; }
  y repite."
  fi
  echo "nginx entrega el desafío para ${IPS[*]} (comprobado en local)."
  RETO=(-w "$WEBROOT")
else
  RETO=(--standalone)                 # acme.sh escucha en IPv4 e IPv6 a la vez
fi

# ---------------------------------------------------------------- prueba
if [[ $modo == prueba ]]; then
  rm -rf "$DIR/prueba-ip"; install -d -m 700 "$DIR/prueba-ip"
  acme --issue --server letsencrypt_test --cert-home "$DIR/prueba-ip" "${DOMS[@]}" "${RETO[@]}" \
    --cert-profile shortlived --days "$DIAS_RENOVAR" ||
    die "la emisión de prueba falló; detalle arriba y en $LOG (¿llega el puerto 80 de cada IP desde internet?)"
  cer="$(find "$DIR/prueba-ip" -name fullchain.cer | head -1)"
  echo
  echo "PRUEBA CORRECTA (staging, no vale en navegadores):"
  openssl x509 -noout -issuer -enddate -ext subjectAltName -in "$cer" 2>/dev/null | sed 's/^/  /'
  echo "Ya se puede emitir el real: $0 ${IPS[*]}"
  exit 0
fi

# ---------------------------------------------------------------- emisión
rc=0
acme --issue "${DOMS[@]}" "${RETO[@]}" --cert-profile shortlived --days "$DIAS_RENOVAR" || rc=$?
[[ $rc -eq 0 || $rc -eq 2 ]] || die "acme.sh --issue falló (código $rc); detalle arriba y en $LOG"

install -d -m 700 "$DESTINO"
acme --install-cert -d "$PRINCIPAL" \
  --key-file "$DESTINO/key.pem" \
  --fullchain-file "$DESTINO/fullchain.pem" \
  ${recarga:+--reloadcmd "$recarga"}
chmod 600 "$DESTINO/key.pem"

if [[ $MODO == nginx && ! -f "$SNIPPET" ]]; then
  install -d "$(dirname "$SNIPPET")"
  cat > "$SNIPPET" <<EOF
# Generado por certificado-comodin/ip.sh. Se incluye en el server { listen 443 ssl; server_name ${IPS[*]}; ... }
ssl_certificate     $DESTINO/fullchain.pem;
ssl_certificate_key $DESTINO/key.pem;
ssl_protocols       TLSv1.2 TLSv1.3;
EOF
fi

if [[ -f "$REG" ]] && grep -qs "^$PRINCIPAL|" "$REG"; then
  grep -v "^$PRINCIPAL|" "$REG" > "$REG.nuevo" || true
  mv "$REG.nuevo" "$REG"
fi
echo "$PRINCIPAL|$MODO|$DESTINO|${IPS[*]}" >> "$REG"

# ---------------------------------------------------------------- renovación
# Dos veces al día: el certificado dura ~6 días y se renueva a los 3, así que un
# fallo tiene 3 días y varios reintentos antes de caducar.
cron=/etc/cron.d/certificado-ip
if [[ ! -f "$cron" ]]; then
  m=$((RANDOM % 60))
  cat > "$cron" <<EOF
# certificado-comodin/ip.sh: renovación de los certificados de IP ($DIR)
$m 4,16 * * * root $ACME --cron --home /root/.acme.sh --config-home $ACME_CONF >> $LOG 2>&1
EOF
  chmod 644 "$cron"
  echo "Renovación programada en $cron"
fi

echo
echo "Listo: $DESTINO/fullchain.pem y key.pem"
if [[ $MODO == nginx ]]; then
  nombres=""; for x in "${IPS[@]}"; do nombres+=" $(host_de "$x")"; done
  echo "Falta activarlo en el sitio (ver README):"
  echo "  server { listen 443 ssl;$([[ $hay_v6 -eq 1 ]] && echo ' listen [::]:443 ssl;') server_name$nombres; include snippets/ssl-$NOMBRE.conf; ... }"
fi
echo "Estado: $0 --estado   ·   Alerta para Kuma: $0 --alerta 2"
