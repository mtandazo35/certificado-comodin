#!/usr/bin/env bash
# Certificado de Let's Encrypt para una IP PÚBLICA, sin dominio.
#
# Se ejecuta EN el servidor que recibe el tráfico de esa IP: Let's Encrypt valida
# por HTTP-01 conectando desde internet al puerto 80 de la IP (DNS-01 no vale para
# IPs). Perfil "shortlived": dura 160 horas (~6 días) y se renueva a los 3.
#
#   ./ip.sh IP                       emite, instala y deja la renovación en cron
#   ./ip.sh --prueba IP              lo mismo contra el staging, sin instalar nada
#   ./ip.sh --correo admin@x.com IP  correo de la cuenta (solo la primera vez)
#   ./ip.sh --recarga "CMD" IP       sin nginx: comando tras cada renovación
#   ./ip.sh --estado                 vencimiento de las IPs de este servidor
#   ./ip.sh --alerta 2               sale con 1 si alguna vence en menos de 2 días
set -Eeuo pipefail

DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ACME=/root/.acme.sh/acme.sh
ACME_CONF="$DIR/acme-ip"              # config-home propio: no se mezcla con el comodín
REG="$ACME_CONF/instalados.txt"       # IP|modo|carpeta del certificado instalado
LOG=/var/log/certificado-ip.log
WEBROOT=/var/www/certificado-ip
DIAS_RENOVAR=3                        # la mitad de la vida del certificado (recomendación de LE)

die() { echo "ERROR: $*" >&2; exit 1; }
ayuda() { sed -n '2,14p' "$0" | sed 's/^# \{0,1\}//'; }

# ---------------------------------------------------------------- argumentos
modo=normal; correo=""; recarga=""; umbral=""; ips=()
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
    *)         ips+=("$1"); shift ;;
  esac
done

# ---------------------------------------------------------------- IPs
# Solo IPv4 pública. Let's Encrypt rechaza las privadas y las reservadas; aquí se
# cortan antes para no gastar un intento.
ipv4_publica() {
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

# ---------------------------------------------------------------- estado / alerta
if [[ $modo == estado ]]; then
  [[ -s "$REG" ]] || { echo "No hay certificados de IP instalados en este servidor."; [[ -z "$umbral" ]] && exit 0; echo "ALERTA: ningún certificado de IP instalado"; exit 1; }
  alertas=()
  printf '%-18s %-10s %-26s %s\n' IP MODO VENCE QUEDAN
  while IFS='|' read -r ip m carpeta; do
    [[ -n "$ip" ]] || continue
    f="$carpeta/fullchain.pem"
    if [[ ! -s "$f" ]]; then
      printf '%-18s %-10s %s\n' "$ip" "$m" "SIN CERTIFICADO en $carpeta"; alertas+=("$ip sin certificado"); continue
    fi
    vence="$(openssl x509 -enddate -noout -in "$f" | cut -d= -f2)"
    horas=$(( ( $(date -d "$vence" +%s) - $(date +%s) ) / 3600 ))
    printf '%-18s %-10s %-26s %dd %dh\n' "$ip" "$m" "$vence" $((horas / 24)) $((horas % 24))
    [[ -n "$umbral" ]] && (( horas < umbral * 24 )) && alertas+=("$ip vence en ${horas} h")
  done < "$REG"
  [[ -z "$umbral" ]] && exit 0
  echo
  if [[ ${#alertas[@]} -gt 0 ]]; then
    echo "ALERTA: certificados de IP: $(IFS=';'; echo "${alertas[*]}" | sed 's/;/; /g')"; exit 1
  fi
  echo "OK: certificados de IP al día (umbral $umbral días)"; exit 0
fi

# ---------------------------------------------------------------- comprobaciones
[[ ${#ips[@]} -eq 1 ]] || die "indicar una sola IP pública: ./ip.sh <IP>; ver --help"
IP="${ips[0]}"
r=0; ipv4_publica "$IP" || r=$?
[[ $r -ne 1 ]] || die "'$IP' no es una IPv4 válida (por ahora solo IPv4)"
IP="$IP_NORMAL"
[[ $r -ne 2 ]] || die "$IP es privada o reservada: Let's Encrypt no la firma. Para IPs privadas: dominio + emitir.sh (DNS-01) o una CA propia"
[[ $EUID -eq 0 ]] || die "hay que ejecutarlo como root"
command -v curl >/dev/null || die "falta curl (apt install curl)"

if command -v nginx >/dev/null && systemctl is-active --quiet nginx; then
  MODO=nginx
  DESTINO="/etc/nginx/ssl/$IP"
  SNIPPET="/etc/nginx/snippets/ssl-$IP.conf"
  [[ -z "$recarga" ]] || die "--recarga es para servidores sin nginx: con nginx se recarga solo"
  recarga="nginx -t && systemctl reload nginx"
else
  MODO=standalone
  DESTINO="/etc/ssl/certificado-ip/$IP"
  quien="$(ss -ltnpH 'sport = :80' 2>/dev/null | head -1)"
  [[ -z "$quien" ]] || die "el puerto 80 está ocupado y no es un nginx activo: $quien
  Let's Encrypt tiene que poder conectar al 80. Para el modo standalone el 80 tiene que estar libre."
fi

exec > >(tee -a "$LOG") 2>&1
echo "== $(date '+%F %T') ip.sh $modo: $IP ($MODO)"

ip -4 -o addr show 2>/dev/null | grep -qw "inet $IP" ||
  echo "AVISO: $IP no está configurada en este servidor. Si hay NAT, el puerto 80 de $IP tiene que llegar aquí."
if command -v ufw >/dev/null && ufw status 2>/dev/null | grep -q '^Status: active'; then
  ufw status 2>/dev/null | grep -Eq '^(80|80/tcp|Nginx Full|Nginx HTTP|WWW)[[:space:]].*ALLOW' ||
    echo "AVISO: UFW activo y no se ve el 80 abierto. Let's Encrypt valida desde varios países: sin el 80 abierto (y sin geobloqueo en él) falla."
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

# ---------------------------------------------------------------- nginx: desafío
# Let's Encrypt pide http://IP/.well-known/acme-challenge/<token> con Host: IP.
# Se crea un server {} para ese Host que solo sirve el desafío y manda el resto a
# https. Si otro server {} ya tiene server_name IP, no se toca: basta con que sirva
# la carpeta del desafío (se comprueba abajo con una petición local).
if [[ $MODO == nginx ]]; then
  install -d -m 755 "$WEBROOT/.well-known/acme-challenge"
  conf="/etc/nginx/conf.d/certificado-ip-$IP.conf"
  ajeno="$(grep -rlE "server_name[^;]*[[:space:]]${IP//./\\.}([[:space:];]|$)" /etc/nginx 2>/dev/null | grep -vx "$conf" | head -1 || true)"
  if [[ -z "$ajeno" && ! -f "$conf" ]]; then
    install -d -m 700 /root/backups
    tar -czf "/root/backups/nginx-certificado-ip-$(date +%F-%H%M%S).tar.gz" /etc/nginx 2>/dev/null
    cat > "$conf" <<EOF
# Generado por certificado-comodin/ip.sh: desafío HTTP-01 de Let's Encrypt para $IP.
server {
    listen 80;
    server_name $IP;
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
  visto="$(curl -s -m 5 -H "Host: $IP" "http://127.0.0.1/.well-known/acme-challenge/$testigo" || true)"
  rm -f "$WEBROOT/.well-known/acme-challenge/$testigo"
  if [[ "$visto" != "$testigo" ]]; then
    die "nginx no entrega el desafío para Host: $IP.${ajeno:+ El server {} de $ajeno ya usa ese nombre: añádele}
    location ^~ /.well-known/acme-challenge/ { root $WEBROOT; default_type text/plain; }
  y repite."
  fi
  echo "nginx entrega el desafío para $IP (comprobado en local)."
  RETO=(-w "$WEBROOT")
else
  RETO=(--standalone)
fi

# ---------------------------------------------------------------- prueba
if [[ $modo == prueba ]]; then
  rm -rf "$DIR/prueba-ip"; install -d -m 700 "$DIR/prueba-ip"
  acme --issue --server letsencrypt_test --cert-home "$DIR/prueba-ip" -d "$IP" "${RETO[@]}" \
    --cert-profile shortlived --days "$DIAS_RENOVAR" ||
    die "la emisión de prueba falló; detalle arriba y en $LOG (¿llega el puerto 80 de $IP desde internet?)"
  cer="$(find "$DIR/prueba-ip" -name fullchain.cer | head -1)"
  echo
  echo "PRUEBA CORRECTA (staging, no vale en navegadores):"
  openssl x509 -noout -issuer -enddate -ext subjectAltName -in "$cer" 2>/dev/null | sed 's/^/  /'
  echo "Ya se puede emitir el real: $0 $IP"
  exit 0
fi

# ---------------------------------------------------------------- emisión
rc=0
acme --issue -d "$IP" "${RETO[@]}" --cert-profile shortlived --days "$DIAS_RENOVAR" || rc=$?
[[ $rc -eq 0 || $rc -eq 2 ]] || die "acme.sh --issue falló (código $rc); detalle arriba y en $LOG"

install -d -m 700 "$DESTINO"
acme --install-cert -d "$IP" \
  --key-file "$DESTINO/key.pem" \
  --fullchain-file "$DESTINO/fullchain.pem" \
  ${recarga:+--reloadcmd "$recarga"}
chmod 600 "$DESTINO/key.pem"

if [[ $MODO == nginx && ! -f "$SNIPPET" ]]; then
  install -d "$(dirname "$SNIPPET")"
  cat > "$SNIPPET" <<EOF
# Generado por certificado-comodin/ip.sh. Se incluye en el server { listen 443 ssl; server_name $IP; ... }
ssl_certificate     $DESTINO/fullchain.pem;
ssl_certificate_key $DESTINO/key.pem;
ssl_protocols       TLSv1.2 TLSv1.3;
EOF
fi

grep -qs "^$IP|" "$REG" || echo "$IP|$MODO|$DESTINO" >> "$REG"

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
  echo "Falta activarlo en el sitio (ver README): server { listen 443 ssl; server_name $IP; include snippets/ssl-$IP.conf; ... }"
fi
echo "Estado: $0 --estado   ·   Alerta para Kuma: $0 --alerta 2"
