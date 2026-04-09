# Docker Mail Server: Postfix + OpenDKIM + Mailutils

Этот проект поднимает в одном контейнере:

- `postfix` для локальной отправки писем наружу напрямую на MX получателя
- `opendkim` для DKIM-подписи
- `mailutils` c wrapper `mail`, который автоматически делает:
  - `-r tanya@xync.net` -> `From: Tanya <tanya@xync.net>`
  - `-r sales@xync.net` -> `From: Sales <sales@xync.net>`

Сценарий соответствует уже отлаженной на сервере схеме:

- SPF, DKIM, DMARC проходят
- DKIM ставится для любого `*@DOMAIN`
- `postfix` работает через chroot
- `opendkim` слушает сокет внутри `/var/spool/postfix/run/opendkim`
- отправка делается простой командой `mail`

## Что это делает и чего не делает

Этот контейнер предназначен для исходящей почты с сервера:

- отправка через `docker exec ... mail ...`
- подпись DKIM
- прямой SMTP delivery на домены получателей

Это не готовый полноценный почтовый ящик для входящей почты. Для базовой исходящей отправки наружу публиковать порты контейнера не нужно.

## Требования к серверу

До запуска контейнера убедитесь, что:

1. У сервера есть статический публичный IPv4.
2. Провайдер не блокирует исходящий TCP/25.
3. PTR (reverse DNS) IP сервера указывает на `mail.xync.net`.
4. `A` запись `mail.xync.net` указывает на IP сервера.
5. SPF/DMARC/DKIM будут настроены на тот же домен, с которого вы шлёте письма.

Для рабочего примера ниже:

- домен: `xync.net`
- SMTP hostname: `mail.xync.net`
- IP сервера: `204.168.178.183`

## Файлы проекта

- [Dockerfile](/root/mailserver-docker/Dockerfile)
- [entrypoint.sh](/root/mailserver-docker/entrypoint.sh)

## Сборка

```bash
cd /root/mailserver-docker
docker build -t xync-mail:latest .
```

## Первый запуск

Создайте каталог для постоянных данных:

```bash
mkdir -p /root/mailserver-docker/data
```

Запустите контейнер:

```bash
docker run -d \
  --name xync-mail \
  --hostname mail.xync.net \
  --restart unless-stopped \
  -e MAIL_DOMAIN=xync.net \
  -e MAIL_HOSTNAME=mail.xync.net \
  -e MAIL_PUBLIC_IP=204.168.178.183 \
  -v /root/mailserver-docker/data:/data \
  xync-mail:latest
```

Что произойдёт при первом старте:

1. Сгенерируется DKIM-ключ, если его ещё нет.
2. В `/data/opendkim/keys/xync.net/` появятся:
   - `default.private`
   - `default.txt`
3. Поднимутся `rsyslog`, `opendkim` и `postfix`.

## Настройка DNS

### 1. A-запись

```dns
mail.xync.net.  A  204.168.178.183
```

### 2. PTR

Настраивается у провайдера/VPS-хостера:

```text
204.168.178.183 -> mail.xync.net
```

### 3. SPF

Для `xync.net`:

```dns
xync.net.  TXT  "v=spf1 ip4:204.168.178.183 -all"
```

Если у вас есть дополнительные источники отправки, расширьте SPF аккуратно. Не забывайте `ip4:`, иначе запись будет синтаксически неверной.

### 4. DKIM

Содержимое записи возьмите из контейнера:

```bash
docker exec xync-mail cat /data/opendkim/keys/xync.net/default.txt
```

Опубликуйте это как TXT для:

```dns
default._domainkey.xync.net
```

### 5. DMARC

Минимально:

```dns
_dmarc.xync.net.  TXT  "v=DMARC1; p=quarantine; sp=quarantine; adkim=s; aspf=s"
```

Для production лучше добавить `rua=` и `ruf=` адреса, если вы реально их читаете.

## Проверка после DNS

После публикации DNS:

```bash
docker restart xync-mail
docker logs -f xync-mail
```

Отправьте тест:

```bash
docker exec -i xync-mail bash -lc 'echo "Hi" | mail -s "Test" -r tanya@xync.net xyncpay@gmail.com'
```

Ожидаемое поведение:

- `From:` станет `Tanya <tanya@xync.net>`
- `DKIM-Signature` появится автоматически
- `Authentication-Results` в Gmail покажет:
  - `dkim=pass`
  - `spf=pass`
  - `dmarc=pass`

## Как отправлять письма

Примеры:

```bash
docker exec -i xync-mail bash -lc 'echo "Hi" | mail -s "Test" -r tanya@xync.net user@gmail.com'
docker exec -i xync-mail bash -lc 'echo "Hello" | mail -s "Invoice" -r sales@xync.net user@gmail.com'
docker exec -i xync-mail bash -lc 'echo "Need help?" | mail -s "Support" -r support@xync.net user@gmail.com'
```

Если хотите переопределить display name вручную:

```bash
docker exec -i xync-mail bash -lc '\''echo "Hi" | mail -s "Test" -r tanya@xync.net -a "From: Tanya Xync <tanya@xync.net>" user@gmail.com'\''
```

## Логи

Смотреть логи контейнера:

```bash
docker logs -f xync-mail
```

Полезные команды внутри контейнера:

```bash
docker exec -it xync-mail bash
postconf -n
tail -f /var/log/mail.log
journalctl -u opendkim -n 50 --no-pager
```

Примечание: `journalctl` внутри контейнера обычно не нужен; основной лог уже идёт в `docker logs`.

## Почему здесь именно такая схема

### Postfix chroot + OpenDKIM socket

`postfix` по умолчанию запускает `cleanup` и `smtpd` в chroot. Поэтому `opendkim` должен слушать не обычный `/run/opendkim/opendkim.sock`, а:

```text
/var/spool/postfix/run/opendkim/opendkim.sock
```

А в `postfix` milter всё равно указывается как:

```text
unix:/run/opendkim/opendkim.sock
```

Это корректно именно потому, что `postfix` смотрит на этот путь уже изнутри своего chroot.

### Почему нужен wrapper для `mail`

`GNU Mailutils mail` без явного `From:` формирует отправителя не так, как нужно для deliverability. Wrapper делает две вещи:

1. Оставляет `-r user@domain` как envelope sender.
2. Автоматически добавляет красивый `From:` из local-part.

Пример:

```text
-r sales@xync.net -> From: Sales <sales@xync.net>
```

Это снижает риск того, что Gmail пометит письмо как suspicious только из-за безликого `From: <user@domain>`.

## Что ещё влияет на inbox placement

Даже если всё технически настроено правильно:

- новый IP и новый домен могут первое время попадать в spam
- `Subject: Test` и тело вроде `Hi` выглядят как низкодоверенные тестовые письма
- лучше отправлять нормальные письма с понятным контекстом и стабильным `From`

Если Gmail продолжает ругаться, проверяйте:

1. PTR и прямое совпадение `A/PTR`
2. `DKIM-Signature` в `Show original`
3. `Authentication-Results`
4. реальный вид `From:`
5. репутацию домена/IP в Google Postmaster Tools

## Обновление конфигурации

Если меняете только env или DNS:

```bash
docker restart xync-mail
```

Если меняете код проекта:

```bash
cd /root/mailserver-docker
docker build -t xync-mail:latest .
docker rm -f xync-mail
docker run -d \
  --name xync-mail \
  --hostname mail.xync.net \
  --restart unless-stopped \
  -e MAIL_DOMAIN=xync.net \
  -e MAIL_HOSTNAME=mail.xync.net \
  -e MAIL_PUBLIC_IP=204.168.178.183 \
  -v /root/mailserver-docker/data:/data \
  xync-mail:latest
```

## Итого

После запуска из этого Docker-проекта вы получаете ту же рабочую схему, что и сейчас на хосте:

- отправка через `mail`
- любой `*@xync.net`
- автоматический человекочитаемый `From`
- DKIM для любого `*@xync.net`
- SPF/DMARC-совместимая схема для Gmail
