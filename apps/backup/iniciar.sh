#!/bin/sh
# prepara o container: ferramentas, agenda das 03h e uma cópia logo ao subir
apk add --no-cache curl python3 tzdata >/dev/null 2>&1
echo "0 3 * * * /bin/sh /scripts/backup.sh" > /etc/crontabs/root
/bin/sh /scripts/backup.sh &
exec crond -f -l 8
