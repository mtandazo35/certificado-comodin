#!/usr/bin/env bash
# Emite (o renueva) el certificado comodín *.DOMINIO de Let's Encrypt por DNS-01
# con la API del proveedor del DNS (DirectAdmin, cPanel o Cloudflare) y lo
# reparte a los servidores nginx (distribuir.sh).
#
#   ./emitir.sh              emite el real, lo reparte y deja la renovación en cron
#   ./emitir.sh --prueba     emite contra el staging de Let's Encrypt: no reparte,
#                            no toca el certificado real ni el cron
#   ./emitir.sh --verificar  solo comprueba las credenciales del DNS y sale
#
# Se ejecuta una vez a mano. Deja un cron propio que renueva y vuelve a repartir.
set -Eeuo pipefail

DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
die() { echo "ERROR: $*" >&2; exit 1; }

modo=normal
for a in "$@"; do
  case "$a" in
    --prueba)    modo=prueba ;;
    --verificar) modo=verificar ;;
    -h|--help)   sed -n '2,11p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
    *) die "opción desconocida: $a (usar --prueba, --verificar o nada)" ;;
  esac
done

. "$DIR/comun.sh"

[[ $EUID -eq 0 ]] || die "hay que ejecutarlo como root"
[[ "$DOMINIO" != *ejemplo.com ]] || die "comodin.conf todavía tiene el dominio de ejemplo"
command -v curl >/dev/null || die "falta curl (apt install curl)"
if [[ $modo == normal ]]; then
  [[ -f "$DIR/servidores.txt" ]] || die "falta $DIR/servidores.txt (copiar servidores.txt.ejemplo y editarlo)"
  [[ -f "$CLAVE" ]] || die "falta la clave SSH $CLAVE (ver README, paso 2)"
fi

case "${PROVEEDOR:-}" in
  directadmin) HOOK=dns_da;      VARS=(DA_Api) ;;
  cpanel)      HOOK=dns_cpanel;  VARS=(cPanel_Username cPanel_Apitoken cPanel_Hostname) ;;
  cloudflare)  HOOK=dns_cf;      VARS=(CF_Token CF_Zone_ID) ;;
  *) die "PROVEEDOR debe ser directadmin, cpanel o cloudflare (está: '${PROVEEDOR:-}')" ;;
esac

exec > >(tee -a "$LOG") 2>&1
echo "== $(date '+%F %T') emitir.sh $modo: *.$DOMINIO ($PROVEEDOR)"

if [[ ! -x "$ACME" ]]; then
  echo "Instalando acme.sh..."
  curl -fsSL https://get.acme.sh | sh -s email="$CORREO"
fi
install -d -m 700 "$ACME_CONF"
acme() { "$ACME" --home /root/.acme.sh --config-home "$ACME_CONF" "$@"; }
acme --set-default-ca --server letsencrypt

# ---------------------------------------------------------------- credenciales
# Se piden solo si acme.sh no las tiene ya guardadas en ./acme/account.conf.
# acme.sh las guarda al emitir, así que unas credenciales que no pasan la
# comprobación de abajo nunca llegan a guardarse.
guardada() { grep -qs "$1=" "$ACME_CONF/account.conf"; }
leer() {      # leer VARIABLE "texto" secreta(s/n)
  local valor
  if [[ "$3" == s ]]; then read -rsp "$2: " valor </dev/tty; echo
  else read -rp "$2: " valor </dev/tty; fi
  [[ -n "$valor" ]] || die "$1 vacío"
  export "$1=$valor"
}
# Valor de una credencial: la recién escrita o la que guardó acme.sh (SAVED_<VAR>).
valor() {
  if [[ -n "${!1:-}" ]]; then printf '%s' "${!1}"; return; fi
  (
    set +u
    [[ -f "$ACME_CONF/account.conf" ]] && . "$ACME_CONF/account.conf"
    v="SAVED_$1"
    printf '%s' "${!v:-${!1:-}}"
  )
}

faltan=0
for v in "${VARS[@]}"; do guardada "$v" || faltan=1; done
if [[ $faltan -eq 1 ]]; then
  echo
  case "$PROVEEDOR" in
    directadmin)
      echo "DirectAdmin: Login Key con CMD_API_DNS_CONTROL y CMD_API_SHOW_DOMAINS."
      leer DA_Api "DA_Api (https://USUARIO:LOGIN_KEY@SERVIDOR-DIRECTADMIN:2222)" s
      [[ "$DA_Api" == https://*:*@* ]] || die "formato de DA_Api no válido"
      ;;
    cpanel)
      echo "cPanel: token de Security → Manage API Tokens."
      leer cPanel_Username "Usuario de cPanel" n
      leer cPanel_Apitoken "Token de la API" s
      leer cPanel_Hostname "Servidor (https://SERVIDOR-CPANEL:2083)" n
      [[ "$cPanel_Hostname" == https://* ]] || die "cPanel_Hostname debe empezar por https://"
      ;;
    cloudflare)
      echo "Cloudflare: token con Zone > DNS > Edit solo para esta zona."
      leer CF_Token "Token de la API" s
      leer CF_Zone_ID "Zone ID (Overview de la zona, columna derecha)" n
      ;;
  esac
fi
[[ "$PROVEEDOR" == directadmin ]] && export DA_Api_Insecure="${DA_API_INSECURE:-0}"
for v in "${VARS[@]}"; do
  val="$(valor "$v")"
  [[ -n "$val" ]] || die "no se encontró $v (ni escrita ni guardada en $ACME_CONF/account.conf)"
  export "$v=$val"
done

# ---------------------------------------------------------------- comprobación
# Una llamada de lectura a la API del proveedor ANTES de emitir: un token mal
# copiado, caducado o de otra zona se detecta en segundos y no tras esperar
# ESPERA_DNS. Las credenciales van a curl por stdin (-K -), no como argumento,
# para que no se vean en `ps`.
api() {       # api URL [CABECERA] -> cuerpo de la respuesta
  local k=()
  [[ "${INSEGURO:-0}" == 1 ]] && k=(-k)
  { printf 'url = "%s"\n' "$1"
    [[ -n "${2:-}" ]] && printf 'header = "%s"\n' "$2"
    true; } | curl -sS --max-time 20 "${k[@]}" -K -
}
# De una lista de dominios (uno por línea) devuelve el que contiene a DOMINIO.
zona_de() {
  local z mejor=""
  while read -r z; do
    [[ -n "$z" ]] || continue
    if [[ "$DOMINIO" == "$z" || "$DOMINIO" == *."$z" ]] && (( ${#z} > ${#mejor} )); then mejor="$z"; fi
  done
  printf '%s' "$mejor"
}
corto() { tr -s '\r\n\t ' ' ' | head -c 300; }

verificar_credenciales() {
  local r zona dominios
  echo "Comprobando las credenciales de $PROVEEDOR..."
  case "$PROVEEDOR" in
    cloudflare)
      r="$(api "https://api.cloudflare.com/client/v4/zones/$CF_Zone_ID" "Authorization: Bearer $CF_Token")" ||
        die "no se pudo conectar con api.cloudflare.com"
      [[ "$(tr -d ' \n' <<<"$r")" == *'"success":true'* ]] ||
        die "Cloudflare rechaza el token o el Zone ID: $(grep -oE '"message": *"[^"]*"' <<<"$r" | cut -d'"' -f4 | head -3 | paste -sd';' -)"
      zona="$(grep -oE '"name": *"[^"]*"' <<<"$r" | head -1 | cut -d'"' -f4)"
      ;;
    directadmin)
      r="$(INSEGURO="${DA_API_INSECURE:-0}" api "$DA_Api/CMD_API_SHOW_DOMAINS")" ||
        die "no se pudo conectar con DirectAdmin (si su certificado no es válido: DA_API_INSECURE=1)"
      dominios="$(tr '&' '\n' <<<"$r" | sed -n -E 's/^list(\[\]|%5B%5D)=//p')"
      [[ -n "$dominios" ]] || die "DirectAdmin no devuelve la lista de dominios (Login Key, permisos o IP permitida): $(corto <<<"$r")"
      zona="$(zona_de <<<"$dominios")"
      [[ -n "$zona" ]] || die "la cuenta de DirectAdmin no tiene ningún dominio que contenga $DOMINIO (tiene: $(tr '\n' ' ' <<<"$dominios"))"
      r="$(INSEGURO="${DA_API_INSECURE:-0}" api "$DA_Api/CMD_API_DNS_CONTROL?domain=$zona&urlencoded=yes")" ||
        die "no se pudo leer la zona $zona en DirectAdmin"
      [[ -n "$r" && "$r" != *error=1* && "$r" != *'<html'* ]] ||
        die "la Login Key no puede usar CMD_API_DNS_CONTROL en $zona: $(corto <<<"$r")"
      ;;
    cpanel)
      r="$(api "$cPanel_Hostname/execute/DomainInfo/list_domains" "Authorization: cpanel $cPanel_Username:$cPanel_Apitoken")" ||
        die "no se pudo conectar con $cPanel_Hostname"
      r="$(tr -d ' \n' <<<"$r")"
      [[ "$r" == *'"status":1'* ]] || die "cPanel rechaza el usuario o el token: $(corto <<<"$r")"
      dominios="$(grep -oE '"[A-Za-z0-9.-]+\.[A-Za-z]{2,}"' <<<"$r" | tr -d '"' | sort -u)"
      zona="$(zona_de <<<"$dominios")"
      [[ -n "$zona" ]] || die "la cuenta de cPanel no tiene ningún dominio que contenga $DOMINIO"
      ;;
  esac
  [[ -n "$zona" && ( "$DOMINIO" == "$zona" || "$DOMINIO" == *."$zona" ) ]] ||
    die "la zona de esas credenciales es '${zona:-?}' y no contiene $DOMINIO"
  echo "Credenciales correctas: la API responde y la zona $zona es de esta cuenta."
}
verificar_credenciales
[[ $modo == verificar ]] && exit 0

# ---------------------------------------------------------------- prueba
# Staging de Let's Encrypt: mismo proceso completo (API, TXT, propagación,
# validación) sin gastar los límites del real. Va a ./prueba/ (--cert-home) para
# que no se mezcle con el real ni lo renueve el cron.
if [[ $modo == prueba ]]; then
  rm -rf "$DIR/prueba"
  install -d -m 700 "$DIR/prueba"
  acme --issue --server letsencrypt_test --cert-home "$DIR/prueba" \
    --dns "$HOOK" -d "*.$DOMINIO" -d "$DOMINIO" --dnssleep "${ESPERA_DNS:-300}" ||
    die "la emisión de prueba falló; detalle arriba y en $LOG"
  cer="$(find "$DIR/prueba" -name fullchain.cer | head -1)"
  echo
  echo "PRUEBA CORRECTA (certificado de staging, no vale en navegadores):"
  openssl x509 -noout -subject -issuer -enddate -in "$cer" | sed 's/^/  /'
  echo "Ya se puede emitir el real: $0"
  exit 0
fi

# ---------------------------------------------------------------- emisión
rc=0
acme --issue --dns "$HOOK" -d "*.$DOMINIO" -d "$DOMINIO" --dnssleep "${ESPERA_DNS:-300}" || rc=$?
# 2 = el certificado sigue vigente y no toca renovarlo: no es error.
[[ $rc -eq 0 || $rc -eq 2 ]] || die "acme.sh --issue falló (código $rc); detalle arriba y en $LOG"

install -d -m 700 "$DIR/actual"
acme --install-cert -d "*.$DOMINIO" \
  --key-file "$KEY" \
  --fullchain-file "$CRT" \
  --reloadcmd "$DIR/distribuir.sh" ||
  echo "AVISO: el reparto tuvo errores (detalle arriba). Corregir y repetir: $DIR/distribuir.sh"
chmod 600 "$KEY"

# ---------------------------------------------------------------- renovación
# El cron que instala acme.sh solo mira su config-home por defecto: este dominio
# necesita el suyo. Un minuto al azar para no coincidir con otros dominios.
cron="/etc/cron.d/certificado-comodin-${DOMINIO//./-}"
if [[ ! -f "$cron" ]]; then
  cat > "$cron" <<EOF
# certificado-comodin: renovación de *.$DOMINIO ($DIR)
$((RANDOM % 60)) 3 * * * root $ACME --cron --home /root/.acme.sh --config-home $ACME_CONF >> $LOG 2>&1
EOF
  chmod 644 "$cron"
  echo "Renovación diaria programada en $cron"
fi

echo
echo "Listo. Próxima renovación: $ACME --list --config-home $ACME_CONF   ·   Estado: $DIR/estado.sh"
