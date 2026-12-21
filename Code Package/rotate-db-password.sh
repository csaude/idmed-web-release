#!/usr/bin/env bash
# =============================================================================
# rotate-db-password.sh  —  iDMED (docker compose)
#
# Troca a senha default do Postgres (POSTGRES_PASSWORD no .env) por uma senha
# aleatória e, na MESMA transacção, actualiza a senha dos utilizadores iDMED, admin e
# Admin na tabela sec_user (os que existirem).
#
# Porque não basta editar o .env?
#   A imagem do Postgres só lê POSTGRES_PASSWORD na 1.ª inicialização do
#   directório de dados (./pgmaster-data). Com os dados já criados, mudar só o
#   .env faz o Postgres continuar com a senha antiga e o backend, o pgbackups e
#   o bucardo deixam de autenticar. Por isso o script:
#     1. altera a senha no servidor em execução (ALTER ROLE) + sec_user;
#     2. valida a nova senha;
#     3. actualiza a senha da origem guardada na configuração do Bucardo;
#     4. grava os .env de forma atómica (com backup);
#     5. recria APENAS os serviços de longa duração que usam a senha e que já
#        estavam a correr (nunca os serviços de script: initscript,
#        renamedatabasescript, initbucardoscript, ...).
#   Se algo falhar antes do passo 4, a BD é revertida e os .env ficam intactos.
#
# Uso (na pasta do docker-compose.yml):
#   ./rotate-db-password.sh --dry-run    # só valida e mostra o plano
#   ./rotate-db-password.sh
#   ./rotate-db-password.sh --no-restart
#
# Configuração por variáveis de ambiente (valores por omissão entre parênteses):
#   ENV_FILE          (.env)
#   EXTRA_ENV_FILES   (./csaude-idmed-current/.env)  outros .env a manter em
#                     sincronia; só se substituem chaves que já lá existam
#   COMPOSE_FILE      (vazio = docker-compose.yml da pasta)
#   DB_SERVICE        (db)
#   RESTART_SERVICES  (db backendserver pgbackups bucardo)
#   PW_VAR            (POSTGRES_PASSWORD)
#   EXTRA_PW_VARS     (SOURCE_DB_PASS DB_PASS)  — TARGET_DB_PASS NÃO é tocada:
#                     é a senha do servidor provincial (destino)
#   SEC_DB            (valor de POSTGRES_DB)
#   SEC_USERNAMES     (iDMED admin Admin)  separados por espaço
#   SEC_PASSWORD_HASH (hash bcrypt indicado)
#   BUCARDO_DB        (bucardo)   base de configuração do Bucardo ("" = ignorar)
#   PW_LENGTH         (32)
# =============================================================================
# Se for chamado com "sh" (dash), relança-se com bash.
if [ -z "${BASH_VERSION:-}" ]; then
  command -v bash >/dev/null 2>&1 || { echo "Este script precisa de bash." >&2; exit 1; }
  exec bash "$0" "$@"
fi
set -Eeuo pipefail

# shellcheck disable=SC2016  # o $ do hash é literal
DEFAULT_HASH='{bcrypt}$2a$12$WWmTgvgpM/wMQvjC4yvBVOkjPr8oxk2VWdU7zdVLJhgbDbu4xHOd2'

ENV_FILE="${ENV_FILE:-.env}"
EXTRA_ENV_FILES="${EXTRA_ENV_FILES-.env}"
COMPOSE_FILE="${COMPOSE_FILE:-}"
DB_SERVICE="${DB_SERVICE:-db}"
RESTART_SERVICES="${RESTART_SERVICES:-db backendserver pgbackups bucardo}"
PW_VAR="${PW_VAR:-POSTGRES_PASSWORD}"
USER_VAR="${USER_VAR:-POSTGRES_USER}"
DB_VAR="${DB_VAR:-POSTGRES_DB}"
EXTRA_PW_VARS="${EXTRA_PW_VARS-SOURCE_DB_PASS DB_PASS}"
SEC_DB="${SEC_DB:-}"
SEC_USERNAMES="${SEC_USERNAMES:-iDMED admin Admin}"
# Lista para o SQL (separada por vírgulas); os usernames não podem conter vírgulas.
SEC_USERS_CSV="$(printf '%s' "$SEC_USERNAMES" | tr -s ' ' ',')"
SEC_PASSWORD_HASH="${SEC_PASSWORD_HASH:-$DEFAULT_HASH}"
BUCARDO_DB="${BUCARDO_DB-bucardo}"
PW_LENGTH="${PW_LENGTH:-32}"

DRY_RUN=0
RESTART=1
for arg in "$@"; do
  case "$arg" in
    --dry-run)    DRY_RUN=1 ;;
    --no-restart) RESTART=0 ;;
    -h|--help)    sed -n '2,46p' "$0"; exit 0 ;;
    *) echo "Opção desconhecida: $arg" >&2; exit 2 ;;
  esac
done

# ----------------------------------------------------------------------------- utilitários
log()  { printf '[%s] %s\n' "$(date +%H:%M:%S)" "$*" >&2; }
die()  { log "ERRO: $*"; exit 1; }

COMPOSE=(docker compose --env-file "$ENV_FILE")
[[ -n "$COMPOSE_FILE" ]] && COMPOSE+=(-f "$COMPOSE_FILE")

# Lê KEY de um ficheiro .env sem fazer "source".
env_get() {
  local key="$1" file="${2:-$ENV_FILE}"
  awk -v k="$key" -v q="'" '
    {
      line = $0
      sub(/^[[:space:]]*(export[[:space:]]+)?/, "", line)
      if (index(line, k "=") == 1) {
        v = substr(line, length(k) + 2)
        sub(/\r$/, "", v)
        if ((v ~ /^".*"$/) || (substr(v,1,1) == q && substr(v,length(v),1) == q))
          v = substr(v, 2, length(v) - 2)
        print v; found = 1; exit
      }
    }
    END { exit !found }' "$file"
}

# Gera em $3 uma cópia de $1 com as chaves $2 a valer NEW_PW.
# $4 = 1 acrescenta chaves em falta; 0 só substitui as existentes.
env_render() {
  local src="$1" keys="$2" out="$3" append="$4"
  NEW_VALUE="$NEW_PW" awk -v keys="$keys" -v append="$append" '
    BEGIN { n = split(keys, ks, " "); for (i = 1; i <= n; i++) want[ks[i]] = 1 }
    {
      line = $0
      sub(/^[[:space:]]*(export[[:space:]]+)?/, "", line)
      eq = index(line, "=")
      if (eq > 0) {
        key = substr(line, 1, eq - 1)
        if (key in want) { print key "=" ENVIRON["NEW_VALUE"]; done[key] = 1; next }
      }
      print
    }
    END { if (append == 1) for (k in want) if (!(k in done)) print k "=" ENVIRON["NEW_VALUE"] }
  ' "$src" > "$out"
}

# Só letras e dígitos: "$" seria interpolado pelo docker compose e outros
# símbolos partem o DB_URL/JDBC e os comandos psql dos scripts.
gen_password() {
  local pw=""
  while (( ${#pw} < PW_LENGTH )); do
    pw+=$(LC_ALL=C tr -dc 'A-Za-z0-9' </dev/urandom | head -c "$PW_LENGTH" || true)
  done
  printf '%s' "${pw:0:PW_LENGTH}"
}

# psql dentro do contentor da BD; a senha vai por variável de ambiente.
psql_in() {
  local pw="$1"; shift
  "${COMPOSE[@]}" exec -T -e PGPASSWORD="$pw" "$DB_SERVICE" \
    psql -X -q -v ON_ERROR_STOP=1 -U "$DB_USER" "$@"
}

wait_db_ready() {
  for _ in $(seq 1 90); do
    if "${COMPOSE[@]}" exec -T "$DB_SERVICE" pg_isready -q -U "$DB_USER" >/dev/null 2>&1; then
      return 0
    fi
    sleep 1
  done
  return 1
}

same_file() { [[ "$(realpath "$1")" == "$(realpath "$2")" ]]; }

# ----------------------------------------------------------------------------- pré-condições
command -v docker >/dev/null || die "docker não encontrado"
docker compose version >/dev/null 2>&1 || die "plugin 'docker compose' não disponível"
[[ -f "$ENV_FILE" ]] || die "ficheiro $ENV_FILE não encontrado (corra o script na pasta do compose ou defina ENV_FILE)"
[[ -w "$ENV_FILE" ]] || die "sem permissão de escrita em $ENV_FILE"

if command -v flock >/dev/null; then
  exec 9>"${ENV_FILE}.lock"
  flock -n 9 || die "outra rotação já está em curso"
fi

OLD_PW="$(env_get "$PW_VAR" || true)"
DB_USER="$(env_get "$USER_VAR" || echo postgres)"
DB_NAME="$(env_get "$DB_VAR" || echo "$DB_USER")"
SOURCE_USER="$(env_get SOURCE_DB_USER || echo "$DB_USER")"
SEC_DB="${SEC_DB:-$DB_NAME}"
DB_HOST="$(env_get POSTGRES_HOST || echo "$DB_SERVICE")"
# Só ligações do Bucardo à BD local (host "db"), nunca ao servidor de destino,
# mesmo que este use o mesmo utilizador/senha.
BUCARDO_FILTER="dbuser = :'u' AND dbpass = :'p' AND coalesce(dbhost, '') IN (:'h', '', 'localhost', '127.0.0.1')"
[[ -n "$OLD_PW" ]] || die "$PW_VAR não está definido em $ENV_FILE"

# .env extra (ex.: o montado no contentor do bucardo). Ignora os que não
# existem ou que são o próprio ENV_FILE.
OTHER_ENVS=()
for f in $EXTRA_ENV_FILES; do
  [[ -f "$f" ]] || { log "Aviso: $f não existe, ignorado."; continue; }
  same_file "$f" "$ENV_FILE" && continue
  [[ -w "$f" ]] || die "sem permissão de escrita em $f"
  OTHER_ENVS+=("$f")
done

RUNNING_SERVICES=" $("${COMPOSE[@]}" ps --status running --services 2>/dev/null | tr '\n' ' ') "
[[ "$RUNNING_SERVICES" == *" $DB_SERVICE "* ]] \
  || die "o serviço '$DB_SERVICE' não está em execução (docker compose up -d $DB_SERVICE)"

wait_db_ready || die "Postgres não responde a pg_isready"

if ! psql_in "$OLD_PW" -h 127.0.0.1 -d "$DB_NAME" -c 'SELECT 1' >/dev/null 2>&1; then
  log "AVISO: a senha actual do .env não autentica por TCP. Continua-se pelo socket local do contentor."
fi

FOUND_USERS="$(psql_in "$OLD_PW" -d "$SEC_DB" -At -v u="$SEC_USERS_CSV" \
  <<<"SELECT string_agg(username, ' ' ORDER BY username) FROM sec_user WHERE username = ANY (string_to_array(:'u', ','));")" \
  || die "não foi possível consultar sec_user na base '$SEC_DB'"
[[ -n "$FOUND_USERS" ]] || die "nenhum dos usernames ($SEC_USERNAMES) existe em sec_user"
MISSING_USERS=""
for u in $SEC_USERNAMES; do
  [[ " $FOUND_USERS " == *" $u "* ]] || MISSING_USERS+="$u "
done

# A configuração do Bucardo vive na base "bucardo" deste mesmo Postgres
# (ver initbucardoscript). Conta as ligações que usam a senha antiga.
BUCARDO_ROWS=""
if [[ -n "$BUCARDO_DB" ]]; then
  BUCARDO_ROWS="$(psql_in "$OLD_PW" -d "$BUCARDO_DB" -At -v u="$SOURCE_USER" -v p="$OLD_PW" -v h="$DB_HOST" \
    <<<"SELECT count(*) FROM bucardo.db WHERE $BUCARDO_FILTER;" 2>/dev/null || true)"
fi

PW_KEYS="$PW_VAR${EXTRA_PW_VARS:+ $EXTRA_PW_VARS}"
TO_RESTART=()
for s in $RESTART_SERVICES; do
  [[ "$RUNNING_SERVICES" == *" $s "* ]] && TO_RESTART+=("$s")
done

log "Serviço BD ........ $DB_SERVICE (utilizador $DB_USER)"
log "sec_user .......... base $SEC_DB, a actualizar: $FOUND_USERS"
[[ -n "$MISSING_USERS" ]] && log "sec_user .......... não existem (ignorados): $MISSING_USERS"
log "Variáveis .env .... $PW_KEYS"
log "Ficheiros .env .... $ENV_FILE ${OTHER_ENVS[*]:-}"
if [[ -n "$BUCARDO_ROWS" ]]; then
  log "Bucardo ........... $BUCARDO_ROWS ligação(ões) de origem com a senha antiga"
else
  log "Bucardo ........... base de configuração \"${BUCARDO_DB}\" não encontrada (ignorado)"
fi
log "A recriar ......... ${TO_RESTART[*]:-(nenhum)}"

if (( DRY_RUN )); then
  log "Dry-run: nada foi alterado."
  exit 0
fi

# ----------------------------------------------------------------------------- execução
NEW_PW="$(gen_password)"
TS="$(date +%Y%m%d-%H%M%S)"
DB_CHANGED=0
TMP_FILES=()

cleanup() { (( ${#TMP_FILES[@]} )) && rm -f "${TMP_FILES[@]}"; return 0; }
on_error() {
  local rc=$?
  if (( DB_CHANGED )); then
    log "A senha já foi alterada na BD mas os .env não foram todos gravados."
    log "Ficheiros preparados (copie-os por cima dos originais): ${TMP_FILES[*]}"
    trap - EXIT
  fi
  exit "$rc"
}
trap cleanup EXIT
trap on_error ERR

# 1) Backups e novos .env preparados antes de tocar na BD.
prepare_env() {
  local f="$1" append="$2" tmp
  cp -p "$f" "${f}.bak-${TS}"; chmod 600 "${f}.bak-${TS}"
  tmp="$(mktemp "${f}.new.XXXXXX")"
  TMP_FILES+=("$tmp")
  env_render "$f" "$PW_KEYS" "$tmp" "$append"
  chmod 600 "$tmp"
  log "Backup: ${f}.bak-${TS}"
}
prepare_env "$ENV_FILE" 1
for f in "${OTHER_ENVS[@]}"; do prepare_env "$f" 0; done

# 2) Senha do role + sec_user numa única transacção.
psql_in "$OLD_PW" -d "$SEC_DB" \
  -v role="$DB_USER" -v newpw="$NEW_PW" \
  -v secusers="$SEC_USERS_CSV" -v hash="$SEC_PASSWORD_HASH" <<'SQL'
BEGIN;
SELECT set_config('rot.role', :'role',    true),
       set_config('rot.pw',   :'newpw',   true),
       set_config('rot.users', :'secusers', true),
       set_config('rot.hash', :'hash',    true) \g /dev/null
DO $$
DECLARE n integer;
BEGIN
  EXECUTE format('ALTER ROLE %I WITH PASSWORD %L',
                 current_setting('rot.role'), current_setting('rot.pw'));

  UPDATE sec_user
     SET password = current_setting('rot.hash')
   WHERE username = ANY (string_to_array(current_setting('rot.users'), ','));
  GET DIAGNOSTICS n = ROW_COUNT;
  IF n = 0 THEN
    RAISE EXCEPTION 'sec_user: nenhum registo actualizado para %',
                    current_setting('rot.users');
  END IF;
END $$;
COMMIT;
SQL
DB_CHANGED=1
log "Senha do role '$DB_USER' alterada e sec_user actualizada ($FOUND_USERS)."

# 3) Validar por TCP; se falhar, repor a senha antiga.
if ! psql_in "$NEW_PW" -h 127.0.0.1 -d "$DB_NAME" -c 'SELECT 1' >/dev/null; then
  log "Nova senha não autentica. A repor a senha antiga..."
  psql_in "$NEW_PW" -d "$DB_NAME" -v role="$DB_USER" -v pw="$OLD_PW" \
    <<<"SELECT set_config('rot.role', :'role', false), set_config('rot.pw', :'pw', false) \g /dev/null
DO \$\$ BEGIN EXECUTE format('ALTER ROLE %I WITH PASSWORD %L', current_setting('rot.role'), current_setting('rot.pw')); END \$\$;"
  DB_CHANGED=0
  die "rotação revertida; os .env não foram alterados."
fi

# 4) Bucardo: a senha da base de origem fica guardada em bucardo.db.dbpass.
#    Só se tocam as linhas do utilizador de origem, com a senha antiga e cujo
#    host é a BD local; a ligação ao destino (TARGET_DB_*) nunca é alterada.
if [[ -n "$BUCARDO_ROWS" && "$BUCARDO_ROWS" != "0" ]]; then
  if N="$(psql_in "$NEW_PW" -d "$BUCARDO_DB" -At -v u="$SOURCE_USER" -v p="$OLD_PW" -v h="$DB_HOST" -v new="$NEW_PW" \
        <<<"WITH x AS (UPDATE bucardo.db SET dbpass = :'new' WHERE $BUCARDO_FILTER RETURNING 1) SELECT count(*) FROM x;")"; then
    log "Bucardo: $N ligação(ões) de origem actualizada(s)."
  else
    log "AVISO: não foi possível actualizar bucardo.db. Depois corra:"
    log "  docker compose exec bucardo bucardo update db <nome> dbpass=<nova senha> && docker compose exec bucardo bucardo restart"
  fi
fi

# 5) Gravar os .env (mv atómico na mesma pasta).
mv -f "${TMP_FILES[0]}" "$ENV_FILE"
i=1
for f in "${OTHER_ENVS[@]}"; do mv -f "${TMP_FILES[$i]}" "$f"; i=$((i + 1)); done
TMP_FILES=()
DB_CHANGED=0
log ".env actualizado(s)."

# 6) Recriar só os serviços que usam a senha e já estavam a correr.
#    --no-deps garante que nenhum serviço de script é arrancado.
#    Recriar o "db" é seguro: os dados estão em ./pgmaster-data e, como já
#    foram inicializados, POSTGRES_PASSWORD é ignorado no arranque.
if (( RESTART )) && (( ${#TO_RESTART[@]} )); then
  if [[ " ${TO_RESTART[*]} " == *" $DB_SERVICE "* ]]; then
    log "A recriar $DB_SERVICE..."
    "${COMPOSE[@]}" up -d --no-deps "$DB_SERVICE"
  fi
  wait_db_ready || die "Postgres não ficou pronto após o restart"
  psql_in "$NEW_PW" -h 127.0.0.1 -d "$DB_NAME" -c 'SELECT 1' >/dev/null \
    || die "Postgres arrancou mas a nova senha não autentica"
  log "Postgres pronto e a autenticar com a nova senha."

  OTHERS=()
  for s in "${TO_RESTART[@]}"; do [[ "$s" != "$DB_SERVICE" ]] && OTHERS+=("$s"); done
  if (( ${#OTHERS[@]} )); then
    log "A recriar ${OTHERS[*]}..."
    "${COMPOSE[@]}" up -d --no-deps "${OTHERS[@]}"
  fi
elif (( ! RESTART )); then
  log "Sem restart. Depois corra: docker compose up -d --no-deps ${TO_RESTART[*]}"
fi

log "Concluído. A senha nova está apenas nos .env (permissões 600)."
