#!/bin/bash

set -euo pipefail

die()  { echo "Error: $*" >&2; exit 1; }
warn() { echo "Aviso: $*" >&2; }
ok()   { echo "OK: $*"; }
info() { echo "Info: $*"; }

usage() {
    cat <<EOF
Uso:
  $0 init <carpeta> [--edit] [--name <pkg>] [--non-interactive]
      Crea esqueleto de paquete Debian.
      --edit             Abre control y copyright con \$EDITOR
      --name <pkg>       Nombre del paquete (evita el prompt interactivo)
      --non-interactive  Falla si falta --name (útil en CI)

  $0 <carpeta> [--lintian] [--strict-name]
      Construye <carpeta>.deb.
      --lintian          Ejecuta lintian al final si está instalado
                         (señal informativa, no certificación)
      --strict-name      Aborta si <carpeta>.deb != Package_Version_Arch.deb

  $0 --help
EOF
}

require_tools() {
    local m=() t
    for t in "$@"; do command -v "$t" >/dev/null 2>&1 || m+=("$t"); done
    ((${#m[@]})) && die "Faltan herramientas: ${m[*]}"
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
    local dir_arg='' want_lintian=0 strict_name=0
    while [[ $# -gt 0 ]]; do
        case "$1" in
            --lintian)     want_lintian=1; shift ;;
            --strict-name) strict_name=1; shift ;;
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

    check_debian_metadata "$dir" || warn "Hay metadatos en DEBIAN/ con permisos incorrectos."

    local sums="$dir/DEBIAN/md5sums"
    if [[ ! -e "$sums" ]]; then
        MD5SUMS_TO_CLEAN="$sums"
    fi

    (cd "$dir" && find . -path ./DEBIAN -prune -o -type f -print0 \
        | LC_ALL=C sort -z \
        | while IFS= read -r -d '' f; do md5sum -- "${f#./}"; done) \
        > "$sums"

    local out="${dir}.deb"
    [[ -e "$out" ]] && warn "Sobrescribiendo '$out'"
    dpkg-deb --build --root-owner-group "$dir" "$out" || die "dpkg-deb falló"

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
            lintian --no-tag-display-limit "$out" || lrc=$?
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

case "${1:-}" in
    -h|--help) usage; exit 0 ;;
    '')        usage; exit 1 ;;
    init)      shift; parse_init_args "$@" ;;
    -*)        die "Opción desconocida: $1" ;;
    *)         do_build "$@" ;;
esac
