# Эксплуатация стенда Ansible

Ansible запускается на db-server (10.0.0.20) и управляет app-server
(10.0.0.10) по SSH. Оба окружения приложения, dev и test, работают на
app-server. У каждого окружения свой проект Docker Compose и свой том PostgreSQL.

## Порты и назначение

| Подключение | Порт TCP | Назначение |
|---|---:|---|
| Windows через VPN → app-server | 2222 → 22 | Вход администратора по SSH |
| Windows через VPN → db-server | 2223 → 22 | Вход на контроллер Ansible и передача файлов по SCP |
| db-server → app-server | 22 | Выполнение плейбуков по SSH |
| Клиент → приложение dev | 5000 → 5000 | Доступ к приложению dev |
| Клиент → приложение test | 5001 → 5000 | Доступ к приложению test |
| Приложение → PostgreSQL своего окружения | 5432 | Соединение внутри сети Compose, без публикации порта БД на хосте |

На app-server включён UFW. Политики по умолчанию запрещают входящий
и маршрутизируемый трафик и разрешают исходящий. В UFW явно разрешены
22/tcp и 5000/tcp. Порты контейнеров публикует Docker; доступ к test
на порту 5001 проверяется с db-server. Ограничение этих опубликованных
портов по IP клиента на стенде не настроено.

## Учётные записи, права и секреты

- Контроллер подключается к app-server под учётной записью sysadmin по SSH-ключу.
  Для установки пакетов, настройки служб, файрвола и прав файлов плейбуки
  используют become. Пароль sudo вводится при запуске.
- Каталог dev — /home/appuser/DevOps, владелец appuser:appuser.
  Каталог test — /home/appuser/DevOps_CD, владелец sysadmin:sysadmin.
  Права каталогов — 0755.
- Для файлов .env и рабочих docker-compose.yml установлены права 0600:
  читать и изменять их может владелец. Это важно, поскольку после
  формирования конфигурации в рабочих файлах присутствуют секреты.
- Секреты dev и test хранятся в отдельных зашифрованных файлах
  environments/dev/vault.yml и environments/test/vault.yml.
  Пароль Vault вводится при запуске плейбука.

## Повторный запуск и проверка

Команды выполняются на db-server из каталога ~/ansible. Для dev используется
локальный образ library-app:1.0, который уже должен быть доступен на app-server.

```bash
cd ~/ansible

ansible-playbook -i inventory/hosts.yml deploy-dev.yml \
  -e @environments/dev/main.yml -e @environments/dev/deploy.json \
  -e @environments/dev/vault.yml --ask-vault-pass --ask-become-pass

ansible-playbook -i inventory/hosts.yml deploy-test.yml \
  -e @environments/test/main.yml -e @environments/test/vault.yml \
  --ask-vault-pass --ask-become-pass
```

Каждый плейбук проверяет окружение, устанавливает Compose-файл из шаблона,
запускает сервисы и проверяет доступность приложения с контроллера.
При повторном запуске на настроенном стенде ожидается changed=0,
unreachable=0 и failed=0.

Для установки пакетов, настройки файлов и управления службами используются
модули Ansible. В bootstrap.yml модуль raw нужен на начальном этапе:
он позволяет проверить наличие Python 3 и установить его до запуска модулей,
которым требуется Python.
