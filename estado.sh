#!/usr/bin/env bash
# Muestra, por servidor, hasta cuándo vale el certificado comodín que tiene en
# disco, los días que le quedan, si coincide con el del servidor de gestión y
# cuántos sitios de nginx lo usan.
#
#   ./estado.sh              tabla, siempre sale con 0
#   ./estado.sh --alerta 20  además sale con 1 y una línea "ALERTA: ..." si el de
#                            gestión o algún servidor vence en menos de 20 días,
#                            no tiene el certificado actual o no responde por SSH.
#                            Si todo está bien, última línea "OK: ..." y sale con 0.
#                            Pensado para cron + Uptime Kuma (push) o Zabbix.
set -uo pipefail

DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

umbral=""
while [[ $# -gt 0 ]]; do
  case "$1" in
    --alerta)
      [[ "${2:-}" =~ ^[0-9]+$ ]] || { echo "ERROR: --alerta necesita un número de días (ej. --alerta 20)" >&2; exit 2; }
      umbral="$2"; shift 2 ;;
    -h|--help) sed -n '2,11p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
    *) echo "ERROR: opción desconocida: $1" >&2; exit 2 ;;
  esac
done

. "$DIR/comun.sh"

alertas=()
# Días que faltan hasta una fecha de openssl ("Mar  1 12:00:00 2027 GMT"); vacío si no se entiende.
dias() { local s; s="$(date -d "$1" +%s 2>/dev/null)" || return 0; echo $(( (s - $(date +%s)) / 86400 )); }
revisar() {   # revisar NOMBRE DIAS
  [[ -z "$umbral" ]] && return
  if [[ -z "$2" ]]; then alertas+=("$1 sin fecha de vencimiento")
  elif (( $2 < umbral )); then alertas+=("$1 vence en $2 días"); fi
}

if [[ -s "$CRT" ]]; then
  local_sha="$(sha256sum "$CRT" | cut -d' ' -f1)"
  vence="$(openssl x509 -enddate -noout -in "$CRT" | cut -d= -f2)"
  d="$(dias "$vence")"
  echo "Gestión: *.$DOMINIO ($PROVEEDOR) vence $vence (${d:-?} días)"
  revisar gestión "$d"
else
  local_sha=""
  echo "Gestión: sin certificado todavía (ejecutar emitir.sh)"
  alertas+=("gestión sin certificado")
fi
echo

if [[ -f "$DIR/servidores.txt" ]]; then
  printf '%-22s %-26s %-6s %-10s %s\n' SERVIDOR VENCE DÍAS "¿ACTUAL?" "SITIOS QUE LO USAN"
  while read -r linea <&3; do
    linea="${linea%%#*}"; linea="${linea// /}"
    [[ -z "$linea" ]] && continue
    host="${linea%%:*}"; puerto=22
    [[ "$linea" == *:* ]] && puerto="${linea##*:}"
    datos="$(ssh -n "${SSH_OPC[@]}" -p "$puerto" "root@$host" "
      f='$DESTINO/fullchain.pem'
      if [ -s \"\$f\" ]; then
        echo \"\$(openssl x509 -enddate -noout -in \"\$f\" | cut -d= -f2)|\$(sha256sum \"\$f\" | cut -d' ' -f1)\"
      else echo 'sin certificado|'; fi
      nginx -T 2>/dev/null | grep -c 'include.*ssl-$DOMINIO.conf'
      true
    " 2>/dev/null)"
    if [[ $? -eq 255 ]]; then
      printf '%-22s %s\n' "$linea" "SIN ACCESO por SSH"
      alertas+=("$linea sin acceso por SSH")
      continue
    fi
    vence="$(sed -n 1p <<<"$datos" | cut -d'|' -f1)"
    sha="$(sed -n 1p <<<"$datos" | cut -d'|' -f2)"
    sitios="$(sed -n 2p <<<"$datos")"
    actual="no"; [[ -n "$sha" && "$sha" == "$local_sha" ]] && actual="sí"
    d=""; [[ -n "$sha" ]] && d="$(dias "$vence")"
    printf '%-22s %-26s %-6s %-10s %s\n' "$linea" "$vence" "${d:--}" "$actual" "${sitios:-0}"
    if [[ -z "$sha" ]]; then alertas+=("$linea sin certificado")
    else
      [[ "$actual" == no ]] && alertas+=("$linea no tiene el certificado actual")
      revisar "$linea" "$d"
    fi
  done 3< "$DIR/servidores.txt"
else
  echo "(sin servidores.txt)"
fi

[[ -z "$umbral" ]] && exit 0
echo
if [[ ${#alertas[@]} -gt 0 ]]; then
  echo "ALERTA: *.$DOMINIO: $(IFS=';'; echo "${alertas[*]}" | sed 's/;/; /g')"
  exit 1
fi
echo "OK: *.$DOMINIO al día en gestión y en todos los servidores (umbral $umbral días)"
