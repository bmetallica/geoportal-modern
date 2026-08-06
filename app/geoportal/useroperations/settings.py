"""
Author: Michel Peltriaux
Organization: Spatial data infrastructure Rhineland-Palatinate, Germany
Contact: michel.peltriaux@vermkv.rlp.de
Created on: 16.12.19

"""

# Refers to the listable view of applications/organizations/categories
LISTED_VIEW_AS_DEFAULT = False

# Refers to the default order of applications/organizations/categories
ORDER_BY_DEFAULT = "rank"  # rank | title

INSPIRE_CATEGORIES = "inspireCategories"
ISO_CATEGORIES = "topicCategories"

# Parameter der Mapbender-GET-API, die direkt in der Adresse von /map-viewer/
# stehen duerfen. /map-viewer/ ist der WRAPPER_PATH aus mapbender.conf: der
# Knopf "Karte anzeigen" in den Metadaten verlinkt sie unverpackt, waehrend die
# Suche sie in searchResultParam einpackt.
GET_API_PARAMS = (
    "LAYER[id]",
    "WMC",
    "wmc",
    "WMS",
    "wms",
    "FEATURETYPE[id]",
    "GEORSS",
    "KML",
    "GEOJSON",
    "DATASETID",
    "ZOOM",
)