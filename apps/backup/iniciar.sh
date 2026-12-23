#!/bin/sh
# prepara o container: ferramentas (age para a cópia externa criptografada), agenda das 03h e uma cópia logo ao subir
apk add --no-cache curl python3 tzdata age >/dev/null 2>&1
echo "0 3 * * * /bin/sh /scripts/backup.sh" > /etc/crontabs/root
/bin/sh /scripts/backup.sh &
exec crond -f -l 8
