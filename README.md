# Zimbra → Zimbra IMAP migration / Миграция Zimbra → Zimbra через imapsync

**EN:** A wrapper around `imapsync` for migrating a list of mailboxes from a source Zimbra server to a destination Zimbra server. For every account it saves the password hashes, sets one temporary common password, runs imapsync over TLS, then restores the original hashes on **both** servers.

**RU:** Обёртка над `imapsync` для переноса списка ящиков с исходной Zimbra на целевую Zimbra. Для каждого аккаунта сохраняются хеши паролей, ставится временный общий пароль, выполняется синхронизация по TLS, затем исходные хеши восстанавливаются **на обоих** серверах.

---

## ⚠️ Security / Безопасность

- **EN:** Run as `root` on the **destination** Zimbra server. Passwordless SSH key auth to the source server (`root@SRC_HOST`) must already work.
- **RU:** Запускать от `root` на **целевой** сервере Zimbra. Должен работать вход по SSH-ключу на исходный сервер (`root@SRC_HOST`) без пароля.
- **EN:** `imapsync_zimbra.conf` and `users.txt` are deliberately excluded from git. Copy the `.example` templates, set real values, and `chmod 600` both files. Never commit real passwords, hashes or account lists.
- **RU:** `imapsync_zimbra.conf` и `users.txt` намеренно исключены из git. Скопируйте `.example`-шаблоны, заполните реальные значения и поставьте `chmod 600`. Никогда не коммитьте реальные пароли, хеши и списки аккаунтов.
- **EN:** `MASTER_PASSWORD` is a temporary password used only during the sync. The original hashes are restored automatically, including on Ctrl-C / SIGTERM. Verify afterwards that users can still log in.
- **RU:** `MASTER_PASSWORD` — временный пароль только на время синхронизации. Исходные хеши восстанавливаются автоматически, в том числе при Ctrl-C / SIGTERM. После миграции проверьте, что пользователи могут входить.

## Files / Файлы

| File / Файл | EN | RU |
|---|---|---|
| `migrate_zimbra.sh` | Main driver (check / snapshot / setmaster / restore / run) | Основной скрипт (проверки / снимок / пароли / восстановление / запуск) |
| `imapsync_zimbra.conf.example` | Config template — copy to `/root/imapsync_zimbra.conf` | Шаблон конфига — скопировать в `/root/imapsync_zimbra.conf` |
| `users.txt.example` | Account list template — copy to `/root/users.txt` | Шаблон списка аккаунтов — скопировать в `/root/users.txt` |
| `.gitignore` | Keeps secrets and logs out of git | Исключает секреты и логи из git |

## 1. Install imapsync / Установка imapsync

**EN:** imapsync is a Perl script, so there is nothing to compile. "Building" it means installing its Perl dependencies and placing the script at the path expected by this wrapper (`/root/imapsync/imapsync`). Tested against the upstream INSTALL notes for Ubuntu/Debian.

**RU:** imapsync — Perl-скрипт, компилировать нечего. «Сборка» = установка Perl-зависимостей и размещение скрипта по пути, который ожидает обёртка (`/root/imapsync/imapsync`). Инструкции сверены с официальным INSTALL для Ubuntu/Debian.

```bash
sudo apt-get update
sudo apt-get install -y \
  libauthen-ntlm-perl libclass-load-perl libcrypt-openssl-rsa-perl \
  libcrypt-ssleay-perl libdata-uniqid-perl libdigest-hmac-perl \
  libdist-checkconflicts-perl libencode-imaputf7-perl libfile-copy-recursive-perl \
  libfile-tail-perl libio-compress-perl libio-socket-inet6-perl libio-socket-ssl-perl \
  libio-tee-perl libjson-webtoken-perl libmail-imapclient-perl libmodule-scandeps-perl \
  libnet-dbus-perl libnet-dns-perl libnet-ssleay-perl libpar-packer-perl \
  libproc-processtable-perl libreadonly-perl libregexp-common-perl libsys-meminfo-perl \
  libterm-readkey-perl libtest-fatal-perl libtest-mock-guard-perl libtest-mockobject-perl \
  libtest-pod-perl libtest-requires-perl libtest-simple-perl libunicode-string-perl \
  liburi-perl libtest-nowarnings-perl libtest-deep-perl libtest-warn-perl \
  make time cpanminus
```

Get the script — option A, single file (enough for this wrapper) / Вариант А — один файл:

```bash
mkdir -p /root/imapsync
wget -N -O /root/imapsync/imapsync \
  https://raw.githubusercontent.com/imapsync/imapsync/master/imapsync
chmod +x /root/imapsync/imapsync
/root/imapsync/imapsync --version
```

Option B, full source tree / Вариант Б — полный исходный каталог:

```bash
git clone https://github.com/imapsync/imapsync.git /root/imapsync
chmod +x /root/imapsync/imapsync
/root/imapsync/imapsync --version
```

Check dependencies / Проверка зависимостей:

```bash
sh /root/imapsync/INSTALL.d/prerequisites_imapsync
# if modules are missing / если модули отсутствуют:
sudo cpanm Mail::IMAPClient Authen::NTLM Data::Uniqid \
  File::Copy::Recursive IO::Tee Unicode::String Encode::IMAPUTF7
/root/imapsync/imapsync --testslive   # optional, requires internet / опционально, нужен интернет
```

Optional system-wide install / Необязательная системная установка:

```bash
sudo cp /root/imapsync/imapsync /usr/bin/
# then: export IMAPSYNC=/usr/bin/imapsync
```

## 2. SSH access / Доступ по SSH

```bash
ssh-copy-id root@<SRC_HOST>          # from the destination server / с целевого сервера
ssh root@<SRC_HOST> "sudo -u zimbra /opt/zimbra/bin/zmprov -l gaa | head"
```

## 3. Config and users / Конфиг и список пользователей

```bash
cp imapsync_zimbra.conf.example /root/imapsync_zimbra.conf
chmod 600 /root/imapsync_zimbra.conf
nano /root/imapsync_zimbra.conf      # set SRC/DST hosts, domains, MASTER_PASSWORD

cp users.txt.example /root/users.txt
chmod 600 /root/users.txt
```

`users.txt` accepts one account per line — full address or just the local part; `#` comments and blank lines are ignored. The script strips the domain itself.
В `users.txt` одна учётная запись на строку — полный адрес или только локальная часть; комментарии `#` и пустые строки игнорируются. Домен скрипт отрезает сам.

## 4. Run / Запуск

```bash
./migrate_zimbra.sh --check                       # prerequisites / проверки
./migrate_zimbra.sh --snapshot                    # save original hashes / сохранить хеши
./migrate_zimbra.sh --run --dry --jobs=1          # dry run, one user / проверка без записи
./migrate_zimbra.sh --run --jobs=4                # real migration, 4 jobs / реальная миграция
./migrate_zimbra.sh --run --onlyuser=ivan --force # single account, overwrite snapshots
./migrate_zimbra.sh --restore                     # restore hashes if needed / вернуть хеши
```

Environment overrides / Переопределение через окружение: `IMAPSYNC`, `CONF`, `USERS_FILE`, `LOGDIR`, `HASHES_ROOT`.
Example / Пример: `USERS_FILE=/root/users-agv.txt ./migrate_zimbra.sh --check`.

Paths by default / Пути по умолчанию:

- Logs / Логи: `/root/migrate_logs/<user>.log`
- Saved hashes / Сохранённые хеши: `/root/creds/hashes/{src,dst}/<user>.hash` (mode `600`, directory `700`)

## 5. Verify / Проверка

**EN:** A good sync ends with `Exiting with return value 0`, `The sync looks good, all N identified messages in host1 are on host2`, `There is no unidentified message on host1`, `Detected 0 errors`. Also confirm original password hashes were restored and users can log in.

**RU:** Успешная синхронизация заканчивается строками `Exiting with return value 0`, `The sync looks good, all N identified messages in host1 are on host2`, `There is no unidentified message on host1`, `Detected 0 errors`. Дополнительно проверьте, что исходные хеши паролей восстановлены и пользователи входят в почту.

```bash
sudo -u zimbra /opt/zimbra/bin/zmprov -l ga user@example.com userPassword
grep -E 'sync looks good|Detected|return value' /root/migrate_logs/user.log | tail -10
```

## License / Лицензия

This repository contains only the wrapper. imapsync itself is distributed under the NOLIMIT Public License (NLPL) — see the LICENSE file in the imapsync distribution.
В этом репозитории находится только обёртка. Сам imapsync распространяется по лицензии NOLIMIT Public License (NLPL) — см. LICENSE в его дистрибутиве.
