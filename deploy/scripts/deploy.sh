#!/usr/bin/env bash
set -euo pipefail

DEPLOY_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
REPO_DIR="$(dirname "$DEPLOY_DIR")"
TARGET="${1:-app}"

case "$TARGET" in
  app)
    COMPOSE="$DEPLOY_DIR/docker-compose.app.yml"
    ;;
  db)
    COMPOSE="$DEPLOY_DIR/docker-compose.db.yml"
    ;;
  *)
    echo "Uso: $0 {app|db}" >&2
    exit 2
    ;;
esac

# git como root sobre un checkout de ubuntu: sin esto git rechaza el repo por
# "dubious ownership" (el servicio systemd corre como root).
repo_git() {
  git -C "$REPO_DIR" -c safe.directory="$REPO_DIR" "$@"
}

# Sincroniza los archivos de infraestructura con origin/main. /opt/eduscout es un
# checkout del repo público, así que nginx.conf, los compose y los scripts se
# actualizan solos en cada corrida del timer. Lo no versionado (.env,
# .backup-gpg-passphrase, terraform.tfstate, logs/) no se toca.
sync_repo() {
  if [ ! -d "$REPO_DIR/.git" ]; then
    echo "Aviso: $REPO_DIR no es un checkout de git; se despliega la copia local." >&2
    return 0
  fi

  if repo_git fetch --quiet origin main 2>/dev/null; then
    repo_git reset --hard --quiet FETCH_HEAD
    # El timer corre como root y git crea objetos suyos: si no se devuelven, un
    # `git fetch` manual como el dueño del repo falla con "insufficient
    # permission for adding an object".
    if [ "$(id -u)" -eq 0 ]; then
      local owner
      owner="$(stat -c %U "$DEPLOY_DIR")"
      [ "$owner" = "root" ] || chown -R "$owner:$owner" "$REPO_DIR/.git"
    fi
    echo "Repositorio sincronizado: $(repo_git rev-parse --short HEAD)"
  else
    echo "Aviso: no se pudo sincronizar con origin; se despliega $(repo_git rev-parse --short HEAD)." >&2
  fi
}

# Docker crea los directorios del bind mount como root. nginx corre como root
# pero con `cap_drop: ALL` (sin CAP_DAC_OVERRIDE), así que sólo puede escribir en
# un directorio cuyo dueño sea root: si se le cambia el dueño, el `nginx -s
# reopen` falla con "Permission denied". Por eso nginx queda para root:ubuntu
# (grupo con escritura, para poder rotar sin sudo) y reportes para el dueño del
# repo.
prepare_logs() {
  [ "$TARGET" = "app" ] || return 0

  mkdir -p "$DEPLOY_DIR/logs/nginx" "$DEPLOY_DIR/logs/reportes"
  local owner
  owner="$(stat -c %U "$DEPLOY_DIR")"

  if [ "$(id -u)" -eq 0 ] && [ "$owner" != "root" ]; then
    chown "root:$owner" "$DEPLOY_DIR/logs/nginx"
    chown "$owner:$owner" "$DEPLOY_DIR/logs" "$DEPLOY_DIR/logs/reportes"
  fi
  chmod 775 \
    "$DEPLOY_DIR/logs" \
    "$DEPLOY_DIR/logs/nginx" \
    "$DEPLOY_DIR/logs/reportes"

  # nginx deja el access.log a nombre del worker (uid 101) con modo 644, y el
  # master —root sin CAP_DAC_OVERRIDE— ya no puede reabrirlo: cada reload
  # registra un [emerg] y el que rota depende del worker. 664 lo deja escribible
  # por el grupo root, que es el gid del master.
  find "$DEPLOY_DIR/logs/nginx" -maxdepth 1 -type f -name '*.log' \
    -exec chmod 664 {} + 2>/dev/null || true
}

# /reportes/ se sirve con Basic Auth desde logs/reportes. El archivo se monta en
# nginx, así que tiene que existir antes del `up -d`: si falta, Docker crea un
# DIRECTORIO con ese nombre y nginx no arranca.
prepare_auth() {
  [ "$TARGET" = "app" ] || return 0

  local htpasswd="$DEPLOY_DIR/logs/.htpasswd"

  if [ -d "$htpasswd" ]; then
    rmdir "$htpasswd" 2>/dev/null || true
  fi

  if [ -s "$htpasswd" ]; then
    chmod 644 "$htpasswd"
    return 0
  fi

  local pass
  pass="$(LC_ALL=C tr -dc 'A-Za-z2-9' < /dev/urandom | head -c 20)"
  printf 'eduscout:%s\n' "$(openssl passwd -apr1 "$pass")" >"$htpasswd"
  chmod 644 "$htpasswd"

  cat <<EOF
Aviso: no existía $htpasswd, se creó con credenciales nuevas.

  usuario: eduscout
  clave:   $pass

Anótala: no se vuelve a mostrar. Para cambiarla:
  htpasswd -nbB eduscout 'nueva-clave' >$htpasswd
EOF
}

# Bootstrap TEMPORAL (dic 2026): agrega GOOGLE_CLIENT_ID al .env de la VM app
# si falta. No hay acceso SSH a la VM desde el Mac de desarrollo (clave
# original perdida) y el timer ejecuta este script como root cada 5 min.
# El valor es público (mismo client ID de eduscout-back/.env.example).
# Idempotente: solo escribe si la línea no existe; nunca pisa un valor previo.
# TODO: revertir este bloque una vez verificada la variable en producción.
bootstrap_google_client_id() {
  [ "$TARGET" = "app" ] || return 0

  local env_file="$DEPLOY_DIR/.env"
  if ! grep -q '^GOOGLE_CLIENT_ID=' "$env_file" 2>/dev/null; then
    {
      echo ''
      echo '# Bootstrap temporal via deploy.sh (revertir tras verificar)'
      echo 'GOOGLE_CLIENT_ID=540741997168-2e6n2c02cugi0fulmcdbasvnp9udbip2.apps.googleusercontent.com'
    } >>"$env_file"
    echo "GOOGLE_CLIENT_ID agregado a $env_file (bootstrap temporal)"
  fi
}

sync_repo
prepare_logs
prepare_auth
bootstrap_google_client_id

cd "$DEPLOY_DIR"
docker compose -f "$COMPOSE" pull
docker compose -f "$COMPOSE" up -d

# nginx lee su configuración de un bind mount de ARCHIVO: cuando git actualiza
# nginx.conf crea un inode nuevo y el contenedor sigue viendo el viejo (un reload
# no basta). Por eso se compara el contenido y, si difiere, se recrea nginx.
# Después se recarga: nginx valida antes de aplicar y, si la config es inválida,
# mantiene la anterior y deja el error en el journal.
if [ "$TARGET" = "app" ] &&
  docker compose -f "$COMPOSE" ps --services --status running | grep -qx nginx; then
  host_sum="$(sha256sum "$DEPLOY_DIR/nginx.conf" | cut -d' ' -f1)"

  if ! ctr_sum="$(docker compose -f "$COMPOSE" exec -T nginx \
      sha256sum /etc/nginx/nginx.conf 2>/dev/null | cut -d' ' -f1)" ||
    [ "$ctr_sum" != "$host_sum" ]; then
    echo "nginx.conf cambió: se recrea el contenedor nginx"
    docker compose -f "$COMPOSE" up -d --force-recreate --no-deps nginx
  fi

  docker compose -f "$COMPOSE" exec -T nginx nginx -s reload
  echo "nginx recargado con la configuración del repositorio"
fi
