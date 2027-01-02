"""The part of TMDB's API ./rematch-test.nix needs: two series, and films of which some share a title."""

import http.server
import json
import urllib.parse

SHOW = {"id": 30688, "name": "Master Eder and his Pumuckl", "original_name": "Meister Eder und sein Pumuckl",
        "first_air_date": "1982-09-24"}
LATER = {"id": 236817, "name": "Neue Geschichten vom Pumuckl", "original_name": "Neue Geschichten vom Pumuckl",
         "first_air_date": "2023-12-11"}
FILM = {"id": 1290937, "title": "Pumuckl and the Big Misunderstanding",
        "original_title": "Pumuckl und das große Missverständnis", "release_date": "2025-10-30"}
# id: title, date, minutes
FILMS = {1: ("Quiet Harbour", "2024-05-01", 19), 2: ("Quiet Harbour", "2024-11-01", 119),
         3: ("Amber Lantern", "1977-02-01", 99), 4: ("Amber Lantern", "2018-10-01", 152),
         5: ("Copper Meadow", "1994-03-01", 104), 6: ("Small Lighthouse", "1991-03-01", 3)}


def film(i):
    title, date, _ = FILMS[i]
    return {"id": i, "title": title, "original_title": title, "release_date": date}


def search(items, names, query, date, year):
    words = query.lower().split()
    found = [i for i in items if any(all(w in i[n].lower() for w in words) for n in names)
             and (not year or i[date].startswith(year))]
    return {"page": 1, "total_pages": 1, "total_results": len(found), "results": found}


class Handler(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        url = urllib.parse.urlsplit(self.path)
        q = dict(urllib.parse.parse_qsl(url.query))
        status = 200
        if url.path == "/authentication":
            body = {"success": True}
        elif url.path == "/search/tv":
            body = search([SHOW, LATER], ["name", "original_name"], q["query"], "first_air_date", q.get("first_air_date_year"))
        elif url.path == "/search/movie":
            body = search([FILM, *map(film, FILMS)], ["title", "original_title"], q["query"], "release_date", q.get("primary_release_year") or q.get("year"))
        elif url.path == "/tv/30688":
            body = SHOW | {"last_air_date": "1989-02-20", "original_language": "de", "external_ids": {"imdb_id": "tt0082732"},
                           "seasons": [{"season_number": s, "episode_count": 26, "air_date": "1982-09-24"} for s in (1, 2)]}
        elif url.path in ("/tv/30688/season/1", "/tv/30688/season/2"):
            body = {"episodes": [{"episode_number": e, "name": f"Folge {e}", "air_date": "1982-09-24"} for e in range(1, 27)]}
        elif url.path == "/movie/1290937":
            body = FILM | {"runtime": 98, "original_language": "de"}
        elif url.path.startswith("/movie/") and int(url.path[7:]) in FILMS:
            i = int(url.path[7:])
            body = film(i) | {"runtime": FILMS[i][2], "original_language": "en"}
        else:
            status, body = 404, {"success": False}
        data = json.dumps(body).encode()
        self.send_response(status)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)


http.server.ThreadingHTTPServer(("127.0.0.1", 8099), Handler).serve_forever()
