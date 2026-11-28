"""Host-side USB snapshot safety, without a phone or live backend."""
import hashlib
import json
from pathlib import Path
import tempfile
import unittest
from unittest.mock import patch
from uuid import uuid4
from tools.import_usb_episodes import import_snapshot, copy_wired

class SnapshotTests(unittest.TestCase):
    def setUp(self):
        self.temp=tempfile.TemporaryDirectory()
        self.root=Path(self.temp.name)
        self.owner=uuid4()
        self.origin='https://development.example'
        self.folder=self.root/(hashlib.sha256(self.origin.encode()).hexdigest()[:16]+'-'+str(self.owner))
        self.folder.mkdir()
        (self.root/'upload-queue.json').write_text('[]')
    def tearDown(self): self.temp.cleanup()
    def test_unfinalized_source_is_not_copied_and_local_hide_is_not_backend_delete(self):
        source=self.folder/('continuous-'+str(uuid4()));source.mkdir()
        (source/'session.json').write_text('{"finalized":false}')
        (self.folder/('squeeze-'+str(uuid4())+'.json')).write_text('{"local_hidden":true}')
        with patch('subprocess.Popen') as spawn,patch('subprocess.run') as run:
            import_snapshot(self.root,self.origin,self.owner)
        spawn.assert_not_called()
        self.assertEqual(json.loads(run.call_args.kwargs['input']),{'walks':[],'excluded_squeezes':[]})
    def test_full_only_installation_does_not_require_legacy_queue_file(self):
        (self.root/'upload-queue.json').unlink()
        with patch('subprocess.Popen') as spawn,patch('subprocess.run') as run:
            import_snapshot(self.root,self.origin,self.owner)
        spawn.assert_not_called()
        self.assertEqual(json.loads(run.call_args.kwargs['input'])['walks'],[])
    def test_queue_symlink_is_rejected(self):
        (self.root/'upload-queue.json').unlink()
        (self.root/'upload-queue.json').symlink_to(self.root/'missing.json')
        with self.assertRaises(ValueError): import_snapshot(self.root,self.origin,self.owner)
    def test_source_symlinks_are_rejected_before_backend_mutation(self):
        source=self.folder/('continuous-'+str(uuid4()))
        source.symlink_to(self.root,target_is_directory=True)
        with patch('subprocess.Popen') as spawn,patch('subprocess.run') as run:
            with self.assertRaises(ValueError): import_snapshot(self.root,self.origin,self.owner)
        spawn.assert_not_called();run.assert_not_called()
    def test_owner_symlink_is_rejected(self):
        self.folder.rmdir();self.folder.symlink_to(self.root,target_is_directory=True)
        with self.assertRaises(ValueError): import_snapshot(self.root,self.origin,self.owner)
    def test_wireless_device_cannot_be_used_as_cable_transfer(self):
        listing={'result':{'devices':[{'identifier':'phone','connectionProperties':{'transportType':'localNetwork'}}]}}
        with patch('subprocess.check_output',return_value=json.dumps(listing).encode()),patch('subprocess.run') as copy:
            with self.assertRaises(ValueError): copy_wired('phone',self.root)
        copy.assert_not_called()
