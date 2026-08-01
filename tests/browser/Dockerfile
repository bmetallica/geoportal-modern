# =============================================================================
#  Browsertest-Umgebung
#
#  Echtes Chromium mit Playwright. Nötig, weil die HTTP-Tests nur Statuscodes
#  und das PHP-Fehlerprotokoll auswerten — eine Seite, die mit HTTP 200 leer
#  bleibt oder deren JavaScript in einen Fehler läuft, fällt dort nicht auf.
#  Genau solche Fehler treten beim Wechsel auf PHP 8 auf.
# =============================================================================
FROM mcr.microsoft.com/playwright/python:v1.49.0-noble

WORKDIR /tests
RUN pip install --no-cache-dir playwright==1.49.0 && playwright install chromium
COPY tests/browser/ /tests/
ENTRYPOINT ["python3"]
