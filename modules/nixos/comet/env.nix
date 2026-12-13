# Comet's environment (./default.nix and ./test.nix run the same):
# bitmagnet as the only scraper; every other scraper, debrid proxy,
# CometNet, background scraping, DMM ingest and the startup downloads
# (tracker list, anime mapping) off. Secrets (PUBLIC_API_TOKEN,
# ADMIN_DASHBOARD_PASSWORD) come from the env file.
{ bitmagnetUrl }:
{
  ADDON_NAME = "Comet (bitmagnet)";
  FASTAPI_HOST = "0.0.0.0";
  FASTAPI_PORT = "8000";
  FASTAPI_WORKERS = "1";
  DATABASE_TYPE = "sqlite";
  DATABASE_PATH = "data/comet.db";
  PUBLIC_METRICS_API = "False";
  CONFIGURE_PAGE_PASSWORD = "";
  SCRAPE_BITMAGNET = "live";
  BITMAGNET_URL = bitmagnetUrl;
  BITMAGNET_MAX_CONCURRENT_PAGES = "2";
  BITMAGNET_MAX_OFFSET = "500";
  SCRAPE_COMET = "False";
  SCRAPE_NYAA = "False";
  SCRAPE_ANIMETOSHO = "False";
  SCRAPE_SEADEX = "False";
  SCRAPE_NEKOBT = "False";
  SCRAPE_ZILEAN = "False";
  SCRAPE_STREMTHRU = "False";
  SCRAPE_DMM = "False";
  SCRAPE_TORRENTIO = "False";
  SCRAPE_MEDIAFUSION = "False";
  SCRAPE_AIOSTREAMS = "False";
  SCRAPE_JACKETTIO = "False";
  SCRAPE_DEBRIDIO = "False";
  SCRAPE_TORBOX = "False";
  SCRAPE_TORRENTSDB = "False";
  SCRAPE_PEERFLIX = "False";
  SCRAPE_JACKETT = "False";
  SCRAPE_PROWLARR = "False";
  DMM_INGEST_ENABLED = "False";
  BACKGROUND_SCRAPER_ENABLED = "False";
  COMETNET_ENABLED = "False";
  PROXY_DEBRID_STREAM = "False";
  DOWNLOAD_TORRENT_FILES = "False";
  DOWNLOAD_GENERIC_TRACKERS = "False";
  ANIME_MAPPING_ENABLED = "False";
  DIGITAL_RELEASE_FILTER = "False";
  PROMETHEUS_ENABLED = "False";
  # A config URL naming a debrid service with someone's key would make
  # Comet query StremThru's public instance: point it nowhere (refused
  # locally) so no debrid lookup leaves this host.
  STREMTHRU_URL = "http://127.0.0.1:9";
}
