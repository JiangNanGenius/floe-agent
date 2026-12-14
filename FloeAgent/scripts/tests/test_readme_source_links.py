"""Check the bilingual installation row, demo previews and shared feed."""

import json
from html import unescape
from urllib.parse import parse_qs, urlparse
import re
import unittest
from pathlib import Path

REPOSITORY = Path(__file__).resolve().parents[3]
README_PATHS = [REPOSITORY / "README.md", REPOSITORY / "README.zh-CN.md"]
INSTALL_BADGES = {
    "README.md": ("self-signing.svg", "discord-en.png", "en", "/en"),
    "README.zh-CN.md": ("self-signing-zh.svg", "discord-zh.png", "zh", "/"),
}
SELF_SIGNING_URL = "https://altdirect.app/?url=https%3A%2F%2Fraw.githubusercontent.com%2FJiangNanGenius%2Ffloe-agent%2Fmain%2Ffeather.json"
DOWNLOAD_PAGE_URL = "https://www.floe-agent.com/#download"
SOURCE_URL = "https://raw.githubusercontent.com/JiangNanGenius/floe-agent/main/feather.json"
# GitHub keeps these schemes in rendered Markdown; anything else is removed.
GITHUB_SAFE_SCHEMES = ("http://", "https://", "mailto:")
ANCHOR_RE = re.compile(r'<a\s+[^>]*href="([^"]+)"[^>]*>(.*?)</a>', re.S)
IMG_RE = re.compile(r"<img\s+[^>]*>", re.S)


def anchors(html):
    return [(unescape(href.strip()), re.sub(r"<[^>]+>", "", body).strip())
            for href, body in ANCHOR_RE.findall(html)]


class ReadmeSourceLinkTests(unittest.TestCase):
    def test_install_badges_link_to_the_correct_channels(self):
        for path in README_PATHS:
            with self.subTest(readme=path.name):
                html = path.read_text(encoding="utf-8")
                signing, discord, locale, home = INSTALL_BADGES[path.name]
                expected = {
                    "app-store.svg": "https://apps.apple.com/app/id6801209053",
                    "testflight.svg": f"https://www.floe-agent.com{home}?utm_source=github&utm_medium=referral&utm_campaign=beta_readme_{locale}#beta",
                    signing: SELF_SIGNING_URL,
                    discord: "https://discord.gg/qRJJAV8hzT",
                }
                badges = []
                for href, body in ANCHOR_RE.findall(html):
                    for name in re.findall(r'src="docs/images/install/([^"]+)"', body):
                        badges.append((name, unescape(href)))
                self.assertCountEqual(badges, expected.items())
                for href, _ in anchors(html):
                    self.assertTrue(href.startswith(GITHUB_SAFE_SCHEMES)
                                    or not re.match(r"^[a-zA-Z][a-zA-Z0-9+.-]*:", href),
                                    f"{path.name}: link target uses a scheme GitHub strips: {href}")

    def test_local_images_and_demo_destinations(self):
        for path in README_PATHS:
            with self.subTest(readme=path.name):
                html = path.read_text(encoding="utf-8")
                _, _, locale, home = INSTALL_BADGES[path.name]
                site = "https://www.floe-agent.com" + home.rstrip("/")
                demo = f"{site}/features?utm_source=github&utm_medium=referral&utm_campaign=readme_demo_{locale}#film"
                covers = [unescape(href) for href, body in ANCHOR_RE.findall(html)
                          if f'docs/images/showcase/floe-{locale}.jpg' in body]
                self.assertEqual(covers, [demo])
                self.assertIn(f"{site}/releases?utm_source=github&utm_medium=referral&utm_campaign=readme_{locale}",
                              [href for href, _ in anchors(html)])
                for tag in IMG_RE.findall(html):
                    self.assertRegex(tag, r'alt="[^"]+"')
                    source = re.search(r'src="([^"]+)"', tag).group(1)
                    self.assertTrue(source.startswith("docs/images/"))
                    self.assertTrue((REPOSITORY / source).is_file(), source)

    def test_shared_redirect_selects_exact_source_without_forcing_a_store(self):
        parsed = urlparse(SELF_SIGNING_URL)
        self.assertEqual(parsed.scheme, "https")
        self.assertEqual(parsed.netloc, "altdirect.app")
        self.assertEqual(parse_qs(parsed.query), {"url": [SOURCE_URL]})

    def test_readmes_publish_the_stable_source_url(self):
        for path in README_PATHS:
            with self.subTest(readme=path.name):
                self.assertIn(SOURCE_URL, path.read_text(encoding="utf-8"))

    def test_feed_matches_the_published_source_url_and_is_altstore_compatible(self):
        feed = json.loads((REPOSITORY / "feather.json").read_text(encoding="utf-8"))
        self.assertEqual(feed["sourceURL"], SOURCE_URL)
        self.assertTrue(feed["identifier"])
        self.assertTrue(feed["name"])
        self.assertTrue(feed["apps"], "the feed must publish at least one app")
        for app in feed["apps"]:
            self.assertTrue(app["bundleIdentifier"])
            self.assertTrue(app["versions"], "every app needs a version entry")
            for version in app["versions"]:
                self.assertRegex(version["downloadURL"], r"^https://github\.com/")
                self.assertRegex(version["sha256"], r"^[0-9a-f]{64}$")
                self.assertGreater(version["size"], 0)
                self.assertTrue(version["version"])
                self.assertTrue(version["buildVersion"])

    def test_generator_and_docs_share_the_source_url(self):
        generator = (REPOSITORY / "FloeAgent/scripts/generate_feather_source.py").read_text(encoding="utf-8")
        self.assertIn('SOURCE_URL = f"https://raw.githubusercontent.com/{REPOSITORY}/main/feather.json"',
                      generator)
        docs = (REPOSITORY / "docs/FEATHER_SOURCE.md").read_text(encoding="utf-8")
        self.assertIn(SOURCE_URL, docs)
        for endpoint in ("https://www.floe-agent.com/add/feather", "https://www.floe-agent.com/add/altstore", DOWNLOAD_PAGE_URL):
            self.assertIn(endpoint, docs)


if __name__ == "__main__":
    unittest.main()
