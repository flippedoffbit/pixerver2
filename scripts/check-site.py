"""Checks the built website: python3 scripts/check-site.py SITE_FOLDER

Every page needs a title, a description and one h1, and every link inside the
site has to lead somewhere, including its #anchor.
"""
import os
import sys
from html.parser import HTMLParser
from urllib.parse import unquote, urljoin, urlparse

ROOT = "https://flippedoffbit.github.io/pixerver2/"


class Page(HTMLParser):
    def __init__(self):
        super().__init__()
        self.links, self.ids, self.h1, self.title, self.description = [], set(), 0, False, False

    def handle_starttag(self, tag, attrs):
        attrs = dict(attrs)
        self.ids.add(attrs.get("id"))
        self.h1 += tag == "h1"
        self.title |= tag == "title"
        self.description |= tag == "meta" and attrs.get("name") == "description"
        for name in ("href", "src"):
            if attrs.get(name):
                self.links.append(attrs[name])


site = sys.argv[1]
pages, problems = {}, []
for folder, _, names in os.walk(site):
    for name in names:
        if name.endswith(".html"):
            path = os.path.relpath(os.path.join(folder, name), site)
            pages[path] = Page()
            with open(os.path.join(site, path), encoding="utf-8") as f:
                pages[path].feed(f.read())

for path, page in pages.items():
    if page.h1 != 1 or not page.title or not page.description:
        problems.append(f"{path}: needs a title, a description and exactly one h1")
    for link in page.links:
        url = urljoin(ROOT + path, link)
        if not url.startswith(ROOT):
            continue
        parts = urlparse(url)
        target = unquote(parts.path)[len(urlparse(ROOT).path):] or "index.html"
        if not os.path.isfile(os.path.join(site, target)):
            problems.append(f"{path}: {link} does not exist")
        elif parts.fragment and target in pages and parts.fragment not in pages[target].ids:
            problems.append(f"{path}: {link} has no such section")
if not os.path.isfile(os.path.join(site, "sitemap.xml")):
    problems.append("sitemap.xml is missing")
print("\n".join(problems) or f"{len(pages)} pages, all links work")
sys.exit(bool(problems) or len(pages) < 7)
