"""Confucius4 text normalisation, run in the tts environment (num2words);
skipped elsewhere."""
import unittest

try:
    import num2words  # noqa: F401
    from dub_stages import c4tts
except ImportError:  # pragma: no cover
    c4tts = None


@unittest.skipIf(c4tts is None, "num2words/numpy not available (tts environment only)")
class Numbers(unittest.TestCase):
    def test_numbers_in_target_language(self):
        # upstream's normaliser would say "three", "twenty", "one thousand, five hundred"
        self.assertEqual(c4tts.normalize(None, "Ich habe 3 Kinder, 20 Euro.", "de"),
                         "Ich habe drei Kinder, zwanzig Euro.")
        self.assertEqual(c4tts.normalize(None, "1.500 Euro, 2,5 Prozent", "de"),
                         "eintausendfünfhundert Euro, zwei Komma fünf Prozent")
        self.assertEqual(c4tts.normalize(None, "Il a 3 chats.", "fr"), "Il a trois chats.")
        self.assertEqual(c4tts.normalize(None, "Kein  Wort ", "de"), "Kein Wort")
        self.assertEqual(c4tts.normalize(None, "Um 7:30 Uhr, 10% Rabatt", "de"),
                         "Um sieben Uhr dreißig, zehn Prozent Rabatt")
        self.assertEqual(c4tts.normalize(None, "Am 3. Mai, 3.5 Meter", "de"), "Am dritte Mai, drei Komma fünf Meter")
        self.assertEqual(c4tts.normalize(None, "1,000,000", "de"), "eine Million")


if __name__ == "__main__":
    unittest.main()
