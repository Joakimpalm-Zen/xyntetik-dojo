import runpy
import unittest
from pathlib import Path

catalog = runpy.run_path(str(Path(__file__).with_name("runner-catalog.py")))["catalog"]


class Catalogue(unittest.TestCase):
    def test_selects_by_stem_and_pins_the_whole_path(self):
        names = [f"Model-Q4-0000{i}-of-00002.gguf" for i in (1, 2)]
        files = [dict(name=name, path="Q4/" + name, repo="o/m", bytes=4) for name in names]
        row = dict(tier="tier1", envelope={"features": ["text"]}, architecture="qwen3", files=files)
        result = {item["spec"]: item for item in catalog([row])}
        self.assertEqual(result["o/m:Model-Q4"]["files"], ["Q4/" + name for name in names])
        self.assertTrue(any(item["architecture"] == "nemochonk" for item in result.values()))
        files[1]["path"] = "other/" + names[1]
        self.assertNotIn("o/m:Model-Q4", {item["spec"] for item in catalog([row])})
