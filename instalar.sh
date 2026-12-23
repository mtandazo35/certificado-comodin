#!/usr/bin/env bash
# Instalación rápida (one-liner) de certificado-comodin. Descarga o actualiza el
# repo en /root y lanza el modo pedido:
#
#   curl -fsSL https://raw.githubusercontent.com/mtandazo35/certificado-comodin/main/instalar.sh | sudo bash -s -- MODO ...
#
# Modos:
#   ip [--prueba] [--correo C] [--recarga CMD] IP [IP...]
#       Certificado para IPs públicas (IPv4/IPv6), sin dominio. En el servidor de esas IPs.
#   comodin --proveedor directadmin|cpanel|cloudflare --dominio D --correo C
#           [--servidores "IP IP..."] [--prueba | --verificar]
#       Comodín *.D por DNS-01. En el servidor de gestión. Sin --servidores ni
#       servidores.txt solo comprueba las credenciales y explica el siguiente paso.
#   actualizar
#       Solo descarga la última versión de los scripts.
#
# Todo el script va dentro de main() para que bash lo lea entero antes de
# ejecutar nada: con "curl | bash", un comando que lea stdin se comería el resto.

main() {
  set -Eeuo pipefail
  local REPO=https://github.com/mtandazo35/certificado-comodin.git
  local BASE=/root/certificado-comodin
  die() { echo "ERROR: $*" >&2; exit 1; }
  ayuda() {
    cat <<'EOF'
Uso: curl -fsSL https://raw.githubusercontent.com/mtandazo35/certificado-comodin/main/instalar.sh | sudo bash -s -- MODO ...

  ip [--prueba] [--correo C] [--recarga CMD] IP [IP...]
  comodin --proveedor directadmin|cpanel|cloudflare --dominio D --correo C [--servidores "IP IP..."] [--prueba|--verificar]
  actualizar
EOF
  }

  [[ $# -gt 0 ]] || { ayuda; exit 1; }
  local modo="$1"; shift

  # ------------------------------------------------ argumentos (antes de tocar nada)
  local proveedor="" dominio="" correo="" servidores="" accion=""
  case "$modo" in
    ip)
      [[ $# -gt 0 ]] || die "modo ip: falta al menos una IP (ej. ... -- ip 198.51.100.7 2001:db8::7)"
      ;;
    comodin)
      while [[ $# -gt 0 ]]; do
        case "$1" in
          --proveedor)  proveedor="${2:-}"; shift 2 || die "--proveedor sin valor" ;;
          --dominio)    dominio="${2:-}"; shift 2 || die "--dominio sin valor" ;;
          --correo)     correo="${2:-}"; shift 2 || die "--correo sin valor" ;;
          --servidores) servidores="${2:-}"; shift 2 || die "--servidores sin valor" ;;
          --prueba|--verificar) accion="$1"; shift ;;
          *) die "modo comodin: opción desconocida '$1'" ;;
        esac
      done
      [[ "$proveedor" =~ ^(directadmin|cpanel|cloudflare)$ ]] || die "--proveedor debe ser directadmin, cpanel o cloudflare"
      [[ "$dominio" =~ ^[A-Za-z0-9.-]+\.[A-Za-z]{2,}$ && "$dominio" != *..* ]] || die "--dominio no válido (ej. int.midominio.com)"
      [[ "$correo" == ?*@?*.?* ]] || die "--correo no válido"
      ;;
    actualizar) ;;
    -h|--help|ayuda) ayuda; exit 0 ;;
    *) ayuda; die "modo desconocido: $modo" ;;
  esac

  [[ $EUID -eq 0 ]] || die "hay que ejecutarlo como root (curl ... | sudo bash -s -- ...)"

  # ------------------------------------------------ descargar / actualizar
  if ! command -v git >/dev/null; then
    echo "Instalando git..."
    apt-get update -qq </dev/null && apt-get install -y -qq git curl </dev/null >/dev/null
  fi
  traer() {     # traer CARPETA: clona o actualiza el repo ahí; lo local (conf, acme/, actual/) no se toca
    if [[ -d "$1/.git" ]]; then
      git -C "$1" pull -q --ff-only </dev/null ||
        echo "AVISO: no se pudo actualizar $1 (¿cambios locales en los scripts?); se usa la versión que hay."
    elif [[ -e "$1" ]]; then
      die "$1 existe y no es una copia del repo; muévela y repite"
    else
      git clone -q "$REPO" "$1" </dev/null
    fi
  }
  traer "$BASE"
  echo "Scripts en $BASE ($(git -C "$BASE" log -1 --format='%h %cs'))"

  case "$modo" in
    actualizar)
      # Las otras carpetas de dominio (copias con su propio comodin.conf) también.
      local d
      for d in /root/certificado-comodin-*/; do [[ -d "$d.git" ]] && traer "${d%/}" && echo "Actualizado ${d%/}"; done
      exit 0
      ;;

    ip)
      exec "$BASE/ip.sh" "$@"
      ;;

    comodin)
      # Un dominio por carpeta: si la base ya es de otro dominio, va a la suya.
      local dir="$BASE" actual=""
      [[ -f "$BASE/comodin.conf" ]] && actual="$(. "$BASE/comodin.conf"; echo "${DOMINIO:-}")"
      if [[ -n "$actual" && "$actual" != "$dominio" ]]; then
        dir="$BASE-$dominio"
        traer "$dir"
        echo "$BASE ya es de $actual: este dominio va en $dir"
      fi

      if [[ ! -f "$dir/comodin.conf" ]]; then
        sed -e "s|^PROVEEDOR=.*|PROVEEDOR=\"$proveedor\"|" \
            -e "s|^DOMINIO=.*|DOMINIO=\"$dominio\"|" \
            -e "s|^CORREO=.*|CORREO=\"$correo\"|" "$dir/comodin.conf.ejemplo" > "$dir/comodin.conf"
        chmod 600 "$dir/comodin.conf"
        echo "Creado $dir/comodin.conf"
      else
        local p d
        p="$(. "$dir/comodin.conf"; echo "${PROVEEDOR:-}")"; d="$(. "$dir/comodin.conf"; echo "${DOMINIO:-}")"
        [[ "$p" == "$proveedor" && "$d" == "$dominio" ]] ||
          die "$dir/comodin.conf ya existe con PROVEEDOR=$p DOMINIO=$d; edítalo a mano si hay que cambiarlo"
      fi

      if [[ -n "$servidores" ]]; then
        local s
        for s in ${servidores//,/ }; do
          grep -qsx "$s" "$dir/servidores.txt" || echo "$s" >> "$dir/servidores.txt"
        done
        echo "Servidores nginx: $(grep -v '^#' "$dir/servidores.txt" | tr '\n' ' ')"
      fi

      if [[ ! -f /root/.ssh/comodin ]]; then
        install -d -m 700 /root/.ssh
        ssh-keygen -q -t ed25519 -f /root/.ssh/comodin -N '' -C certificado-comodin </dev/null
        echo "Creada la clave SSH /root/.ssh/comodin"
      fi

      if [[ -z "$accion" && ! -s "$dir/servidores.txt" ]]; then
        # Sin servidores todavía: solo se comprueban las credenciales.
        "$dir/emitir.sh" --verificar
        local yo
        yo="$(ip -4 route get 1.1.1.1 2>/dev/null | sed -n 's/.* src \([0-9.]*\).*/\1/p')"
        cat <<EOF

Siguiente paso:
 1. En cada servidor nginx, añade a /root/.ssh/authorized_keys:
      from="${yo:-IP-INTERNA-DE-ESTE-SERVIDOR}" $(cat /root/.ssh/comodin.pub)
 2. Prueba contra el staging y emite el real (repite el one-liner con --servidores):
      ... | sudo bash -s -- comodin --proveedor $proveedor --dominio $dominio --correo $correo --servidores "IP1 IP2" --prueba
      ... | sudo bash -s -- comodin --proveedor $proveedor --dominio $dominio --correo $correo
EOF
        exit 0
      fi
      exec "$dir/emitir.sh" ${accion:+"$accion"}
      ;;
  esac
}

main "$@"
