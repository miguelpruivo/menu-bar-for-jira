"""Run with: /usr/bin/python3 -m unittest discover tests"""

import sys
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
sys.path.insert(0, str(ROOT))

import mbfj  # noqa: E402

LANGUAGES = ["en", "pt-PT", "pt-BR", "es", "fr", "de", "it"]


class StringsTests(unittest.TestCase):
    def test_parses_escapes_and_skips_comments(self):
        text = '/* note */\n"a" = "x \\"y\\" z";\n"b.c" = "line\\nbreak";\n// "skip" = "me";\n'
        self.assertEqual(mbfj.parse_strings(text), {"a": 'x "y" z', "b.c": "line\nbreak"})

    def test_fmt_sequential_and_positional(self):
        self.assertEqual(mbfj.fmt("New %@ %@", "Bug", "AB-1"), "New Bug AB-1")
        self.assertEqual(mbfj.fmt("%2$@ / %1$@", "a", "b"), "b / a")

    def test_falls_back_to_english_for_missing_keys(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            (root / "en.lproj").mkdir()
            (root / "en.lproj/Localizable.strings").write_text('"a" = "A";\n"b" = "B";\n')
            (root / "xx.lproj").mkdir()
            (root / "xx.lproj/Localizable.strings").write_text('"a" = "Ä";\n')
            self.assertEqual(mbfj.load_strings("xx", root), {"a": "Ä", "b": "B"})
            self.assertEqual(mbfj.load_strings("missing", root), {"a": "A", "b": "B"})

    def test_every_language_has_every_key_and_same_placeholders(self):
        def table(lang):
            return mbfj.parse_strings((ROOT / f"Localization/{lang}.lproj/Localizable.strings").read_text(encoding="utf-8"))

        english = table("en")
        self.assertTrue(english)
        for lang in LANGUAGES[1:]:
            with self.subTest(lang=lang):
                other = table(lang)
                self.assertEqual(sorted(other), sorted(english))
                for key, value in english.items():
                    count = lambda s: len(mbfj.re.findall(r"%(?:\d+\$)?@", s))  # noqa: E731
                    self.assertEqual(count(other[key]), count(value), key)


class JqlTests(unittest.TestCase):
    def config(self, **overrides):
        return {**mbfj.DEFAULT_CONFIG, **overrides}

    def test_empty_filters_mean_everything(self):
        self.assertEqual(mbfj.config_jql(self.config()), "")

    def test_types_and_people(self):
        cfg = self.config(types=["Bug", 'Odd "name"'], people=[{"accountId": "abc", "name": "A"}], unassigned=True)
        self.assertEqual(
            mbfj.config_jql(cfg),
            'issuetype in ("Bug", "Odd \\"name\\"") AND (assignee in ("abc") OR assignee is EMPTY)',
        )


class SetupTests(unittest.TestCase):
    def test_site_requires_https_email_and_board(self):
        ok = {"site": "https://acme.atlassian.net/", "email": "a@b.c", "board": 1}
        self.assertEqual(mbfj.site(ok), "https://acme.atlassian.net")
        for broken in [{**ok, "site": "http://acme.atlassian.net"}, {**ok, "email": ""}, {**ok, "board": 0}]:
            with self.assertRaises(mbfj.NotSetUp):
                mbfj.site(broken)

    def test_type_icon(self):
        self.assertEqual(mbfj.type_icon("Bug"), "🐞")
        self.assertEqual(mbfj.type_icon("Story"), "🆕")


if __name__ == "__main__":
    unittest.main()
