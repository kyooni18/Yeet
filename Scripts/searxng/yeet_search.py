# SPDX-License-Identifier: AGPL-3.0-or-later
"""One SearXNG search without a server: JSON request on stdin, JSON results on stdout.

Request: {"query", "maxResults", "language"?, "timeRange"?, "page"?}

SearXNG source is found next to this file (searxng/searx) or in the first argument.
"""

import json
import logging
import os
import sys
import types

# General-web engines that need no API key. Several, so one blocking us does not empty the results. "google cse" is the
# one that answered reliably when this was written; bing is left out because it returned unrelated pages.
ENGINES = ["google cse", "duckduckgo", "brave", "startpage", "wikipedia"]
TIMEOUT = 8.0


def main() -> int:
    here = os.path.dirname(os.path.abspath(__file__))
    source = sys.argv[1] if len(sys.argv) > 1 else os.path.join(here, "searxng")
    sys.path.insert(0, source)

    # searx.valkeydb imports the Unix-only pwd module; Valkey itself is never configured here.
    try:
        import pwd  # noqa: F401
    except ImportError:
        sys.modules["pwd"] = types.ModuleType("pwd")

    request = json.load(sys.stdin)

    # keep_only drops every other engine, so start-up does not load a few hundred of them.
    settings = {
        "use_default_settings": {"engines": {"keep_only": ENGINES}},
        "server": {"secret_key": os.urandom(16).hex()},  # required by SearXNG; no server is started
        "engines": [{"name": name, "disabled": False, "inactive": False} for name in ENGINES],
    }
    import tempfile

    with tempfile.TemporaryDirectory() as scratch:
        path = os.path.join(scratch, "settings.yml")
        with open(path, "w", encoding="utf-8") as file:
            json.dump(settings, file)  # JSON is valid YAML
        os.environ["SEARXNG_SETTINGS_PATH"] = path

        # stdout carries only the result.
        out, sys.stdout = sys.stdout, sys.stderr
        logging.disable(logging.CRITICAL)
        results = search(request)
    json.dump(results, out)
    out.write("\n")
    out.flush()
    return 0


def field(result, name):
    """SearXNG returns dict-like legacy results from some engines and typed objects from others."""
    return result.get(name) if isinstance(result, dict) else getattr(result, name, None)


def search(request):
    import flask
    import searx.search
    from searx.search.models import EngineRef, SearchQuery

    searx.search.initialize(enable_metrics=True, check_network=False)
    engines = [EngineRef(name, "general") for name in ENGINES if name in searx.search.PROCESSORS]
    query = SearchQuery(
        request["query"],
        engines,
        lang=request.get("language") or "all",
        safesearch=0,
        pageno=int(request.get("page") or 1),
        time_range=request.get("timeRange"),
        timeout_limit=TIMEOUT,
    )
    # SearXNG runs each engine inside a copy of the current Flask request context.
    with flask.Flask("yeet").test_request_context():
        container = searx.search.Search(query).search()
        container.close()
        results = container.get_ordered_results()

    hits = []
    for result in results:
        url = field(result, "url")
        if not url:
            continue
        published = field(result, "publishedDate")
        hits.append({"engines": sorted(field(result, "engines") or []),
            "url": url,
            "title": field(result, "title") or url,
            "content": field(result, "content") or "",
            "publishedDate": published.isoformat() if published else None,
        })
        if len(hits) >= int(request.get("maxResults") or 5):
            break
    unresponsive = sorted(f"{item.engine}: {item.error_type}" for item in container.unresponsive_engines)
    return {"results": hits, "unresponsive": unresponsive}


if __name__ == "__main__":
    status = main()
    # A timed-out engine thread must not keep the process alive.
    os._exit(status)
