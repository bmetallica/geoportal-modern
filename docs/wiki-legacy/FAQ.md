# loadwmc in (modern) mapbender fat client
* click on this button to start the dialog with the list of available wmc documents

  ![grafik](https://github.com/mrmap-community/Mapbender2.8/assets/85093749/90b2f256-2662-4457-af0e-e750a7d1d944)

* the list of wmc is generated while the gui is loaded

  ![grafik](https://github.com/mrmap-community/Mapbender2.8/assets/85093749/2df01fc8-45e5-4700-ab40-c1cd6784af5f)

* you can define a reload of the list, so every time the button is clicked, the list is reloaded from the server
* to achiev this, create an `element_var` in the module: `loadWMC_Button`

  `Name: reinitializeLoadWmc`

  `Value: true`

  `Type: var (JavaScript Variable)`

# Django Cache landing page view

## define a cache directory and give it to www-data

```shell
mkdir /var/tmp/django_cache
chown -R www-data /var/tmp/django_cache
```
## activate django filesystem cache
https://github.com/mrmap-community/GeoPortal.rlp/blob/master/Geoportal/settings.py
```python
# ...
CACHES = {
    "default": {
        "BACKEND": "django.core.cache.backends.filebased.FileBasedCache",
        "LOCATION": "/var/tmp/django_cache",
    }
}
# ...
```

## adopt the view for the landing page
https://github.com/mrmap-community/GeoPortal.rlp/blob/master/useroperations/views.py
```python
# ...
from django.views.decorators.cache import cache_page
# ...
@cache_page(60 * 15)
@check_browser
def index_view(request, wiki_keyword=""):
# ...
```
## add low max_results for layer and dataset search
https://github.com/mrmap-community/GeoPortal.rlp/blob/master/useroperations/utils/useroperations_helper.py#L132
```python
searcher = Searcher(keywords="", result_target="", resource_set=[key], host=HOSTNAME, max_results=1)
```