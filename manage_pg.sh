#!/usr/bin/env bash
set -euo pipefail

# ====== Ajustes ======
CONTAINER="${CONTAINER:-pg17}"      # nombre del contenedor
JOBS="${JOBS:-4}"                   # paralelismo para pg_restore
BACKUPS_DIR_HOST="./backups"        # carpeta en el host
BACKUPS_DIR_CONT="/backups"         # carpeta en el contenedor

# ====== Helpers ======
die() { echo "ERROR: $*" >&2; exit 1; }
need_container() {
  docker ps --format '{{.Names}}' | grep -qx "$CONTAINER" \
    || die "El contenedor '$CONTAINER' no está corriendo. Inícialo con:  docker compose up -d"
}
ensure_dirs() {
  mkdir -p "$BACKUPS_DIR_HOST" || true
  docker exec "$CONTAINER" bash -lc "mkdir -p '$BACKUPS_DIR_CONT' || true"
}
ask() { read -rp "$1" ans; echo "$ans"; }
press_enter() { read -rp "Presiona [Enter] para continuar..." _; }

list_dbs() {
  docker exec "$CONTAINER" bash -lc \
    'PGPASSWORD="$POSTGRES_PASSWORD" psql -h 127.0.0.1 -U "$POSTGRES_USER" -d postgres -tAc "SELECT datname FROM pg_database WHERE datistemplate=false ORDER BY 1"'
}

db_exists() {
  local db="$1"
  docker exec "$CONTAINER" bash -lc \
    "PGPASSWORD=\"\$POSTGRES_PASSWORD\" psql -h 127.0.0.1 -U \"\$POSTGRES_USER\" -d postgres -tAc \"SELECT 1 FROM pg_database WHERE datname='${db}'\" | grep -q 1"
}

create_db_if_missing() {
  local db="$1"
  if db_exists "$db"; then
    echo "✔ La base '$db' ya existe." >&2
  else
    echo "ℹ Creando base '$db'..." >&2
    docker exec "$CONTAINER" bash -lc \
      "PGPASSWORD=\"\$POSTGRES_PASSWORD\" psql -h 127.0.0.1 -U \"\$POSTGRES_USER\" -d postgres -c \"CREATE DATABASE \\\"${db}\\\";\""
    echo "✔ Creada." >&2
  fi
}

choose_db_menu() {
  echo "Bases disponibles:" >&2
  mapfile -t dbs < <(list_dbs | sed '/^ *$/d')
  if ((${#dbs[@]}==0)); then
    echo "(no hay bases aún)" >&2
  else
    local i=1
    for d in "${dbs[@]}"; do
      printf "  %2d) %s\n" "$i" "$d" >&2
      ((i++))
    done
  fi
  echo "  0) Escribir nombre manualmente" >&2

  local choice
  choice=$(ask "Elige número (o 0 para escribir): ")
  if [[ "$choice" =~ ^[0-9]+$ ]] && ((choice>0)) && ((choice<=${#dbs[@]})); then
    echo "${dbs[choice-1]}"
  else
    local name
    name=$(ask "Nombre de la base: ")
    echo "$name"
  fi
}

choose_backup_file_menu() {
  local db="$1"
  docker exec "$CONTAINER" bash -lc "mkdir -p '$BACKUPS_DIR_CONT/$db'"
  mkdir -p "$BACKUPS_DIR_HOST/$db"

  echo "Backups disponibles para '$db' en $BACKUPS_DIR_HOST/$db:" >&2
  mapfile -t files < <(find "$BACKUPS_DIR_HOST/$db" -maxdepth 1 -type f -printf '%f\n' 2>/dev/null | sort)

  if ((${#files[@]}==0)); then
    die "No se encontraron archivos en $BACKUPS_DIR_HOST/$db. Copia tu .backup allí."
  fi

  if ((${#files[@]}==1)); then
    echo "  1) ${files[0]}" >&2
    echo "Auto-seleccionando: ${files[0]}" >&2
    echo "${files[0]}"
    return 0
  fi

  local i=1
  for f in "${files[@]}"; do
    printf "  %2d) %s\n" "$i" "$f" >&2
    ((i++))
  done

  local choice
  read -rp "Elige el número del backup a restaurar: " choice
  if [[ "$choice" =~ ^[0-9]+$ ]] && ((choice>0)) && ((choice<=${#files[@]})); then
    echo "${files[choice-1]}"
  else
    die "Selección inválida."
  fi
}

# ====== Acciones ======
do_backup() {
  need_container
  ensure_dirs

  echo "=== BACKUP ==="
  local db
  db=$(choose_db_menu)
  [[ -z "$db" ]] && die "No se especificó base de datos."

  docker exec "$CONTAINER" bash -lc "mkdir -p '$BACKUPS_DIR_CONT/$db'"
  mkdir -p "$BACKUPS_DIR_HOST/$db"

  local ts filename cont_path
  ts=$(date +%F_%H-%M-%S)
  filename="${db}_${ts}.backup"
  cont_path="$BACKUPS_DIR_CONT/$db/$filename"

  echo "Haciendo backup de '$db' -> $cont_path ..." >&2
  docker exec "$CONTAINER" bash -lc \
    "PGPASSWORD=\"\$POSTGRES_PASSWORD\" pg_dump -h 127.0.0.1 -U \"\$POSTGRES_USER\" -d \"${db}\" -Fc -f \"$cont_path\""

  echo "✔ Backup guardado en $BACKUPS_DIR_HOST/$db/$filename"
}

do_restore() {
  need_container
  ensure_dirs

  echo "=== RESTAURACIÓN ==="
  local db_target
  db_target=$(ask "Nombre de la base a restaurar (se creará si no existe): ")
  [[ -z "$db_target" ]] && die "No se especificó base de datos destino."
  create_db_if_missing "$db_target"

  docker exec "$CONTAINER" bash -lc "mkdir -p '$BACKUPS_DIR_CONT/$db_target'"
  mkdir -p "$BACKUPS_DIR_HOST/$db_target"

  local file
  file=$(choose_backup_file_menu "$db_target")   # <-- ahora SOLO devuelve el nombre
  local cont_file="$BACKUPS_DIR_CONT/$db_target/$file"
  [[ -f "$BACKUPS_DIR_HOST/$db_target/$file" ]] || die "No existe $BACKUPS_DIR_HOST/$db_target/$file"

  echo >&2
  echo "Se restaurará en la base '$db_target' el archivo:" >&2
  echo "  $BACKUPS_DIR_HOST/$db_target/$file" >&2
  echo >&2
  echo "Opciones: --clean --if-exists --no-owner --no-privileges -j $JOBS" >&2
  echo >&2

  docker exec "$CONTAINER" bash -lc \
    "PGPASSWORD=\"\$POSTGRES_PASSWORD\" pg_restore -h 127.0.0.1 -U \"\$POSTGRES_USER\" -d \"${db_target}\" \
      --clean --if-exists --no-owner --no-privileges -j \"$JOBS\" \"$cont_file\""

  echo "✔ Restauración completa en '$db_target'."
}

do_menu() {
  echo "========================================="
  echo "  Gestor de Backups PostgreSQL (Docker)  "
  echo "========================================="
  echo "Contenedor : $CONTAINER"
  echo "Backups    : $BACKUPS_DIR_HOST  (-> $BACKUPS_DIR_CONT)"
  echo
  echo "1) Hacer BACKUP de una base"
  echo "2) RESTAURAR una base desde backup"
  echo "0) Salir"
  local op
  op=$(ask "Elige opción: ")
  case "$op" in
    1) do_backup ;;
    2) do_restore ;;
    0) exit 0 ;;
    *) echo "Opción inválida";;
  esac
}

# ====== Main ======
while true; do
  do_menu
  echo
  press_enter
  echo
done
