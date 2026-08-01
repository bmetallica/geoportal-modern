# =============================================================================
#  MediaWiki fuer das GeoPortal
#
#  Das Portal bindet Wiki-Artikel transparent ein (Django-Route /article/<name>,
#  Navigationseintraege aus useroperations/fixtures/navigation.json, Zugriff per
#  mwclient). Ohne Wiki liefern diese Seiten Fehler — deshalb ist es Teil des
#  Teststacks.
#
#  Debian 13 liefert MediaWiki 1.43 (LTS). Die Altinstallation nutzte das
#  Debian-Paket ebenso (install.bash Zeile 1020).
#
#  Das Paket mediawiki-extensions gibt es in Debian 13 nicht mehr; die vom
#  Portal benoetigten Funktionen (API, Kategorien, Parser-Ausgabe) sind im
#  Kernpaket enthalten.
# =============================================================================
FROM debian:trixie

ENV DEBIAN_FRONTEND=noninteractive

RUN apt-get update && apt-get install -y --no-install-recommends \
      apache2 libapache2-mod-php8.4 \
      php8.4 php8.4-cli php8.4-mysql php8.4-mbstring php8.4-xml \
      php8.4-intl php8.4-apcu php8.4-curl php8.4-gd php8.4-zip \
      mediawiki \
      mariadb-client imagemagick ca-certificates \
 && rm -rf /var/lib/apt/lists/*

RUN a2dismod -f mpm_event 2>/dev/null || true; \
    a2enmod mpm_prefork php8.4 rewrite

COPY docker/mediawiki/apache-wiki.conf /etc/apache2/sites-available/wiki.conf
COPY docker/mediawiki/entrypoint.sh    /usr/local/bin/entrypoint.sh
RUN a2dissite 000-default && a2ensite wiki && chmod +x /usr/local/bin/entrypoint.sh

EXPOSE 80
ENTRYPOINT ["/usr/local/bin/entrypoint.sh"]
CMD ["/usr/sbin/apachectl", "-DFOREGROUND"]
