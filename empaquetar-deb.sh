#!/bin/bash

set -euo pipefail

# --- color ANSI estable ---
# Códigos fijos (no dependen del terminal). Se usan solo si la salida es un
# terminal y NO_COLOR no está definido (https://no-color.org). Con tuberías o
# redirecciones la salida es texto plano, sin secuencias de escape.
if [[ -z "${NO_COLOR-}" && -t 1 ]]; then
    C_OK=$'\e[1;32m'; C_INFO=$'\e[36m'; C_RST=$'\e[0m'
else
    C_OK=''; C_INFO=''; C_RST=''
fi
if [[ -z "${NO_COLOR-}" && -t 2 ]]; then
    C_ERR=$'\e[1;31m'; C_WARN=$'\e[1;33m'; C_RST_E=$'\e[0m'
else
    C_ERR=''; C_WARN=''; C_RST_E=''
fi

# Herramientas externas: sin color propio, para salida estable
export DPKG_COLORS=never

die()  { printf '%s\n' "${C_ERR}Error:${C_RST_E} $*" >&2; exit 1; }
warn() { printf '%s\n' "${C_WARN}Aviso:${C_RST_E} $*" >&2; }
ok()   { printf '%s\n' "${C_OK}OK:${C_RST} $*"; }
info() { printf '%s\n' "${C_INFO}Info:${C_RST} $*"; }
# Solo imprime si se pasó --verbose
VERBOSE=0
vinfo() { if [[ $VERBOSE == 1 ]]; then info "$*"; fi; return 0; }

usage() {
    cat <<EOF
Uso:
  $0 init <carpeta> [--edit] [--name <pkg>] [--non-interactive] [-v|--verbose]
      Crea esqueleto de paquete Debian.
      --edit             Abre control y copyright con \$EDITOR
      --name <pkg>       Nombre del paquete (evita el prompt interactivo)
      --non-interactive  Falla si falta --name (útil en CI)

  $0 <carpeta> [--lintian] [--strict-name] [--changelog <archivo>] [-v|--verbose]
      Construye <carpeta>.deb.
      --lintian          Ejecuta lintian al final si está instalado
                         (señal informativa, no certificación)
      --strict-name      Aborta si <carpeta>.deb != Package_Version_Arch.deb
      --changelog <f>    Usa <f> como usr/share/doc/<pkg>/changelog.Debian.gz
                         (sustituye al placeholder de init). Si <f> ya acaba
                         en .gz se copia tal cual; si no, se comprime con gzip -9n.

  Opción global:
      -v, --verbose      Muestra el detalle de cada paso (y el resumen final)

  $0 --help
EOF
}

require_tools() {
    local m=() t
    for t in "$@"; do command -v "$t" >/dev/null 2>&1 || m+=("$t"); done
    if ((${#m[@]})); then die "Faltan herramientas: ${m[*]}"; fi
}

norm() {
    local d="$1"
    while [[ "$d" == */ ]]; do d="${d%/}"; done
    [[ -n "$d" && "$d" != "/" ]] || die "Ruta inválida: '$1'"
    printf '%s\n' "$d"
}

# --- limpieza en error ---
# Solo rastreamos el md5sums que este script ha creado (no existía antes).
# Evita vaciar un CLEANUP global que pudiera tener otros usos.
MD5SUMS_TO_CLEAN=''
cleanup() {
    local rc=$?
    if [[ -n "$MD5SUMS_TO_CLEAN" ]]; then
        rm -f -- "$MD5SUMS_TO_CLEAN" 2>/dev/null || true
    fi
    exit $rc
}
trap cleanup EXIT

do_init() {
    local dir="$1" edit="$2" name="$3" nonint="$4"
    require_tools dpkg-deb mkdir gzip chmod date
    [[ -e "$dir" || -L "$dir" ]] && die "Ya existe: $dir"

    local app="$name"
    if [[ -z "$app" ]]; then
        if [[ "$nonint" == 1 ]]; then
            die "Modo --non-interactive requiere --name <pkg>"
        fi
        read -rp "Nombre de la aplicación (minúsculas): " app
    fi
    [[ "$app" =~ ^[a-z0-9][a-z0-9+.-]+$ ]] || die "Nombre inválido: '$app'"

    vinfo "Creando esqueleto para '$app' en: $dir"
    mkdir -p "$dir/DEBIAN" "$dir/usr/bin" "$dir/usr/share/doc/$app"

    cat > "$dir/DEBIAN/control" <<EOF
Package: $app
Version: 0.1.0-1
Architecture: all
Maintainer: Tu Nombre <tu@email>
Section: misc
Priority: optional
Description: Short description of $app
 Long description of $app.
EOF

    cat > "$dir/usr/share/doc/$app/copyright" <<EOF
Format: https://www.debian.org/doc/packaging-manuals/copyright-format/1.0/
Upstream-Name: $app
Source: https://example.com/$app

Files: *
Copyright: $(date +%Y) Tu Nombre <tu@email>
License: MIT
 TODO: sustituye por el texto completo de la licencia.
EOF

    { echo "$app (0.1.0-1) unstable; urgency=medium"; echo
      echo "  * Initial release."; echo
      echo " -- Tu Nombre <tu@email>  $(date -R)"; } \
        | gzip -9n > "$dir/usr/share/doc/$app/changelog.Debian.gz"

    printf '#!/bin/sh\necho "%s placeholder"\n' "$app" > "$dir/usr/bin/$app"

    chmod 755 "$dir/usr/bin/$app"
    chmod 644 "$dir/DEBIAN/control" \
             "$dir/usr/share/doc/$app/copyright" \
             "$dir/usr/share/doc/$app/changelog.Debian.gz"

    ok "Esqueleto creado en: $dir"
    warn "Ajusta control/copyright antes de distribuir."
    warn "Para construir: $0 $dir"

    if [[ "$edit" == 1 ]]; then
        local -a ed
        read -ra ed <<< "${EDITOR:-nano}"
        if command -v "${ed[0]}" >/dev/null 2>&1; then
            "${ed[@]}" "$dir/DEBIAN/control" \
                       "$dir/usr/share/doc/$app/copyright"
        else
            warn "Editor '${ed[0]}' no encontrado; no se abre nada."
        fi
    fi
}

# Avisa de scripts de mantenedor (0755) y conffiles (0644) con permisos raros.
check_debian_metadata() {
    local dir="$1" bad=0 f
    for f in postinst preinst prerm postrm config; do
        local p="$dir/DEBIAN/$f"
        [[ -f "$p" ]] || continue
        local mode; mode=$(stat -c '%a' "$p")
        if [[ "$mode" != "755" ]]; then
            warn "DEBIAN/$f tiene permisos $mode; debería ser 755"
            bad=1
        fi
    done
    if [[ -f "$dir/DEBIAN/conffiles" ]]; then
        local mode; mode=$(stat -c '%a' "$dir/DEBIAN/conffiles")
        if [[ "$mode" != "644" ]]; then
            warn "DEBIAN/conffiles tiene permisos $mode; debería ser 644"
            bad=1
        fi
    fi
    return $bad
}

do_build() {
    local dir_arg='' want_lintian=0 strict_name=0 changelog=''
    while [[ $# -gt 0 ]]; do
        case "$1" in
            --lintian)     want_lintian=1; shift ;;
            --strict-name) strict_name=1; shift ;;
            --changelog)   [[ $# -ge 2 ]] || die "--changelog requiere un archivo"
                           changelog="$2"; shift 2 ;;
            -h|--help)     usage; exit 0 ;;
            -*)            die "Opción desconocida: $1" ;;
            *)             [[ -z "$dir_arg" ]] || die "Argumento extra: $1"
                           dir_arg="$1"; shift ;;
        esac
    done
    [[ -n "$dir_arg" ]] || die "Uso: $0 <carpeta> [--lintian] [--strict-name]"

    require_tools dpkg-deb awk find sort md5sum
    dpkg-deb --help 2>&1 | grep -q -- '--root-owner-group' \
        || die "dpkg-deb sin --root-owner-group (necesitas dpkg >= 1.19)"

    local dir; dir=$(norm "$dir_arg")
    local control="$dir/DEBIAN/control"
    [[ -f "$control" ]] || die "'$dir' no parece paquete Debian (falta $control)"

    local pkg ver arch
    pkg=$(awk -F': *' '/^Package:/      {print $2; exit}' "$control")
    ver=$(awk -F': *' '/^Version:/      {print $2; exit}' "$control")
    arch=$(awk -F': *' '/^Architecture:/ {print $2; exit}' "$control")
    [[ -n "$pkg" && -n "$ver" && -n "$arch" ]] \
        || die "control incompleto (Package/Version/Architecture)"
    # $pkg se usa en rutas: debe cumplir el mismo criterio que init (sin / ni ..)
    [[ "$pkg" =~ ^[a-z0-9][a-z0-9+.-]+$ && "$pkg" != *..* ]] \
        || die "Package inválido en control: '$pkg'"

    vinfo "Paquete: $pkg  Versión: $ver  Arquitectura: $arch"
    check_debian_metadata "$dir" || warn "Hay metadatos en DEBIAN/ con permisos incorrectos."

    if [[ -n "$changelog" ]]; then
        [[ -f "$changelog" ]] || die "No existe el changelog: $changelog"
        local docdir="$dir/usr/share/doc/$pkg" dest
        dest="$docdir/changelog.Debian.gz"
        mkdir -p "$docdir"
        if [[ "$changelog" == *.gz ]]; then
            gzip -t -- "$changelog" 2>/dev/null || die "Changelog .gz corrupto: $changelog"
            cp -- "$changelog" "$dest"
        else
            gzip -9nc -- "$changelog" > "$dest"
        fi
        # Comprobación orientativa de la cabecera Debian (lintian la exige)
        local head1
        head1=$(zcat -- "$dest" | head -n1)
        if [[ "$head1" != "$pkg ("* || "$head1" != *"; urgency="* ]]; then
            warn "La primera línea del changelog no parece cabecera Debian: '$head1'"
        fi
        vinfo "Changelog Debian: $changelog -> usr/share/doc/$pkg/changelog.Debian.gz"
    fi

    local sums="$dir/DEBIAN/md5sums"
    if [[ ! -e "$sums" ]]; then
        MD5SUMS_TO_CLEAN="$sums"
    fi

    (cd "$dir" && find . -path ./DEBIAN -prune -o -type f -print0 \
        | LC_ALL=C sort -z \
        | while IFS= read -r -d '' f; do md5sum -- "${f#./}"; done) \
        > "$sums"
    vinfo "md5sums generado: $(wc -l < "$sums") ficheros"

    local out="${dir}.deb"
    [[ -e "$out" ]] && warn "Sobrescribiendo '$out'"
    vinfo "Construyendo con dpkg-deb..."
    dpkg-deb --build --root-owner-group "$dir" "$out" || die "dpkg-deb falló"
    vinfo "Tamaño del .deb: $(du -h "$out" | cut -f1)"

    # Build OK: el md5sums debe quedarse aunque el script falle después.
    MD5SUMS_TO_CLEAN=''

    local expect="${pkg}_${ver#*:}_${arch}.deb"
    if [[ "$(basename "$out")" != "$expect" ]]; then
        if ((strict_name)); then
            die "Nombre '$(basename "$out")' != '$expect' (--strict-name)"
        else
            warn "Nombre '$(basename "$out")' != '$expect' (según control)"
        fi
    fi

    if ((want_lintian)); then
        if command -v lintian >/dev/null 2>&1; then
            info "Ejecutando lintian (señal informativa, no certificación)..."
            local lrc=0
            lintian --color never --no-tag-display-limit "$out" || lrc=$?
            if ((lrc == 0)); then
                info "lintian terminó con código 0 (informativo)."
            else
                warn "lintian terminó con código $lrc (informativo; el .deb se conserva)."
            fi
        else
            warn "lintian no instalado; salto la comprobación."
        fi
    fi

    ok "Hecho: $out"
    vinfo "Comprueba el contenido con: dpkg-deb -c \"$out\""
}

parse_init_args() {
    local dir='' edit=0 name='' nonint=0
    while [[ $# -gt 0 ]]; do
        case "$1" in
            --edit)             edit=1; shift ;;
            --name)             [[ $# -ge 2 ]] || die "--name requiere un valor"
                                name="$2"; shift 2 ;;
            --non-interactive)  nonint=1; shift ;;
            -h|--help)          usage; exit 0 ;;
            -*)                 die "Opción desconocida: $1" ;;
            *)                  [[ -z "$dir" ]] || die "Argumento extra: $1"
                                dir="$1"; shift ;;
        esac
    done
    [[ -n "$dir" ]] || die "Uso: $0 init <carpeta> [--edit] [--name <pkg>] [--non-interactive]"
    do_init "$dir" "$edit" "$name" "$nonint"
}

ARGS=()
for a in "$@"; do
    case "$a" in
        -v|--verbose) VERBOSE=1 ;;
        *)            ARGS+=("$a") ;;
    esac
done
set -- "${ARGS[@]+"${ARGS[@]}"}"

case "${1:-}" in
    -h|--help) usage; exit 0 ;;
    '')        usage; exit 1 ;;
    init)      shift; parse_init_args "$@" ;;
    -*)        die "Opción desconocida: $1" ;;
    *)         do_build "$@" ;;
esac
