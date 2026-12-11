#!/usr/bin/env bash
# ЛР 7: локальный стенд test на одной Debian 12/13 x86-64.
set -Eeuo pipefail

fail() { printf 'Ошибка: %s\n' "$*" >&2; exit 1; }


catalog_tables=(genres books branches covers book_genre book_copies book_loans)

if [[ ${1:-} == --export ]]; then
  [[ $# == 3 ]] || fail "Использование: bash install1.sh --export КАТАЛОГ_COMPOSE АРХИВ.tar.gz"
  source_dir=$(realpath -e -- "$2")
  output=$(realpath -m -- "$3")
  if (( EUID != 0 )); then
    exec sudo -- bash "$0" --export "$source_dir" "$output"
  fi
  [[ ! -e $output ]] || fail "Архив уже существует: $output"
  umask 077
  stage=$(mktemp -d)
  pending=$(mktemp -- "${output}.XXXXXXXX")
  trap 'rm -rf -- "$stage"; rm -f -- "$pending"' EXIT
  cd "$source_dir"
  compose=(docker compose)
  dump_flags=()
  for table in "${catalog_tables[@]}"; do
    dump_flags+=("--table=public.$table")
  done
  "${compose[@]}" exec -T db sh -eu -c '
    exec pg_dump -U "$POSTGRES_USER" -d "$POSTGRES_DB" -Fc --data-only --no-owner --no-acl "$@"
  ' sh "${dump_flags[@]}" > "$stage/catalog.dump"
  mkdir "$stage/covers"
  "${compose[@]}" cp app:/app/static/images/. "$stage/covers/"
  "${compose[@]}" exec -T db sh -eu -c '
    exec psql -X -v ON_ERROR_STOP=1 -At -U "$POSTGRES_USER" -d "$POSTGRES_DB" \
      -c "COPY (SELECT DISTINCT filename FROM public.covers) TO STDOUT WITH CSV"
  ' > "$stage/cover-names.csv"
  python3 - "$stage" <<'CHECK'
import csv
import sys
from pathlib import Path

stage = Path(sys.argv[1])
covers = stage / "covers"
with (stage / "cover-names.csv").open(newline="") as names:
    for (name,) in csv.reader(names):
        if "/" in name or name in {"", ".", ".."} or not (covers / name).is_file():
            raise SystemExit(f"В контейнере отсутствует файл обложки: {name!r}")
CHECK
  tar -C "$stage" -czf "$pending" catalog.dump covers
  if [[ -n ${SUDO_UID:-} ]]; then chown "$SUDO_UID:$SUDO_GID" "$pending"; fi
  ln -T -- "$pending" "$output"
  printf 'Архив каталога: %s\n' "$output"
  exit 0
fi

[[ $# == 1 && -r $1 ]] || fail "Использование: bash install1.sh ~/catalog.tar.gz"
archive=$(realpath -e -- "$1")

if (( EUID != 0 )); then
  command -v sudo >/dev/null || fail "Запустите bash install.sh от root или установите sudo."
  exec sudo -- bash "$0" "$archive"
fi
. /etc/os-release
[[ $ID == debian && ( $VERSION_ID == 12 || $VERSION_ID == 13 ) ]] ||
  fail "Для этого стенда нужна Debian 12 или 13."
[[ $(dpkg --print-architecture) == amd64 ]] || fail "Требуется архитектура amd64."
[[ -d /run/systemd/system ]] || fail "Запустите файл в загруженной виртуальной машине с systemd."
exec 9>/run/lock/lr7-install.lock
flock -n 9 || fail "Установка уже запущена в другом терминале."

export DEBIAN_FRONTEND=noninteractive
printf '\n[1/4] Установка Git, Python и Ansible\n'
apt-get update
apt-get install -y --no-install-recommends git ca-certificates python3-venv python3-apt curl
prefix=/opt/lr7-local
install -d -m 0700 "$prefix"
python3 -m venv "$prefix/venv"
"$prefix/venv/bin/python" -m pip --disable-pip-version-check install 'ansible>=12,<13'

printf '\n[2/4] Загрузка проекта v0.7.0\n'
work=$(mktemp -d "$prefix/run.XXXXXXXX")
trap 'rm -rf -- "$work"' EXIT

python3 - "$archive" "$work" <<'EXTRACT'
import sys
import tarfile
from pathlib import Path, PurePosixPath

archive, work = map(Path, sys.argv[1:])
with tarfile.open(archive, "r:gz") as source:
    names = set()
    for entry in source:
        parts = entry.name.split("/")
        if entry.name in names:
            raise SystemExit("Повторяющийся путь в архиве.")
        names.add(entry.name)
        if entry.name == "covers" and entry.isdir():
            (work / "covers").mkdir(exist_ok=True)
            continue
        if entry.isfile() and (
            entry.name == "catalog.dump" or
            (len(parts) == 2 and parts[0] == "covers" and parts[1] not in {"", ".", ".."})
        ):
            target = work.joinpath(*PurePosixPath(entry.name).parts)
            target.parent.mkdir(exist_ok=True)
            with source.extractfile(entry) as data, target.open("xb") as local:
                import shutil
                shutil.copyfileobj(data, local)
        else:
            raise SystemExit(f"Недопустимый элемент архива: {entry.name!r}")
if not (work / "catalog.dump").is_file() or not (work / "covers").is_dir():
    raise SystemExit("В архиве нужны catalog.dump и каталог covers.")
EXTRACT

cat > "$work/restore-catalog.sh" <<'RESTORE'
#!/usr/bin/env bash
set -Eeuo pipefail
work=$1
compose=(docker compose -p devops_cd)
catalog_tables=(genres books branches covers book_genre book_copies book_loans)
psql_catalog() {
  "${compose[@]}" exec -T db sh -eu -c '
    exec psql -X -v ON_ERROR_STOP=1 -U "$POSTGRES_USER" -d "$POSTGRES_DB" "$@"
  ' sh "$@"
}

digest=$(sha256sum "$work/catalog.dump")
digest=${digest%% *}
marker=$(psql_catalog -At -c "SELECT obj_description('public.books'::regclass, 'pg_class')")
if [[ $marker == "lr7-catalog:$digest" ]]; then
  [[ -d catalog-images ]] || { echo "Отсутствует каталог обложек." >&2; exit 1; }
  psql_catalog -c 'SELECT count(*) AS books FROM public.books'
  exit 0
fi

if [[ $(psql_catalog -At -c 'SELECT EXISTS (SELECT 1 FROM public.books)') != f ]]; then
  echo "Каталог уже содержит книги. Импорт остановлен, чтобы сохранить данные." >&2
  exit 1
fi

app_uid=$("${compose[@]}" run --rm --no-deps -T --entrypoint id app -u)
app_gid=$("${compose[@]}" run --rm --no-deps -T --entrypoint id app -g)
[[ $app_uid =~ ^[0-9]+$ && $app_gid =~ ^[0-9]+$ ]]
install -d -o "$app_uid" -g "$app_gid" -m 0755 catalog-images
find "$work/covers" -maxdepth 1 -type f -exec install -o "$app_uid" -g "$app_gid" -m 0644 -t catalog-images -- {} +

sql_file="$work/catalog.sql"
{
  cat <<'SQL'
LOCK TABLE public.books, public.genres, public.branches IN ACCESS EXCLUSIVE MODE;
DO $$
BEGIN
    IF EXISTS (SELECT 1 FROM public.books) OR EXISTS (SELECT 1 FROM public.branches) THEN
        RAISE EXCEPTION 'Каталог назначения не пуст';
    END IF;
END $$;
DELETE FROM public.genres;
SQL
  for table in "${catalog_tables[@]}"; do
    "${compose[@]}" exec -T db pg_restore --data-only --no-owner --no-acl \
      --schema=public --table="$table" --file=- < "$work/catalog.dump"
  done
  cat <<'SQL'
DO $$
DECLARE
    table_name text;
    sequence_name text;
    last_id bigint;
BEGIN
    IF NOT EXISTS (SELECT 1 FROM public.books) THEN
        RAISE EXCEPTION 'В архиве нет книг';
    END IF;
    FOREACH table_name IN ARRAY ARRAY['genres','books','branches','covers','book_copies','book_loans']
    LOOP
        sequence_name := pg_get_serial_sequence(format('public.%I', table_name), 'id');
        IF sequence_name IS NOT NULL THEN
            EXECUTE format('SELECT max(id) FROM public.%I', table_name) INTO last_id;
            PERFORM setval(sequence_name::regclass, coalesce(last_id, 1), last_id IS NOT NULL);
        END IF;
    END LOOP;
END $$;
SQL
  printf "COMMENT ON TABLE public.books IS 'lr7-catalog:%s';\n" "$digest"
} > "$sql_file"
psql_catalog --single-transaction --file=- < "$sql_file"
psql_catalog -c 'SELECT count(*) AS books FROM public.books'
RESTORE
git -c advice.detachedHead=false clone --quiet --depth 1 --branch v0.7.0 \
  https://github.com/KolesnikovaIrina412/DevOps.git "$work/project"
cd "$work/project/ansible"
[[ $(git rev-parse HEAD) == f64b63296452acfe1e35d1ce542c6c6438b74c2f ]] ||
  fail "Тег отличается от проверенной версии ЛР 7."

# На этой ВМ приложение доступно через localhost. Правим только временную копию.
python3 - <<'PY'
from pathlib import Path
p = Path("templates/docker-compose.test.yml.j2")
old = '"{{ app_host_port }}:{{ app_container_port }}"'
data = p.read_text()
if data.count(old) != 1:
    raise SystemExit("Не удалось определить публикацию порта в шаблоне.")
p.write_text(data.replace(old, '"127.0.0.1:{{ app_host_port }}:{{ app_container_port }}"'))
PY
if [[ -d /srv/lr7-test/catalog-images ]]; then
  python3 - <<'MOUNT'
from pathlib import Path
path = Path("templates/docker-compose.test.yml.j2")
content = path.read_text()
path.write_text(content.replace("    env_file:\n", "    volumes:\n      - ./catalog-images:/app/static/images\n    env_file:\n", 1))
MOUNT
fi
cat > "$work/local.ini" <<'INI'
[app_servers]
lr7-local ansible_host=127.0.0.1 ansible_connection=local ansible_python_interpreter=/usr/bin/python3
INI

cat > local-install.yml <<'YAML'
---
- name: Подготовить локальный каталог проекта test
  hosts: app_servers
  gather_facts: false
  tasks:
    - name: Проверить наличие четырёх параметров Vault
      ansible.builtin.assert:
        that:
          - vault_db_password | length > 0
          - vault_secret_key | length > 0
          - vault_database_url | length > 0
          - vault_auth_database_url | length > 0
      no_log: true

    - name: Создать группу приложения
      ansible.builtin.group:
        name: "{{ app_directory_group }}"
    - name: Создать локального служебного пользователя
      ansible.builtin.user:
        name: "{{ app_directory_owner }}"
        group: "{{ app_directory_group }}"
        system: true
        create_home: false
        shell: /usr/sbin/nologin
    - name: Создать каталог до формирования .env
      ansible.builtin.file:
        path: "{{ app_directory }}"
        state: directory
        owner: "{{ app_directory_owner }}"
        group: "{{ app_directory_group }}"
        mode: "0755"

- import_playbook: docker.yml
- import_playbook: app-env.yml
- import_playbook: app-permissions.yml

- name: Подготовить базы и схему до запуска веб-приложения
  hosts: app_servers
  gather_facts: false
  tasks:
    - name: Сформировать Compose для первоначального запуска PostgreSQL
      ansible.builtin.template:
        src: docker-compose.test.yml.j2
        dest: "{{ app_directory }}/docker-compose.yml"
        owner: "{{ app_directory_owner }}"
        group: "{{ app_directory_group }}"
        mode: "0600"
      diff: false
      no_log: true

    - name: Запустить PostgreSQL и дождаться готовности
      ansible.builtin.command:
        cmd: docker compose -p {{ compose_project_name }} up -d --wait --wait-timeout 120 db
        chdir: "{{ app_directory }}"

    - name: Скачать образ приложения при первом запуске
      ansible.builtin.command:
        cmd: docker compose -p {{ compose_project_name }} pull --policy missing app
        chdir: "{{ app_directory }}"

    - name: Создать базы из настроек test и вызвать init_db приложения
      ansible.builtin.command:
        cmd: docker compose -p {{ compose_project_name }} run --rm --no-deps -T app python -
        chdir: "{{ app_directory }}"
        stdin: |
          import os
          import sys
          import psycopg2
          from psycopg2 import sql
          from sqlalchemy.engine import make_url

          for key in ("DATABASE_URL", "AUTH_DATABASE_URL"):
              url = make_url(os.environ[key])
              if url.host != "db" or not url.database or url.username != "app_user":
                  sys.exit(f"Проверьте {key}: ожидается база сервиса db и пользователь app_user.")
              conn = psycopg2.connect(host=url.host, port=url.port or 5432,
                                      dbname="postgres", user=url.username,
                                      password=url.password, connect_timeout=10)
              try:
                  conn.autocommit = True
                  with conn.cursor() as cur:
                      cur.execute("SELECT 1 FROM pg_database WHERE datname = %s", (url.database,))
                      if cur.fetchone() is None:
                          cur.execute(sql.SQL("CREATE DATABASE {}").format(sql.Identifier(url.database)))
              finally:
                  conn.close()
          from app import init_db
          init_db()
      no_log: true

- name: Применить UFW для локального стенда
  hosts: app_servers
  gather_facts: false
  tasks:
    - name: Установить UFW
      ansible.builtin.apt:
        name: ufw
        state: present
    - name: Получить порты уже работающего SSH-сервера
      ansible.builtin.shell: |
        set -o pipefail
        ss -H -ltnp | awk '/"sshd"/ { n=split($4,a,":"); print a[n] }' | sort -nu
      args:
        executable: /bin/bash
      changed_when: false
      register: ssh_listeners
    - name: Сохранить доступ на порту 22 и действующих портах SSH
      community.general.ufw:
        rule: allow
        port: "{{ item }}"
        proto: tcp
      loop: "{{ (['22'] + ssh_listeners.stdout_lines) | unique }}"
    - name: Включить UFW с запретом входящих соединений по умолчанию
      community.general.ufw:
        direction: incoming
        policy: deny
        state: enabled

- name: Восстановить каталог книг
  hosts: app_servers
  gather_facts: false
  tasks:
    - name: Импортировать архив и проверить число книг
      ansible.builtin.command:
        argv: [bash, "{{ catalog_work }}/restore-catalog.sh", "{{ catalog_work }}"]
        chdir: "{{ app_directory }}"
      register: catalog_restore
    - name: Показать число книг
      ansible.builtin.debug:
        msg: "{{ catalog_restore.stdout_lines[-3:] }}"
    - name: Подключить обложки к Compose
      ansible.builtin.replace:
        path: "{{ playbook_dir }}/templates/docker-compose.test.yml.j2"
        regexp: '(?m)^(    env_file:\n      - \.env)'
        replace: |-
          \1
              volumes:
                - ./catalog-images:/app/static/images
      delegate_to: localhost
      when: "'./catalog-images:/app/static/images' not in lookup('file', playbook_dir + '/templates/docker-compose.test.yml.j2')"

- import_playbook: deploy-test.yml
YAML

printf '\n[3/4] Введите пароль Ansible Vault окружения test.\n'
"$prefix/venv/bin/ansible-playbook" -i "$work/local.ini" local-install.yml \
  -e @inventory/group_vars/all.yml -e @environments/test/main.yml \
  -e @environments/test/vault.yml --ask-vault-pass -e "catalog_work=$work" \
  -e 'app_directory=/srv/lr7-test app_directory_owner=lr7app app_directory_group=lr7app'

printf '\n[4/4] Проверка результата\n'
status=$(curl --noproxy '*' -sS --max-time 10 -o /dev/null -w '%{http_code}' \
  http://127.0.0.1:5001/health)
[[ $status == 200 ]] || fail "/health вернул HTTP $status"
printf 'Готово. HTTP 200. Приложение на этой ВМ: http://127.0.0.1:5001/\n'
