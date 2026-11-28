# Staging rehearsal server (Phase 8): the real Nginx, PHP-FPM, Supervisor and cron-less layout of docs/DEPLOY.md in ONE container,
# with a self-signed certificate for `localhost`. Build context: the repository root (see compose.yml). Throwaway: never expose it.
FROM php:8.3-fpm@sha256:f4156d29d5d5926242b563ae311a493b2718154d3030335564a3078638a9793c

RUN apt-get update && apt-get install -y --no-install-recommends \
      nginx supervisor sudo openssl curl ca-certificates unzip git python3 age postgresql-client libpq-dev libzip-dev \
 && docker-php-ext-install pdo_pgsql opcache zip \
 && curl -sS https://getcomposer.org/installer | php -- --quiet --install-dir=/usr/local/bin --filename=composer \
 && rm -rf /var/lib/apt/lists/*

# Ubuntu has php at /usr/bin/php (the Supervisor and cron files use that path); the PHP Docker image puts it in /usr/local/bin
RUN ln -s /usr/local/bin/php /usr/bin/php

# users and directories exactly as docs/DEPLOY.md section 1
RUN useradd --system --create-home --shell /bin/bash -G www-data portal-deploy \
 && install -d -o portal-deploy -g www-data -m 2750 /srv/portal /srv/portal/releases \
 && install -d -o portal-deploy -g www-data -m 2770 /srv/portal/shared /srv/portal/shared/storage \
 && install -d -o www-data -g www-data -m 2770 /var/log/portal \
 && install -d -o www-data -g www-data -m 755 /run/php \
 && install -d -m 750 -o portal-deploy -g portal-deploy /etc/portal \
 && su portal-deploy -c 'mkdir -p /srv/portal/shared/storage/app/private/quotes /srv/portal/shared/storage/framework/cache /srv/portal/shared/storage/framework/sessions /srv/portal/shared/storage/framework/views /srv/portal/shared/storage/logs /srv/portal/shared/storage/fonts' \
 && chgrp -R www-data /srv/portal/shared/storage && chmod -R g+rwX /srv/portal/shared/storage && find /srv/portal/shared/storage -type d -exec chmod g+s {} +

# config from the repository (ops/server/) - the same files an operator copies to a real server
COPY ops/server/php/portal.ini /usr/local/etc/php/conf.d/90-portal.ini
RUN rm -f /usr/local/etc/php-fpm.d/*.conf
COPY ops/server/php/fpm-pool.conf /usr/local/etc/php-fpm.d/portal.conf
COPY docs/ops/nginx-spa-headers.conf /etc/nginx/snippets/spa-headers.conf
COPY ops/server/nginx/portal.conf /etc/nginx/sites-available/portal.conf
# rig only: the host name is `portal.rig.test` (resolved to the container itself by compose; the production guard refuses `localhost`), the certificate is self-signed
RUN sed -i 's/portal\.example\.com/portal.rig.test/g' /etc/nginx/sites-available/portal.conf \
 && mkdir -p /etc/letsencrypt/live/portal.rig.test \
 && openssl req -x509 -newkey rsa:2048 -nodes -days 7 -subj "/CN=portal.rig.test" -addext "subjectAltName=DNS:portal.rig.test" \
      -keyout /etc/letsencrypt/live/portal.rig.test/privkey.pem -out /etc/letsencrypt/live/portal.rig.test/fullchain.pem 2>/dev/null \
 && ln -s /etc/nginx/sites-available/portal.conf /etc/nginx/sites-enabled/portal.conf && rm -f /etc/nginx/sites-enabled/default
COPY ops/server/rig/supervisord.conf /etc/supervisor/supervisord.conf
COPY ops/server/supervisor/portal-worker.conf /etc/supervisor/conf.d/portal-worker.conf
# deploy user may reload PHP-FPM, nothing else (the real server uses `systemctl reload php8.3-fpm`)
RUN printf '#!/bin/sh\nkill -USR2 "$(cat /run/php/php-fpm.pid)"\n' > /usr/local/bin/portal-reload && chmod 755 /usr/local/bin/portal-reload \
 && echo 'portal-deploy ALL=(root) NOPASSWD: /usr/local/bin/portal-reload' > /etc/sudoers.d/portal-deploy && chmod 440 /etc/sudoers.d/portal-deploy

CMD ["/usr/bin/supervisord", "-c", "/etc/supervisor/supervisord.conf"]
