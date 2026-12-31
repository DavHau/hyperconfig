"""Which URLs are search engines' result pages: fetching them is scraping
(429s, JS walls) and never worth paid traffic. web_search is the tool for
them. Read by the plugin (./__init__.py) and, for redirects through the
residential proxy, by its worker (./fetch.py); standard library only, as the
two run in different interpreters.
"""

from urllib.parse import urlsplit

_SERP_HOSTS = ("duckduckgo.com", "search.brave.com", "startpage.com", "mojeek.com", "search.yahoo.com",
               "ecosia.org", "search.naver.com", "qwant.com", "searx.be")
_SERP_PATHS = {"bing.com": ("/search",), "google": ("/search",), "yandex": ("/search", "/yandsearch"),
               "baidu.com": ("/s",), "sogou.com": ("/web",), "so.com": ("/s",), "ask.com": ("/web",)}


def is_serp(url: str) -> bool:
    parts = urlsplit(url)
    host = (parts.hostname or "").rstrip(".").lower()
    if host.startswith("www."):
        host = host[4:]
    if any(host == h or host.endswith("." + h) for h in _SERP_HOSTS):
        return True
    path = parts.path.rstrip("/") or "/"
    labels = host.split(".")
    for name, paths in _SERP_PATHS.items():
        if "." in name:
            match = host == name or host.endswith("." + name)
        else:  # (www.)google.<tld>, google.co.<cc>, not docs.google.com
            match = labels[0] == name and len(labels) in (2, 3) and (len(labels) == 2 or len(labels[-1]) == 2)
        if match and path in paths:
            return True
    return False
