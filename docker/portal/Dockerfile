# =============================================================================
#  GeoPortal.rlp — Portal-Container
#  Debian 13 (Trixie) · Apache 2.4 · PHP 8.4 (mod_php) · Python 3.13 / Django
#
#  Ersetzt den Systemteil von resources/maintenance/install.bash.
#  Verzeichnislayout im Container ist bewusst identisch zur Altinstallation
#  (installation_folder=/data/), damit alle Pfadannahmen im Alt-Code
#  (PROJECT_DIR="/data/", conf/mapbender.conf relativ zum MB-Root) gueltig bleiben.
# =============================================================================
FROM debian:trixie AS runtime

ENV DEBIAN_FRONTEND=noninteractive \
    LANG=de_DE.UTF-8 \
    LANGUAGE=de_DE:de \
    LC_ALL=de_DE.UTF-8 \
    PYTHONDONTWRITEBYTECODE=1 \
    PYTHONUNBUFFERED=1 \
    CONTAINER=1 \
    VIRTUAL_ENV=/opt/venv \
    PATH=/opt/venv/bin:$PATH

# ----------------------------------------------------------------------------
# Systempakete
#   Gegenstueck zu install.bash Zeile 245 + 941, auf Debian 13 / PHP 8.4 gehoben.
#   Entfallen gegenueber der Altinstallation:
#     - php-memcache / php-memcached / memcached  -> Sessions sind jetzt dateibasiert
#     - subversion                                -> Quellen kommen aus git
#     - phppgadmin                                -> nicht mehr in Debian 13
#     - default-mysql-server, mediawiki           -> eigene Container
#     - libapache2-mod-wsgi-py3                   -> Django laeuft unter gunicorn
# ----------------------------------------------------------------------------
RUN apt-get update && apt-get install -y --no-install-recommends \
      ca-certificates curl wget gnupg locales tzdata \
      apache2 libapache2-mod-php8.4 libapache2-mod-security2 \
      php8.4 php8.4-cli php8.4-pgsql php8.4-gd php8.4-curl php8.4-mbstring \
      php8.4-xml php8.4-zip php8.4-intl php8.4-bcmath php8.4-imagick \
      php8.4-apcu php8.4-opcache php8.4-soap \
      python3 python3-venv python3-dev \
      postgresql-client mariadb-client \
      gdal-bin cgi-mapserver proj-bin imagemagick \
      gettext zip unzip supervisor netcat-openbsd \
      build-essential libpq-dev \
      ghostscript poppler-utils \
 && rm -rf /var/lib/apt/lists/*

# Locales (das Portal ist zweisprachig de/en, gettext-Kataloge werden kompiliert)
RUN sed -i 's/^# *\(de_DE.UTF-8\|en_US.UTF-8\)/\1/' /etc/locale.gen && locale-gen

# ----------------------------------------------------------------------------
# Python-Umgebung
# ----------------------------------------------------------------------------
RUN python3 -m venv "$VIRTUAL_ENV"
COPY app/geoportal/requirements.txt /tmp/requirements.txt
RUN pip install --no-cache-dir --upgrade pip setuptools wheel \
 && pip install --no-cache-dir -r /tmp/requirements.txt

# ----------------------------------------------------------------------------
# Apache: Module + VHost
#   mod_php braucht prefork; mod_proxy_http bindet Django (gunicorn) ein.
# ----------------------------------------------------------------------------
RUN a2dismod -f mpm_event mpm_worker 2>/dev/null || true; \
    a2enmod mpm_prefork php8.4 rewrite proxy proxy_http headers \
            auth_digest access_compat cgi deflate setenvif expires

COPY docker/portal/apache/geoportal.conf /etc/apache2/sites-available/geoportal.conf
COPY docker/portal/apache/security-hardening.conf /etc/apache2/conf-available/geoportal-security.conf
RUN a2dissite 000-default && a2ensite geoportal && a2enconf geoportal-security

# PHP-Konfiguration (ersetzt die php.ini-seds aus install.bash Zeile 252-258)
COPY docker/portal/php/99-geoportal.ini /etc/php/8.4/apache2/conf.d/99-geoportal.ini
COPY docker/portal/php/99-geoportal.ini /etc/php/8.4/cli/conf.d/99-geoportal.ini

# ----------------------------------------------------------------------------
# Anwendungscode
#   Wird in docker-compose fuer die Entwicklung per Bind-Mount ueberlagert;
#   im Image enthalten, damit das Image eigenstaendig deploybar bleibt.
# ----------------------------------------------------------------------------
COPY app/mapbender  /data/mapbender
COPY app/geoportal  /data/GeoPortal.rlp

# Schreibbare Verzeichnisse (install.bash Zeile 503-509)
RUN mkdir -p /data/mapbender/http/tmp/wmc \
             /data/mapbender/log \
             /data/mapbender/metadata \
             /data/mapbender/tools/tmp \
             /data/sessions \
             /data/cronjobs \
             /data/GeoPortal.rlp/static \
 && chown -R www-data:www-data \
             /data/mapbender/http/tmp \
             /data/mapbender/log \
             /data/mapbender/metadata \
             /data/mapbender/tools/tmp \
             /data/sessions

# Gemeinsame Skripte — identisch mit denen der nativen Debian-Installation
COPY scripts/                         /opt/geoportal/scripts/
# Regelmaessige Aufgaben — im Container ueber run-cron.sh ausloesbar,
# bei nativer Installation ueber /etc/cron.d/geoportal.
COPY deploy/                          /opt/geoportal/deploy/
COPY docker/portal/entrypoint.sh      /usr/local/bin/entrypoint.sh
COPY docker/portal/supervisord.conf   /etc/supervisor/conf.d/geoportal.conf
RUN chmod +x /usr/local/bin/entrypoint.sh /opt/geoportal/scripts/*.sh /opt/geoportal/deploy/cron/*.sh

WORKDIR /data/GeoPortal.rlp

EXPOSE 80
ENTRYPOINT ["/usr/local/bin/entrypoint.sh"]
CMD ["/usr/bin/supervisord", "-c", "/etc/supervisor/supervisord.conf", "-n"]
