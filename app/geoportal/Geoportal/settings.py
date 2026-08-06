"""
Django-Einstellungen für GeoPortal.rlp.

Gegenüber dem Ausgangsstand (Django 3.2, feste Werte im Quelltext) werden alle
betriebsabhängigen Werte aus Umgebungsvariablen gelesen. Grund: dieselbe
Codebasis soll im Container und bei nativer Installation laufen, und
Anwendungs- sowie Datenbankserver sollen getrennt betrieben werden können.

Die Namen aller Konstanten sind unverändert — der übrige Code importiert sie
direkt (``from Geoportal.settings import HOSTNAME, ...``).
"""

import os

from django.utils.log import DEFAULT_LOGGING
from django.utils.translation import gettext_lazy as _


# -----------------------------------------------------------------------------
# Hilfsfunktionen zum Lesen der Umgebung
# -----------------------------------------------------------------------------
def _env(name, default=""):
    return os.environ.get(name, default)


def _env_bool(name, default=False):
    return _env(name, "1" if default else "0").strip().lower() in ("1", "true", "yes", "on")


def _env_int(name, default):
    try:
        return int(_env(name, str(default)))
    except ValueError:
        return default


def _env_list(name, default=""):
    return [v.strip() for v in _env(name, default).split(",") if v.strip()]


# -----------------------------------------------------------------------------
# Pfade
# -----------------------------------------------------------------------------
BASE_DIR = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))

# Wurzelverzeichnis der Installation. Der Alt-Code setzt darunter
# "mapbender/conf/mapbender.conf" voraus (Geoportal/utils/mbConfReader.py).
PROJECT_DIR = _env("INSTALL_ROOT", "/data").rstrip("/") + "/"


# -----------------------------------------------------------------------------
# Sicherheit
# -----------------------------------------------------------------------------
# Im Ausgangsstand stand hier ein fester Schlüssel im Quelltext und DEBUG war
# dauerhaft eingeschaltet — beides für den Produktivbetrieb untauglich.
SECRET_KEY = _env("DJANGO_SECRET_KEY", "unsicher-nur-fuer-entwicklung-bitte-setzen")
DEBUG = _env_bool("DJANGO_DEBUG", False)

# Hostname inklusive Port, falls abweichend von 80/443. Wird an vielen Stellen
# zum Bauen absoluter URLs benutzt (z.B. searchCatalogue/settings.py).
HOSTNAME = _env("GEOPORTAL_HOSTNAME", "localhost")
HTTP_OR_SSL = _env("HTTP_OR_SSL", "http://")
SEARCH_API_PROTOCOL = HTTP_OR_SSL.replace("://", "")

def _expand_networks(entries):
    """ Löst CIDR-Angaben in Einzeladressen auf.

    ``ALLOWED_HOSTS`` kennt keine Netzmasken — Django vergleicht jeden Eintrag
    als Zeichenkette. Damit sich ein ganzes Netz freigeben lässt
    (``DJANGO_ALLOWED_HOSTS=192.168.66.0/24``), werden CIDR-Angaben hier in die
    enthaltenen Adressen aufgelöst.

    Große Netze werden abgelehnt: eine /16 ergäbe 65.000 Einträge, die Django
    bei jeder Anfrage durchsuchen müsste.

    Args:
        entries (list): Hostnamen, Adressen und/oder CIDR-Angaben
    Returns:
        list: Hostnamen und Einzeladressen
    """
    import ipaddress

    limit = 1024
    result = []
    for entry in entries:
        try:
            network = ipaddress.ip_network(entry, strict=False)
        except ValueError:
            result.append(entry)          # Hostname oder Wildcard
            continue
        hosts = list(network.hosts()) if network.num_addresses > 2 else [network.network_address]
        if len(hosts) > limit:
            raise ValueError(
                f"DJANGO_ALLOWED_HOSTS: Netz {entry} umfasst {len(hosts)} Adressen "
                f"(Grenze {limit}). Bitte enger fassen."
            )
        result.extend(str(ip) for ip in hosts)
    return result


# Netze, aus denen zugegriffen werden darf. Dieselbe Angabe versorgt auch
# HOSTNAME_WHITELIST und NOT_PROXY_HOSTS in mapbender.conf
# (siehe scripts/render-config.sh).
TRUSTED_NETWORKS = _env_list("TRUSTED_NETWORKS")

ALLOWED_HOSTS = _expand_networks(
    _env_list("DJANGO_ALLOWED_HOSTS", "localhost,127.0.0.1") + TRUSTED_NETWORKS
)
# Djangos Host-Prüfung vergleicht ohne Port; der reine Hostname muss daher
# ebenfalls in der Liste stehen, wenn GEOPORTAL_HOSTNAME einen Port enthält.
for _h in (HOSTNAME, HOSTNAME.split(":")[0]):
    if _h and _h not in ALLOWED_HOSTS:
        ALLOWED_HOSTS.append(_h)

# Ab Django 4.0 verlangt der CSRF-Schutz vollständige Ursprünge mit Schema.
# Anders als ALLOWED_HOSTS muss hier der Port mitgeführt werden.
_port = HOSTNAME.split(":")[1] if ":" in HOSTNAME else ""
_origin_suffix = f":{_port}" if _port else ""

CSRF_TRUSTED_ORIGINS = _env_list(
    "DJANGO_CSRF_TRUSTED_ORIGINS",
    f"{HTTP_OR_SSL}{HOSTNAME}",
)
for _addr in _expand_networks(TRUSTED_NETWORKS):
    _origin = f"{HTTP_OR_SSL}{_addr}{_origin_suffix}"
    if _origin not in CSRF_TRUSTED_ORIGINS:
        CSRF_TRUSTED_ORIGINS.append(_origin)

# Das Portal läuft hinter Apache; ohne diesen Hinweis erzeugt Django bei
# TLS-Terminierung im Webserver falsche Absolut-URLs.
USE_X_FORWARDED_HOST = True
SECURE_PROXY_SSL_HEADER = ("HTTP_X_FORWARDED_PROTO", "https")

SESSION_COOKIE_SECURE = _env_bool("DJANGO_COOKIE_SECURE", False)
CSRF_COOKIE_SECURE = SESSION_COOKIE_SECURE

# Django setzt seit 4.0 von sich aus "Cross-Origin-Opener-Policy: same-origin".
# Browser werten den Header nur auf gesicherten Ursprüngen aus und melden ihn
# sonst als Fehler in der Konsole ("the URL's origin was untrustworthy") — auf
# jeder einzelnen Seite. Bei reinem HTTP-Betrieb wird er deshalb weggelassen;
# bei HTTPS bleibt er aktiv.
SECURE_CROSS_ORIGIN_OPENER_POLICY = (
    "same-origin" if HTTP_OR_SSL.startswith("https") else None
)

if not DEBUG:
    DEFAULT_LOGGING["handlers"]["console"]["filters"] = []


# -----------------------------------------------------------------------------
# Kopplung an Mapbender
# -----------------------------------------------------------------------------
# Name des gemeinsamen PHP-Session-Cookies. Muss mit SESSION_NAME in
# mapbender.conf übereinstimmen, sonst erkennt Django angemeldete Nutzer nicht.
SESSION_NAME = _env("SESSION_NAME", "MAPBENDER")

# Ablage der PHP-Sessions.
#   files     — PHP schreibt Sessiondateien, Django liest sie (Vorgabe)
#   memcached — gemeinsamer memcached, nötig bei mehreren Anwendungsservern
SESSION_BACKEND = _env("SESSION_BACKEND", "files")
SESSION_SAVE_PATH = _env("SESSION_SAVE_PATH", PROJECT_DIR + "sessions").rstrip("/") + "/"
MEMCACHED_HOST = _env("MEMCACHED_HOST", "127.0.0.1")
MEMCACHED_PORT = _env_int("MEMCACHED_PORT", 11211)

# Werden interne HTTPS-Aufrufe gegen das eigene Zertifikat geprüft?
# Bei selbstsignierten Zertifikaten muss das aus bleiben.
INTERNAL_SSL = _env_bool("INTERNAL_SSL", False)


# -----------------------------------------------------------------------------
# Kartenoberflächen
# -----------------------------------------------------------------------------
DEFAULT_GUI = _env("DEFAULT_GUI", "Geoportal-RLP")
MODERN_GUI = _env("MODERN_GUI", DEFAULT_GUI + "_2019")
IFRAME_HEIGHT = _env_int("IFRAME_HEIGHT", 700)
IFRAME_WIDTH = _env_int("IFRAME_WIDTH", 2000)
# WMC, die auf mobilen Geräten geladen wird (None = keine)
MOBILE_WMC_ID = _env("MOBILE_WMC_ID") or None


# -----------------------------------------------------------------------------
# Suchkatalog
# -----------------------------------------------------------------------------
PRIMARY_CATALOGUE = _env_int("PRIMARY_CATALOGUE", 3)
PRIMARY_SRC_IMG = "primary_results.png"
DE_CATALOGUE = _env_int("DE_CATALOGUE", 4)
DE_SRC_IMG = "de_results.png"
EU_CATALOGUE = _env_int("EU_CATALOGUE", 7)
EU_SRC_IMG = "eu_results.png"
OPEN_DATA_URL = _env("OPEN_DATA_URL", "https://okfn.org/opendata/")


# -----------------------------------------------------------------------------
# MediaWiki
# -----------------------------------------------------------------------------
# Artikel dieser Kategorie gelten als portalintern und werden unter /article/
# eingebettet statt extern verlinkt.
INTERNAL_PAGES_CATEGORY = _env("INTERNAL_PAGES_CATEGORY", "Portalseite")


# -----------------------------------------------------------------------------
# INSPIRE-Downloads
# -----------------------------------------------------------------------------
INSPIRE_ATOM_DIR = _env("INSPIRE_ATOM_DIR", "")
INSPIRE_ATOM_ALIAS = _env("INSPIRE_ATOM_ALIAS", "")


# -----------------------------------------------------------------------------
# Captcha
# -----------------------------------------------------------------------------
USE_RECAPTCHA = _env_int("USE_RECAPTCHA", 0)
GOOGLE_RECAPTCHA_SECRET_KEY = _env("GOOGLE_RECAPTCHA_SECRET_KEY", "")
GOOGLE_RECAPTCHA_PUBLIC_KEY = _env("GOOGLE_RECAPTCHA_PUBLIC_KEY", "")


# -----------------------------------------------------------------------------
# Nachrichten / soziale Netzwerke
# -----------------------------------------------------------------------------
TWITTER_NAME = _env("TWITTER_NAME", "GeoPortalRLP")
RSS_FILE = _env("RSS_FILE", f"{HTTP_OR_SSL}{HOSTNAME}/mapbender/geoportal/news/georss.xml")


# -----------------------------------------------------------------------------
# E-Mail
# -----------------------------------------------------------------------------
EMAIL_BACKEND = _env("EMAIL_BACKEND", "django.core.mail.backends.smtp.EmailBackend")
# Nur fuer den dateibasierten Versand: Ablageort der Mails. Das Verzeichnis
# muss existieren, sonst wirft Django beim ersten Versand.
EMAIL_FILE_PATH = _env("EMAIL_FILE_PATH", "/data/mapbender/log/mail")
if EMAIL_BACKEND.endswith("filebased.EmailBackend"):
    os.makedirs(EMAIL_FILE_PATH, exist_ok=True)
EMAIL_HOST = _env("EMAIL_HOST", "localhost")
EMAIL_PORT = _env_int("EMAIL_PORT", 25)
EMAIL_USE_TLS = _env_bool("EMAIL_USE_TLS", False)
EMAIL_HOST_USER = _env("EMAIL_HOST_USER", "")
EMAIL_HOST_PASSWORD = _env("EMAIL_HOST_PASSWORD", "")
DEFAULT_FROM_EMAIL = _env("DEFAULT_FROM_EMAIL", "geoportal@localhost")
DEFAULT_TO_EMAIL = _env("DEFAULT_TO_EMAIL", DEFAULT_FROM_EMAIL)
ROOT_EMAIL_ADDRESS = _env("ROOT_EMAIL_ADDRESS", "geoportal-root@localhost")


# -----------------------------------------------------------------------------
# Anwendungen
# -----------------------------------------------------------------------------
INSTALLED_APPS = [
    "django.contrib.admin",
    "django.contrib.auth",
    "django.contrib.contenttypes",
    "django.contrib.humanize",
    "django.contrib.sessions",
    "django.contrib.messages",
    "django.contrib.staticfiles",
    "django_extensions",
    "useroperations",
    "news",
    "crispy_forms",
    "crispy_bootstrap4",
    "searchCatalogue",
    "captcha",
    "django_user_agents",
    "resourceManager",
]

# crispy-forms wird im Projekt nur per {% load crispy_forms_tags %} eingebunden;
# Filter und Tags werden in keinem Template benutzt. Die Angabe verhindert
# lediglich eine Warnung der Systemprüfung.
CRISPY_ALLOWED_TEMPLATE_PACKS = "bootstrap4"
CRISPY_TEMPLATE_PACK = "bootstrap4"

MIDDLEWARE = [
    "django.middleware.security.SecurityMiddleware",
    "django.contrib.sessions.middleware.SessionMiddleware",
    "django.middleware.locale.LocaleMiddleware",
    "django.middleware.common.CommonMiddleware",
    "django.middleware.csrf.CsrfViewMiddleware",
    "django.contrib.auth.middleware.AuthenticationMiddleware",
    "django.contrib.messages.middleware.MessageMiddleware",
    "django.middleware.clickjacking.XFrameOptionsMiddleware",
    "django_user_agents.middleware.UserAgentMiddleware",
]

# Der Kartenclient wird per iframe aus derselben Herkunft eingebettet.
X_FRAME_OPTIONS = "SAMEORIGIN"

ROOT_URLCONF = "Geoportal.urls"
WSGI_APPLICATION = "Geoportal.wsgi.application"

TEMPLATES = [
    {
        "BACKEND": "django.template.backends.django.DjangoTemplates",
        "DIRS": [os.path.join(BASE_DIR, "templates")],
        "OPTIONS": {
            "loaders": [
                (
                    "django.template.loaders.cached.Loader",
                    [
                        "django.template.loaders.filesystem.Loader",
                        "django.template.loaders.app_directories.Loader",
                    ],
                )
            ],
            "context_processors": [
                "django.template.context_processors.debug",
                "django.template.context_processors.request",
                "django.contrib.auth.context_processors.auth",
                "django.contrib.messages.context_processors.messages",
            ],
        },
    }
]


# -----------------------------------------------------------------------------
# Datenbank
#
# Django und Mapbender teilen sich eine Datenbank. Der search_path stellt
# sicher, dass Djangos eigene Tabellen im Schema "django" landen, während die
# unverwalteten Modelle (managed = False) auf das Schema "mapbender" zeigen.
# -----------------------------------------------------------------------------
DATABASES = {
    "default": {
        "ENGINE": "django.db.backends.postgresql",
        "OPTIONS": {"options": "-c search_path=django,mapbender,public"},
        "NAME": _env("SQL_DATABASE", "mapbender"),
        "USER": _env("SQL_USER", "mapbenderdbuser"),
        "PASSWORD": _env("SQL_PASSWORD", "mapbenderdbpassword"),
        "HOST": _env("SQL_HOST", "127.0.0.1"),
        "PORT": _env("SQL_PORT", "5432"),
        "CONN_MAX_AGE": _env_int("SQL_CONN_MAX_AGE", 60),
    }
}

# Ab Django 3.2 pflichtig. BigAutoField hätte die Primärschlüssel der beiden
# verwalteten Tabellen geändert; AutoField hält den Bestand unverändert.
DEFAULT_AUTO_FIELD = "django.db.models.AutoField"


# -----------------------------------------------------------------------------
# Passwortprüfung (betrifft nur Djangos eigene Nutzer, nicht die Mapbender-Nutzer)
# -----------------------------------------------------------------------------
AUTH_PASSWORD_VALIDATORS = [
    {"NAME": "django.contrib.auth.password_validation.UserAttributeSimilarityValidator"},
    {"NAME": "django.contrib.auth.password_validation.MinimumLengthValidator"},
    {"NAME": "django.contrib.auth.password_validation.CommonPasswordValidator"},
    {"NAME": "django.contrib.auth.password_validation.NumericPasswordValidator"},
]


# -----------------------------------------------------------------------------
# Mehrsprachigkeit
# -----------------------------------------------------------------------------
LANGUAGES = [("de", _("German")), ("en", _("English"))]
LANGUAGE_CODE = _env("DJANGO_LANGUAGE_CODE", "de")
MULTILINGUAL = _env_bool("MULTILINGUAL", True)

LOCALE_PATHS = (os.path.join(BASE_DIR, "locale"),)

TIME_ZONE = _env("DJANGO_TIME_ZONE", "Europe/Berlin")
USE_I18N = True
USE_TZ = True
# USE_L10N wurde in Django 5.0 entfernt; die lokalisierte Formatierung ist
# seitdem fest eingeschaltet und war hier ohnehin auf True gesetzt.


# -----------------------------------------------------------------------------
# Statische Dateien
# -----------------------------------------------------------------------------
STATIC_URL = "/static/"
STATIC_ROOT = os.path.join(BASE_DIR, "static")
STATICFILES_DIRS = [
    # Übergreifende Dateien, die von allen Apps benutzt werden
    os.path.join(BASE_DIR, "Geoportal/static"),
]

# Ab Django 4.2 ersetzt STORAGES die Einzeleinstellungen STATICFILES_STORAGE
# und DEFAULT_FILE_STORAGE.
STORAGES = {
    "default": {"BACKEND": "django.core.files.storage.FileSystemStorage"},
    "staticfiles": {"BACKEND": "django.contrib.staticfiles.storage.StaticFilesStorage"},
}
