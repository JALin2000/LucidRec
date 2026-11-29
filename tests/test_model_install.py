import importlib.util
import hashlib
import json
from pathlib import Path
import tempfile
import unittest
from unittest.mock import MagicMock, patch
import types
from urllib.error import HTTPError, URLError

spec = importlib.util.spec_from_file_location('manage_model', Path(__file__).parents[1] / 'engine/manage_model.py')
manager = importlib.util.module_from_spec(spec)
spec.loader.exec_module(manager)


class ModelInstallTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.root = Path(self.temp.name)
        self.source = self.root / 'source'; self.source.mkdir()
        self.destination = self.root / 'destination'
        self.files = {'config.json': b'{"model_type":"qwen3_asr"}', 'model.safetensors': b'model fixture' * 100}
        for name, data in self.files.items(): (self.source / name).write_bytes(data)
        self.manifest = {'repository': 'example/model', 'revision': 'pinned', 'directory': 'model', 'files': {
            n: {'size': len(v), 'sha256': hashlib.sha256(v).hexdigest()} for n, v in self.files.items()}}
        self.output = patch.object(manager, 'emit'); self.output.start()

    def tearDown(self):
        self.output.stop(); self.temp.cleanup()

    def test_verified_import_retains_source_and_publishes_all_files(self):
        target = manager.install(self.destination, self.manifest, self.source)
        for name, expected in self.files.items():
            self.assertEqual((target / name).read_bytes(), expected)
            self.assertEqual((self.source / name).read_bytes(), expected)

    def test_corrupt_model_is_never_published(self):
        path = self.source / 'model.safetensors'
        path.write_bytes(b'x' * len(self.files[path.name]))
        with self.assertRaisesRegex(ValueError, 'checksum'):
            manager.install(self.destination, self.manifest, self.source)
        self.assertFalse((self.destination / 'model').exists())

    def test_interrupted_download_resumes_same_stage_then_verifies(self):
        attempts = []
        def snapshot_download(repo, revision, local_dir, allow_patterns, token, endpoint):
            attempts.append(local_dir)
            self.assertEqual((repo, revision, token), ('example/model', 'pinned', False))
            self.assertEqual(endpoint, manager.OFFICIAL_ENDPOINT)
            (local_dir / 'config.json').write_bytes(self.files['config.json'])
            if len(attempts) == 1:
                (local_dir / '.partial').write_bytes(b'partial')
                raise ConnectionError('temporary failure')
            self.assertTrue((local_dir / '.partial').exists())
            (local_dir / 'model.safetensors').write_bytes(self.files['model.safetensors'])
        with patch.dict('sys.modules', {'huggingface_hub': types.SimpleNamespace(snapshot_download=snapshot_download)}):
            with self.assertRaises(ConnectionError): manager.install(self.destination, self.manifest, download_source='official')
            self.assertFalse((self.destination / 'model').exists())
            target = manager.install(self.destination, self.manifest, download_source='official')
        self.assertEqual(attempts[0], attempts[1])
        self.assertEqual((target / 'model.safetensors').read_bytes(), self.files['model.safetensors'])

    def test_auto_probes_official_and_mirror_first_only_for_connectivity_failures(self):
        official, mirror = manager.OFFICIAL_ENDPOINT, manager.CN_MIRROR_ENDPOINT
        with patch.object(manager, 'urlopen') as probe:
            self.assertEqual(manager.choose_endpoints('official', 'example/model'), [official])
            self.assertEqual(manager.choose_endpoints('cn_mirror', 'example/model'), [mirror])
            probe.assert_not_called()
            probe.return_value = MagicMock()
            probe.return_value.__enter__.return_value.status = 200
            self.assertEqual(manager.choose_endpoints('auto', 'example/model'), [official, mirror])
            self.assertEqual(probe.call_args.args[0].full_url, f'{official}/api/models/example/model')
            self.assertEqual(probe.call_args.args[0].method, 'HEAD')
            self.assertEqual(probe.call_args.kwargs['timeout'], 3.0)
            for error, expected in [(TimeoutError(), [mirror, official]), (URLError('DNS'), [mirror, official]),
                                    (HTTPError('', 503, '', {}, None), [mirror, official]),
                                    (HTTPError('', 404, '', {}, None), [official, mirror])]:
                probe.side_effect = error
                self.assertEqual(manager.choose_endpoints('auto', 'example/model'), expected)

    def test_auto_fallback_reuses_stage_and_checks_hashes(self):
        attempts = []
        def download(repo, *, local_dir, endpoint, **kwargs):
            attempts.append((local_dir, endpoint))
            if len(attempts) == 1:
                (local_dir / 'config.json').write_bytes(self.files['config.json'])
                raise ConnectionResetError()
            self.assertEqual((local_dir / 'config.json').read_bytes(), self.files['config.json'])
            (local_dir / 'model.safetensors').write_bytes(b'x' * len(self.files['model.safetensors']))

        with (patch.dict('sys.modules', {'huggingface_hub': types.SimpleNamespace(snapshot_download=download)}),
              patch.object(manager, 'urlopen', side_effect=TimeoutError())):
            with self.assertRaisesRegex(ValueError, 'checksum'):
                manager.install(self.destination, self.manifest)
        stage = self.destination / '.download-model'
        self.assertEqual(attempts, [(stage, manager.CN_MIRROR_ENDPOINT), (stage, manager.OFFICIAL_ENDPOINT)])
        self.assertFalse((self.destination / 'model').exists())
