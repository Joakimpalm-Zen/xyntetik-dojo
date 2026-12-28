import importlib.util
import os
from pathlib import Path
import tempfile
import unittest
from unittest.mock import patch

spec = importlib.util.spec_from_file_location('shim', Path(__file__).with_name('dojo-mcp.py'))
shim = importlib.util.module_from_spec(spec)
spec.loader.exec_module(shim)


class BoundaryTests(unittest.TestCase):
    def test_request_shape(self):
        self.assertIn('result', shim.handle({'id': None, 'method': 'ping'}))
        self.assertEqual(shim.handle({'id': 2, 'method': 'initialize', 'params': []})['error']['code'], -32602)
        for bad in [True, 0, '5']:
            with self.assertRaises(ValueError):
                shim.tool_payload('read', {'lines': bad})
        with self.assertRaises(ValueError):
            shim.tool_payload('send', {'type': 'report', 'text': 'also'})

    def test_unrelated_toml_survives(self):
        for key in [r'\e', r'\x61', r'\q', r'\UFFFFFFFF']:
            config = '["key' + key + '"]\nx = 1\n'
            self.assertEqual(shim.without_old_block(config), config)

    def test_failed_hooks_do_not_consume_state(self):
        with tempfile.TemporaryDirectory() as home, patch.dict(os.environ, HOME=home):
            pane = shim.AgyPane('fixture')
            with pane:
                pane.record['question'] = 1
            path = Path(pane.path)
            self.assertEqual(path.parent, Path(home)/'.dojo/run')
            self.assertEqual(path.stat().st_mode & 0o777, 0o600)
            with self.assertRaises(shim.BusError), patch.object(shim, 'post_hook', side_effect=shim.BusError('offline')):
                with pane:
                    pane.record.clear()
                    pane.report({'hook_event_name': 'Stop'})
            with pane, patch.object(shim, 'post_hook') as send:
                self.assertEqual(pane.record['question'], 1)
                pane.report({'hook_event_name': 'Stop', 'prompt': 'a' * (1 << 20)})
                self.assertNotIn('prompt', send.call_args.args[0])
