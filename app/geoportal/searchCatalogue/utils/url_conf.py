"""
Zentrale Sammlung der URLs, über die Django die PHP-Seite (Mapbender) und das
Wiki anspricht.

Änderung gegenüber dem Ausgangsstand
------------------------------------
Vorher stand hier:

    URL_BASE_LOCALHOST = HTTP_OR_SSL + "172.17.0.1:8001/mapbender/" if CONTAINER \\
                         else HTTP_OR_SSL + "127.0.0.1/mapbender/"

Die fest verdrahtete Adresse 172.17.0.1:8001 war die Docker-Bridge-Adresse des
damaligen Entwicklungsaufbaus, in dem Django und PHP in getrennten Containern
liefen. Sie ist weder in der Altinstallation (alles auf einem Host) noch im
jetzigen Aufbau (Apache mit mod_php und gunicorn im selben Container) richtig
und hätte auf jedem anderen Docker-Host eine andere Adresse.

Ersetzt durch ``INTERNAL_BASE_URL``: die Adresse, unter der die Anwendung ihren
eigenen Webserver erreicht. Vorgabe ist ``http://127.0.0.1`` — das gilt sowohl
nativ als auch im Container, weil Apache dort ohnehin die PHP-Seite ausliefert.
Die Umgebungsvariable existiert für den Fall, dass jemand die PHP-Seite auf
einen eigenen Rechner auslagert.

Author: Michel Peltriaux (ursprüngliche Fassung)
Organization: Spatial data infrastructure Rheinland-Pfalz, Germany
Created on: 22.01.19
"""
import os

from Geoportal.settings import DEBUG, HOSTNAME, HTTP_OR_SSL

# Adresse des eigenen Webservers für serverseitige Aufrufe. Ohne abschliessenden
# Schrägstrich.
INTERNAL_BASE_URL = os.environ.get("INTERNAL_BASE_URL", "http://127.0.0.1").rstrip("/")

# Für interne Aufrufe (Server zu Server) …
URL_BASE_LOCALHOST = INTERNAL_BASE_URL + "/mapbender/"
# … und für alles, was im Browser des Nutzers landet.
URL_BASE = URL_BASE_LOCALHOST if DEBUG else HTTP_OR_SSL + HOSTNAME + "/mapbender/"

URL_BASE_PRIMARY_SEARCH = HTTP_OR_SSL + "geoportal.rlp.de/mapbender/"
URL_BASE_GEOPORTAL = "http://geoportal.rlp.de/mapbender/"

URL_AUTO_COMPLETE_SUFFIX = "geoportal/mod_getCatalogueKeywordSuggestion.php"
URL_SEARCH_PRIMARY_SUFFIX = "php/mod_callMetadata.php"
URL_SEARCH_DE_SUFFIX = "php/mod_callCswMetadata.php"

# MediaWiki-Schnittstelle. Der Portal-Webserver reicht /mediawiki an den
# Wiki-Dienst weiter, deshalb genügt hier ebenfalls die eigene Adresse.
URL_SEARCH_INFO = INTERNAL_BASE_URL + "/mediawiki/api.php"

URL_GET_ORGANIZATIONS = "php/mod_showOrganizationList.php"
URL_GET_TOPICS = "php/tagCloud.php"

URL_RESOLVE_COUPLED_RESOURCES = "php/mod_getCoupledResourcesForDataset.php"

URL_SESSION_WRAPPER = "php/mod_sessionWrapper.php"

URL_LOCATION_SEARCH_SUFFIX = "geoportal/gaz_geom_mobile.php"

URL_INSPIRE_DOC = "https://inspire.ec.europa.eu/Themes/"
