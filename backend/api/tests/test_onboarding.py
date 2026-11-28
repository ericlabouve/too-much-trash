"""Integration suite: isolated Postgres, real HTTP handlers, in-memory blob adapter."""

import io
import hashlib
import json
import os
import tarfile
import tempfile
import subprocess
import unittest
from concurrent.futures import ThreadPoolExecutor
import multiprocessing
from contextlib import contextmanager
from threading import Event
from pathlib import Path
from unittest.mock import patch
from uuid import UUID, uuid4

from fastapi.testclient import TestClient
from alembic import command
from alembic.config import Config

from app import admin_auth
from app.db import database
from app.main import app
from app.onboarding import digest
from app.invite_words import WORDS, generate_invite_code, normalize_invite_code
from app.enrollment_limit import BUCKET as ENROLL_BUCKET, require_enrollment_permit
from fastapi import HTTPException


def reserve_permit_in_process(_):
    try:
        require_enrollment_permit()
        return 200
    except HTTPException as error:
        return error.status_code


class Body(io.BytesIO):
    def iter_chunks(self, chunk_size):
        while chunk := self.read(chunk_size):
            yield chunk


class Blob:
    def __init__(self):
        self.objects = {}

    def upload_fileobj(self, source, bucket, key, **kwargs):
        self.objects[key] = source.read()

    def delete_object(self, Bucket, Key):
        self.objects.pop(Key, None)

    def get_object(self, Bucket, Key):
        return {"Body": Body(self.objects[Key])}

    def head_object(self, Bucket, Key):
        if Key not in self.objects:
            from botocore.exceptions import ClientError
            raise ClientError({"Error": {"Code": "404"}}, "HeadObject")
        return {"ContentLength": len(self.objects[Key])}


class OnboardingTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        if os.environ.get("TMT_TEST_ISOLATED") != "1":
            raise RuntimeError("Tests truncate tables: use an isolated database and TMT_TEST_ISOLATED=1")
        with database() as connection:
            connection.execute(Path("/sql/init/02-captures.sql").read_text())
        # Alembic records the revision; repeated upgrades must be no-ops.
        for _ in range(2):
            command.upgrade(Config("alembic.ini"), "head")

    def setUp(self):
        with database() as connection:
            connection.execute("TRUNCATE captures, access_tokens, installations, invitations, auth_rate_limits, development_keys CASCADE")
        self.directory = tempfile.TemporaryDirectory()
        self.hash_path = Path(self.directory.name) / "admin.sha256"
        self.hash_path.write_text(digest("test-only-admin"))
        self.hash_patch = patch.object(admin_auth, "HASH_PATH", self.hash_path)
        self.hash_patch.start()
        self.blob = Blob()
        self.blob_patch = patch("app.main.storage", return_value=self.blob)
        self.blob_patch.start()
        self.client = TestClient(app)
        self.admin_headers = {"X-TMT-Admin": "1"}
        self.assertEqual(self.client.post("/api/v1/admin/session", json={"token": "test-only-admin"}).status_code, 204)

    def tearDown(self):
        self.client.close()
        self.blob_patch.stop()
        self.hash_patch.stop()
        self.directory.cleanup()

    def invite(self, **values):
        response = self.client.post("/api/v1/admin/invites", headers=self.admin_headers,
                                    json={"label": "Tester", **values})
        self.assertEqual(response.status_code, 201, response.text)
        self.assertEqual(response.headers["cache-control"], "no-store")
        return response.json()

    def enrolled(self, **values):
        invite = self.invite(**values)
        response = self.client.post("/api/v1/auth/enroll", json={"invite_code": invite["invite_code"]})
        self.assertEqual(response.status_code, 201, response.text)
        return response.json()

    def bearer(self, credentials):
        return {"Authorization": "Bearer " + credentials["access_token"]}

    def test_cleanup_metadata_is_owned_revisioned_and_survives_retry(self):
        owner, other = self.enrolled(), self.enrolled()
        sid = str(uuid4())
        doc = {"id": sid, "revision": 1, "name": "Beach cleanup", "description": "Shoreline",
               "started_at": 100, "started_uptime": 10, "record_route": False, "route": [], "route_notes": []}
        path = f"/api/v1/cleanup-sessions/{sid}"
        headers = self.bearer(owner)
        self.assertEqual(self.client.put(path, headers=headers, json=doc).status_code, 200)
        self.assertEqual(self.client.put(path, headers=headers, json=doc).status_code, 200)
        self.assertEqual(self.client.get(path, headers=self.bearer(other)).status_code, 404)
        self.assertEqual(self.client.get(path).status_code, 401)
        doc["name"] = "Changed without revision"
        self.assertEqual(self.client.put(path, headers=headers, json=doc).status_code, 409)
        doc["revision"] = 2
        doc["record_route"] = True
        doc["marked_location"] = {"latitude": 37, "longitude": -122, "accuracy_m": 5, "altitude_m": 0, "timestamp": 101, "uptime": 11}
        doc["route"] = [doc["marked_location"]]
        self.assertEqual(self.client.put(path, headers=headers, json=doc).status_code, 200)
        self.assertEqual(self.client.get(path, headers=headers).json()["route"], doc["route"])
        doc["revision"] = 3; doc["ended_at"] = 110
        self.assertEqual(self.client.put(path, headers=headers, json=doc).status_code, 200)
        doc["revision"] = 4; doc["ended_at"] = None
        self.assertEqual(self.client.put(path, headers=headers, json=doc).status_code, 409)

    def test_cleanup_rejects_invalid_location_and_session_identity(self):
        headers = self.bearer(self.enrolled())
        sid = str(uuid4()); path = f"/api/v1/cleanup-sessions/{sid}"
        doc = {"id": sid, "revision": 1, "name": "Test", "description": "", "started_at": 100, "started_uptime": 10,
               "marked_location": {"latitude": 91, "longitude": 0, "accuracy_m": 1, "altitude_m": 0, "timestamp": 100, "uptime": 1}}
        self.assertEqual(self.client.put(path, headers=headers, json=doc).status_code, 422)
        doc["marked_location"]["latitude"] = 0; doc["id"] = str(uuid4())
        self.assertEqual(self.client.put(path, headers=headers, json=doc).status_code, 400)

    def source_fixture(self, recording):
        from app.squeeze_references import probe_frames
        with tempfile.TemporaryDirectory() as scratch:
            video=Path(scratch)/"source.mp4"
            subprocess.run(["ffmpeg","-v","error","-nostdin","-f","lavfi","-i","testsrc2=size=96x72:rate=30:duration=8","-an","-c:v","libx264","-threads","1",str(video)],check=True,capture_output=True)
            pts=probe_frames(video); data=video.read_bytes()
        event=uuid4()
        ref={"id":str(event),"recording_id":str(recording),"cleanup_session_id":None,"source":"primary","created_at":1000.0,"press":103.0,"release":104.0,"start":100.0,"end":107.0,"reason":None}
        streams={name:name+".jsonl" for name in ["imu","poses","references","predictions","diagnostics"]}
        manifest={"schema":"tmt-continuous-session-v1","session_id":f"continuous-{recording}","finalized":True,"audio":False,"clock":"system_uptime_seconds","start":100.0,"end":108.0,"created_at":1000.0,"cleanup_session_id":None,"reference_contract_version":1,"squeeze_entries":[ref],"streams":streams,
            "video_parts":[{"file":"part.mp4","first":100.0,"last":100+pts[-1],"frames":len(pts),"frame_timestamps":[100+t for t in pts],"frame_pts":pts,"frame_clock_mapping":"encoded_pts_to_input_uptime_v1"}]}
        payload={name:b"" for name in streams.values()};payload["part.mp4"]=data
        for stream in ["imu","poses"]:
            payload[stream+".jsonl"]=b"".join(json.dumps({"timestamp":t,"stream":stream,"value":1}).encode()+b"\n" for t in [99,100,103,107,108])
        payload["references.jsonl"]=b"".join(json.dumps({"kind":kind,"phase":phase,"source":"primary","callback_uptime":time,"squeeze_id":str(event)}).encode()+b"\n" for kind,phase,time in [("squeeze_reference","press",103),("release_reference","release",104)])
        payload["session.json"]=json.dumps(manifest).encode()
        return event,payload,{n:{"size":len(data),"sha256":hashlib.sha256(data).hexdigest()} for n,data in payload.items()}

    def send_source(self, credentials, recording, payload, files):
        path=f"/api/v1/continuous/{recording}/transfer";headers=self.bearer(credentials)
        response=self.client.post(path,headers=headers,json={"files":files});self.assertEqual(response.status_code,200,response.text)
        for name,data in payload.items():
            for index,offset in enumerate(range(0,len(data),4*1024*1024)):
                response=self.client.put(path+f"/{name}/{index}",headers={**headers,"Content-Type":"application/octet-stream"},content=data[offset:offset+4*1024*1024]);self.assertEqual(response.status_code,200,response.text)
        response=self.client.post(path+"/finish",headers=headers);self.assertEqual(response.status_code,202,response.text)
        return response.json()

    def development_credentials(self):
        created=self.client.post("/api/v1/admin/development-keys",headers=self.admin_headers,json={"label":"Synthetic source test"})
        self.assertEqual(created.status_code,201,created.text)
        response=self.client.post("/api/v1/admin/development-enroll",json={"key":created.json()["key"]})
        self.assertEqual(response.status_code,201,response.text)
        return response.json()

    def test_source_reference_archive_exclusion_and_derived_frame_map(self):
        with patch.dict(os.environ,{"TMT_DEVELOPMENT_KEYS":"true"}):
            credentials=self.development_credentials();headers=self.bearer(credentials);recording=uuid4()
            event,payload,files=self.source_fixture(recording)
            receipt=self.send_source(credentials,recording,payload,files)
            metadata=self.client.get(f"/api/v1/continuous/{recording}/metadata",headers=headers)
            self.assertEqual(metadata.status_code,200,metadata.text)
            self.assertEqual(metadata.json()["bundle_sha256"],receipt["bundle_sha256"])
            self.assertEqual(metadata.json()["squeezes"][0]["reference"]["id"],str(event))
            copied=self.client.get(f"/api/v1/continuous/{recording}/files/part.mp4",headers=headers)
            self.assertEqual(copied.content,payload["part.mp4"])
            self.assertEqual(copied.headers["x-content-sha256"],files["part.mp4"]["sha256"])
            other=self.bearer(self.enrolled())
            self.assertEqual(self.client.get(f"/api/v1/continuous/{recording}/metadata",headers=other).status_code,404)
            self.assertEqual(self.client.get("/api/v1/admin/recordings",headers=self.admin_headers).status_code,200)
            exported=self.client.get(f"/api/v1/squeezes/{event}/files/manifest.json",headers=headers)
            self.assertEqual(exported.status_code,200,exported.text)
            manifest=exported.json()
            self.assertEqual(manifest["video_frame_map"][0]["uptime"],100)
            self.assertEqual(manifest["video_frame_map"][-1]["uptime"],107)
            self.assertEqual(manifest["coverage"]["imu.jsonl"]["count"],3)
            self.assertEqual(self.client.get(f"/api/v1/continuous/{recording}/metadata",headers=headers).json()['exclusion_state_sha256'],metadata.json()['exclusion_state_sha256'])
            self.assertEqual(self.client.delete(f"/api/v1/squeezes/{event}",headers=other).status_code,403)
            original=self.blob.objects.copy()
            for _ in range(2):
                r=self.client.delete(f"/api/v1/squeezes/{event}",headers=headers);self.assertEqual(r.status_code,200,r.text)
            index=self.client.get("/api/v1/squeezes",headers=headers).json()["items"][0]
            self.assertTrue(index["excluded"]);self.assertEqual(index["exclusion_revision"],1)
            self.assertNotEqual(self.client.get(f"/api/v1/continuous/{recording}/metadata",headers=headers).json()['exclusion_state_sha256'],metadata.json()['exclusion_state_sha256'])
            for name,data in payload.items(): self.assertEqual(self.blob.objects[f"continuous/{credentials['installation_id']}/{recording}/files/{name}"],data)
            self.assertFalse(any(k.startswith('derived/') for k in self.blob.objects))
            self.assertEqual(self.client.get(f"/api/v1/squeezes/{event}/files/video.mp4",headers=headers).status_code,404)
            # Idempotent source replay cannot re-create a deleted event view.
            self.send_source(credentials,recording,payload,files)
            self.assertTrue(self.client.get("/api/v1/squeezes",headers=headers).json()["items"][0]["excluded"])

    def test_source_parent_delete_preserves_independent_verified_clips(self):
        from app.continuous_transfer import delete_full_now
        with patch.dict(os.environ,{"TMT_DEVELOPMENT_KEYS":"true"}):
            credentials=self.development_credentials();headers=self.bearer(credentials);recording=uuid4()
            event,payload,files=self.source_fixture(recording)
            self.send_source(credentials,recording,payload,files)
            # Preservation happens before the source tombstone and any original deletion.
            result=delete_full_now(recording,{"id":UUID(credentials["installation_id"])})
            self.assertTrue(result["deleted"])
            self.assertFalse(any(k.startswith('continuous/') for k in self.blob.objects))
            self.assertTrue(any(k.startswith('derived/') for k in self.blob.objects))
            response=self.client.get(f"/api/v1/squeezes/{event}/files/manifest.json",headers=headers)
            self.assertEqual(response.status_code,200,response.text)
            video=self.client.get(f"/api/v1/squeezes/{event}/files/video.mp4",headers=headers)
            self.assertEqual(video.status_code,200)
            self.assertEqual(hashlib.sha256(video.content).hexdigest(),video.headers['x-content-sha256'])
            owner=credentials['installation_id']
            admin_video=self.client.get(f"/api/v1/admin/squeezes/{owner}/{event}/files/video.mp4",headers=self.admin_headers)
            self.assertEqual(admin_video.status_code,200,admin_video.text[:200])
            self.assertEqual(admin_video.content,video.content)
            tombstones=self.client.get('/api/v1/admin/recording-deletions',headers=self.admin_headers).json()['items']
            self.assertEqual(tombstones[0]['recording_id'],str(recording))
            with TestClient(app) as unauthenticated:
                self.assertEqual(unauthenticated.get(f"/api/v1/admin/squeezes/{owner}/{event}/files/video.mp4",headers=headers).status_code,401)
            self.assertEqual(self.client.delete(f"/api/v1/continuous/{recording}",headers=headers).status_code,200)

    def test_source_parent_delete_failure_retains_source_and_returns_pending(self):
        from app.continuous_transfer import delete_full_now
        with patch.dict(os.environ,{"TMT_DEVELOPMENT_KEYS":"true"}):
            credentials=self.development_credentials();headers=self.bearer(credentials);recording=uuid4()
            event,payload,files=self.source_fixture(recording)
            self.send_source(credentials,recording,payload,files)
            original=self.blob.objects.copy()
            with patch('app.continuous_transfer.schedule_parent_deletion') as schedule:
                response=self.client.delete(f"/api/v1/continuous/{recording}",headers=headers)
                self.assertEqual(response.status_code,202,response.text);schedule.assert_called_once()
            with patch('app.squeeze_references.materialize',side_effect=RuntimeError('synthetic preservation failure')):
                with self.assertRaises(RuntimeError): delete_full_now(recording,{"id":UUID(credentials['installation_id'])})
            self.assertEqual(self.blob.objects,original)
            self.assertEqual(self.client.get(f"/api/v1/continuous/{recording}/metadata",headers=headers).status_code,200)
            with database() as c:
                self.assertIsNone(c.execute("SELECT 1 FROM continuous_deletions WHERE recording_id=%s",(recording,)).fetchone())

    def test_async_parent_delete_poll_stays_responsive_and_failure_keeps_source(self):
        import time
        from app import continuous_transfer as transfer
        with patch.dict(os.environ,{"TMT_DEVELOPMENT_KEYS":"true"}):
            credentials=self.development_credentials();headers=self.bearer(credentials);recording=uuid4()
            _,payload,files=self.source_fixture(recording)
            self.send_source(credentials,recording,payload,files)
            entered,released=Event(),Event()
            def blocked(*args):
                entered.set()
                if not released.wait(10): raise TimeoutError("test release")
                raise RuntimeError("synthetic preservation failure")
            with patch('app.squeeze_references.materialize',side_effect=blocked):
                try:
                    self.assertEqual(self.client.delete(f"/api/v1/continuous/{recording}",headers=headers).status_code,202)
                    self.assertTrue(entered.wait(5))
                    before=time.monotonic()
                    self.assertEqual(self.client.delete(f"/api/v1/continuous/{recording}",headers=headers).status_code,202)
                    self.assertLess(time.monotonic()-before,1)
                finally:
                    released.set()
                    deadline=time.monotonic()+10
                    while time.monotonic()<deadline:
                        with transfer._delete_lock: running=any(id==recording for _,id in transfer._delete_jobs)
                        if not running: break
                        time.sleep(.01)
                    self.assertFalse(running,"Deletion worker must finish before fixture teardown")
            response=self.client.delete(f"/api/v1/continuous/{recording}",headers=headers)
            self.assertEqual(response.status_code,409,response.text)
            self.assertEqual(response.json()['detail']['code'],'source_preservation_failed')
            self.assertEqual(self.client.get(f"/api/v1/continuous/{recording}/metadata",headers=headers).status_code,200)

    def test_usb_full_source_resume_context_and_exclusions_match_wifi(self):
        from tools.import_usb_episodes import import_continuous,import_context
        with patch.dict(os.environ,{"TMT_DEVELOPMENT_KEYS":"true"}):
            credentials=self.development_credentials();headers=self.bearer(credentials);installation=UUID(credentials['installation_id']);recording=uuid4()
            event,payload,files=self.source_fixture(recording)
            path=f"/api/v1/continuous/{recording}/transfer"
            self.assertEqual(self.client.post(path,headers=headers,json={"files":files}).status_code,200)
            self.assertEqual(self.client.put(path+'/imu.jsonl/0',headers={**headers,'Content-Type':'application/octet-stream'},content=payload['imu.jsonl']).status_code,200)
            bundle=io.BytesIO()
            with tarfile.open(fileobj=bundle,mode='w') as archive:
                for name in ['session.json']+sorted(n for n in payload if n!='session.json'):
                    entry=tarfile.TarInfo(name);entry.size=len(payload[name]);archive.addfile(entry,io.BytesIO(payload[name]))
            for _ in range(2):
                with patch('sys.stdin',io.TextIOWrapper(io.BytesIO(bundle.getvalue()))): import_continuous(installation,recording)
            self.assertEqual(self.client.post(path,headers=headers,json={'files':files}).json()['complete'],True)
            self.assertEqual(self.client.get('/api/v1/auth/me',headers=headers).json()['used_uploads'],1)
            sid=str(uuid4())
            walk={'id':sid,'revision':1,'name':'Synthetic walk','description':'','started_at':1,'started_uptime':1,'acknowledged_revision':0}
            data=json.dumps({'walks':[walk],'excluded_squeezes':[str(event)]}).encode()
            for _ in range(2):
                with patch('sys.stdin',io.TextIOWrapper(io.BytesIO(data))): import_context(installation)
            self.assertEqual(self.client.get(f'/api/v1/cleanup-sessions/{sid}',headers=headers).json()['name'],'Synthetic walk')
            self.assertTrue(self.client.get('/api/v1/squeezes',headers=headers).json()['items'][0]['excluded'])
            self.assertEqual(self.client.get(f'/api/v1/continuous/{recording}/files/part.mp4',headers=headers).content,payload['part.mp4'])

    def continuous_fixture(self, recording):
        streams = {n: n + ".jsonl" for n in ["imu", "poses", "references", "predictions", "diagnostics"]}
        manifest = {"schema": "tmt-continuous-session-v1", "session_id": f"continuous-{recording}", "finalized": True,
                    "audio": False, "start": 10.0, "end": 14.0, "video_parts": [{"file": "part.mp4"}], "streams": streams}
        payload = {n: b"" for n in streams.values()}
        payload["part.mp4"] = b"sample-video-bytes"
        payload["session.json"] = json.dumps(manifest).encode()
        files = {n: {"size": len(v), "sha256": hashlib.sha256(v).hexdigest()} for n, v in payload.items()}
        return payload, files

    def test_continuous_resume_ownership_checksum_and_exactly_once_quota(self):
        credentials = self.enrolled(quota_bytes=10_000, quota_uploads=2)
        headers = self.bearer(credentials)
        recording = uuid4()
        path = f"/api/v1/continuous/{recording}/transfer"
        payload, files = self.continuous_fixture(recording)
        r = self.client.post(path, headers=headers, json={"files": files})
        self.assertEqual(r.status_code, 200, r.text)
        self.assertFalse(r.json()["complete"])
        self.assertEqual(self.client.post(path + "/finish", headers=headers).status_code, 409)
        # Native retries only missing chunks after interruption/relaunch.
        for name, data in payload.items():
            if not data: continue
            h = {**headers, "Content-Type": "application/octet-stream"}
            self.assertEqual(self.client.put(path + f"/{name}/0", headers=h, content=data).status_code, 200)
        resumed = self.client.post(path, headers=headers, json={"files": files}).json()
        self.assertEqual(resumed["chunks"]["part.mp4"], [0])
        other = self.enrolled()
        self.assertEqual(self.client.post(path + "/finish", headers=self.bearer(other)).status_code, 404)
        corrupt = next(k for k in self.blob.objects if "part.mp4/chunks" in k)
        original = self.blob.objects[corrupt]
        self.blob.objects[corrupt] = b"corrupt"
        self.assertEqual(self.client.post(path + "/finish", headers=headers).status_code, 409)
        self.blob.objects[corrupt] = original
        for _ in range(2):
            final = self.client.post(path + "/finish", headers=headers)
            self.assertEqual(final.status_code, 202, final.text)
            self.assertTrue(final.json()["complete"])
        me = self.client.get("/api/v1/auth/me", headers=headers).json()
        self.assertEqual(me["used_uploads"], 1)
        self.assertEqual(me["used_bytes"], sum(len(v) for v in payload.values()))
        for name, data in payload.items():
            self.assertEqual(self.blob.objects[f"continuous/{credentials['installation_id']}/{recording}/files/{name}"], data)
        from app.continuous_transfer import sweep_staging
        sweep_staging()
        self.assertFalse(any("/chunks/" in k for k in self.blob.objects))
        self.assertTrue(self.client.post(path, headers=headers, json={"files": files}).json()["complete"])
        self.assertEqual(self.client.post(path + "/finish", headers=headers).status_code, 202)
        files["part.mp4"]["sha256"] = "f" * 64
        self.assertEqual(self.client.post(path, headers=headers, json={"files": files}).status_code, 409)

    def test_continuous_developer_delete_is_owned_retryable_and_preserves_clips(self):
        with patch.dict(os.environ, {"TMT_DEVELOPMENT_KEYS": "true"}):
            def developer():
                key = self.client.post("/api/v1/admin/development-keys", headers=self.admin_headers, json={"label": "Test"}).json()["key"]
                return self.client.post("/api/v1/admin/development-enroll", json={"key": key}).json()
            credentials, other = developer(), developer()
            headers = self.bearer(credentials)
            recording = uuid4()
            path = f"/api/v1/continuous/{recording}/transfer"
            payload, files = self.continuous_fixture(recording)
            self.assertEqual(self.client.post(path, headers=headers, json={"files": files}).status_code, 200)
            for name, data in payload.items():
                if data:
                    self.assertEqual(self.client.put(path+f"/{name}/0", headers={**headers,"Content-Type":"application/octet-stream"}, content=data).status_code,200)
            self.assertEqual(self.client.post(path+"/finish", headers=headers).status_code,202)
            delete = f"/api/v1/continuous/{recording}"
            self.assertEqual(self.client.delete(delete, headers=self.bearer(other)).status_code,404)
            self.assertEqual(self.client.delete(delete, headers=self.bearer(self.enrolled())).status_code,403)
            with database() as c:
                capture = uuid4()
                c.execute("INSERT INTO captures(id,installation_id,filename,content_type,media_kind,original_key,size_bytes) VALUES(%s,%s,'clip.mp4','video/mp4','video','keep-clip',1)", (capture, credentials["installation_id"]))
            self.blob.objects["keep-clip"] = b"keep"
            with patch.object(self.blob, "delete_object", side_effect=RuntimeError("temporary blob outage")):
                with self.assertRaises(RuntimeError):
                    self.client.delete(delete, headers=headers)
            # The committed tombstone blocks resurrection before blob cleanup succeeds.
            self.assertEqual(self.client.post(path, headers=headers, json={"files": files}).status_code,409)
            self.assertEqual(self.client.post(path+"/finish", headers=headers).status_code,409)
            self.assertEqual(self.client.put(path+"/part.mp4/0", headers={**headers,"Content-Type":"application/octet-stream"}, content=payload["part.mp4"]).status_code,409)
            for _ in range(2):
                r = self.client.delete(delete, headers=headers)
                self.assertEqual(r.status_code,200,r.text)
                self.assertEqual(r.json(), {"recording_id":str(recording),"deleted":True})
            self.assertFalse(any(f"/{recording}/" in k for k in self.blob.objects))
            self.assertEqual(self.blob.objects["keep-clip"],b"keep")
            with database() as c:
                self.assertIsNotNone(c.execute("SELECT id FROM captures WHERE id=%s",(capture,)).fetchone())
                self.assertIsNone(c.execute("SELECT pending_keys FROM continuous_deletions WHERE recording_id=%s",(recording,)).fetchone()["pending_keys"])

    def test_continuous_reservation_and_path_rejection(self):
        credentials = self.enrolled(quota_bytes=10_000, quota_uploads=1)
        headers = self.bearer(credentials)
        recording = uuid4()
        _, files = self.continuous_fixture(recording)
        path = f"/api/v1/continuous/{recording}/transfer"
        files["../outside.mp4"] = files.pop("part.mp4")
        self.assertEqual(self.client.post(path, headers=headers, json={"files": files}).status_code, 400)
        _, files = self.continuous_fixture(recording)
        self.assertEqual(self.client.post(path, headers=headers, json={"files": files}).status_code, 200)
        self.assertEqual(self.client.post(f"/api/v1/continuous/{uuid4()}/transfer", headers=headers, json={"files": files}).status_code, 429)

    def test_continuous_expired_reservation_can_restart_without_losing_committed_recordings(self):
        from app.continuous_transfer import sweep_staging
        credentials = self.enrolled(quota_bytes=10_000, quota_uploads=1)
        headers = self.bearer(credentials)
        recording = uuid4()
        payload, files = self.continuous_fixture(recording)
        path = f"/api/v1/continuous/{recording}/transfer"
        self.assertEqual(self.client.post(path, headers=headers, json={"files": files}).status_code, 200)
        h = {**headers, "Content-Type": "application/octet-stream"}
        self.assertEqual(self.client.put(path + "/part.mp4/0", headers=h, content=payload["part.mp4"]).status_code, 200)
        with database() as c:
            c.execute("UPDATE continuous_recordings SET expires_at=now()-interval '1 second'")
        sweep_staging()
        self.assertFalse(self.blob.objects)
        self.assertEqual(self.client.post(path, headers=headers, json={"files": files}).status_code, 200)

    def test_admin_can_edit_invite_and_active_collector_quotas(self):
        invite = self.invite(quota_bytes=1, quota_uploads=1)
        limits = {"quota_bytes": 64, "quota_uploads": 2}
        invite_path = f"/api/v1/admin/invites/{invite['id']}/quota"
        self.assertEqual(self.client.post(invite_path, json=limits).status_code, 403)
        self.assertEqual(self.client.post(invite_path, headers=self.admin_headers, json=limits).status_code, 204)
        credentials = self.client.post("/api/v1/auth/enroll", json={"invite_code": invite["invite_code"]}).json()
        headers = self.bearer(credentials)
        self.assertEqual(self.client.get("/api/v1/auth/me", headers=headers).json()["quota_bytes"], 64)
        self.assertEqual(self.client.post(invite_path, headers=self.admin_headers, json=limits).status_code, 404)
        installation_path = f"/api/v1/admin/installations/{credentials['installation_id']}/quota"
        self.assertEqual(self.client.post(installation_path, headers=self.admin_headers, json={"quota_bytes": 128, "quota_uploads": 3}).status_code, 204)
        self.assertEqual(self.client.get("/api/v1/auth/me", headers=headers).json()["quota_uploads"], 3)

    def test_development_video_delete_is_scoped_and_resumable(self):
        from app.video_deletion import sweep_deletions

        regular, episode = self.enrolled(), uuid4()
        path = f"/api/v1/media/by-client/{episode}"
        transfer = f"/api/v1/episodes/{episode}/transfer"
        manifest = {"schema_version": 1, "episode_id": str(episode), "complete": False,
                    "timing": {"start": 7, "press": 10, "release": 12, "end": 15},
                    "files": {"video": "video.mp4", "imu": "imu.jsonl", "poses": "poses.jsonl"}, "sensor_metadata": {}}
        payloads = {"video": b"video", "imu": b"imu", "poses": b"poses", "manifest": json.dumps(manifest).encode()}
        descriptors = {name: {"size": len(data), "sha256": hashlib.sha256(data).hexdigest()} for name, data in payloads.items()}
        with patch.dict(os.environ, {"TMT_DEVELOPMENT_KEYS": "true"}):
            key = self.client.post("/api/v1/admin/development-keys", headers=self.admin_headers,
                                   json={"label": "Deletion test"}).json()["key"]
            dev, stranger = (self.client.post("/api/v1/admin/development-enroll", json={"key": key}).json() for _ in range(2))
            headers, other = self.bearer(dev), self.bearer(stranger)
            self.assertEqual(self.client.get("/api/v1/auth/me", headers=headers).json()["development_video_delete_version"], 1)
            self.assertIsNone(self.client.get("/api/v1/auth/me", headers=self.bearer(regular)).json()["development_video_delete_version"])
            self.assertEqual(self.client.post(transfer, headers=headers, json={"files": descriptors}).status_code, 200)
            binary = {**headers, "Content-Type": "application/octet-stream"}
            for name, data in payloads.items():
                self.assertEqual(self.client.put(f"{transfer}/{name}/0", headers=binary, content=data).status_code, 200)
            uploaded = self.client.post(transfer + "/finish", headers=headers)
            self.assertEqual(uploaded.status_code, 202, uploaded.text)
            capture = uploaded.json()["id"]
            self.assertEqual(self.client.delete(path).status_code, 401)
            self.assertEqual(self.client.delete(path, headers=self.bearer(regular)).status_code, 403)
            self.assertEqual(self.client.delete(path, headers=other).status_code, 404)
            with database() as connection:
                connection.execute("UPDATE captures SET status='processing' WHERE id=%s", (capture,))
            self.assertEqual(self.client.delete(path, headers=headers).json()["detail"]["code"], "capture_processing")
            poster = f"processed/{capture}/poster.jpg"
            self.blob.objects[poster] = b"test poster"
            with database() as connection:
                connection.execute("UPDATE captures SET status='completed', processed_key=%s WHERE id=%s", (poster, capture))

            actual_delete = self.blob.delete_object

            def fail_after_first_object(Bucket, Key):
                if Key == poster:
                    raise HTTPException(503)
                return actual_delete(Bucket=Bucket, Key=Key)

            with patch.object(self.blob, "delete_object", side_effect=fail_after_first_object):
                self.assertEqual(self.client.delete(path, headers=headers).status_code, 503)
            self.assertEqual(self.client.get(path, headers=headers).status_code, 404)
            self.assertIn(poster, self.blob.objects)
            self.assertEqual(self.client.post(transfer, headers=headers, json={"files": descriptors}).json()["detail"]["code"], "capture_deleted")
            self.assertEqual(self.client.put(transfer + "/video/0", headers=binary, content=payloads["video"]).status_code, 409)
            self.assertEqual(self.client.post(transfer + "/finish", headers=headers).status_code, 409)
            sweep_deletions()
            self.assertEqual(self.client.delete(path, headers=headers).json(), {"client_capture_id": str(episode), "deleted": True})
            self.assertFalse(self.blob.objects)
            self.assertEqual(self.keyed_upload(dev, episode).status_code, 409)
            self.assertEqual(self.client.get("/api/v1/auth/me", headers=headers).json()["used_uploads"], 1)
        with patch.dict(os.environ, {"TMT_DEVELOPMENT_KEYS": "false"}):
            self.assertEqual(self.client.delete(path, headers=headers).status_code, 404)

    def test_usb_import_resumes_phone_transfer_with_unlimited_development_quota(self):
        from tools.import_usb_episodes import FILES, import_episode

        with patch.dict(os.environ, {"TMT_DEVELOPMENT_KEYS": "true"}):
            key = self.client.post("/api/v1/admin/development-keys", headers=self.admin_headers,
                                   json={"label": "Wired test"}).json()["key"]
            credentials = self.client.post("/api/v1/admin/development-enroll", json={"key": key}).json()
            installation = UUID(credentials["installation_id"])
            with database() as connection:
                connection.execute("UPDATE installations SET quota_bytes=1, quota_uploads=1, used_uploads=1 WHERE id=%s", (installation,))
            episode = uuid4()
            manifest = {"schema_version": 1, "episode_id": str(episode), "complete": False,
                        "timing": {"start": 7, "press": 10, "release": 12, "end": 15},
                        "files": {name: filename for name, filename in FILES.items() if name != "manifest"},
                        "sensor_metadata": {}}
            chunk_size = 4 * 1024 * 1024
            payloads = {"video": b"v" * chunk_size + b"last", "imu": b"imu", "poses": b"poses",
                        "manifest": json.dumps(manifest).encode()}
            descriptors = {name: {"size": len(data), "sha256": hashlib.sha256(data).hexdigest()}
                           for name, data in payloads.items()}
            path = f"/api/v1/episodes/{episode}/transfer"
            headers = self.bearer(credentials)
            phone_headers = {**headers, "X-TMT-Chunk-Size": str(chunk_size)}
            started = self.client.post(path, headers=phone_headers, json={"files": descriptors})
            self.assertEqual(started.json()["chunk_size"], chunk_size)
            first_chunk = self.client.put(path + "/video/0",
                                          headers={**phone_headers, "Content-Type": "application/octet-stream"},
                                          content=payloads["video"][:chunk_size])
            self.assertEqual(first_chunk.status_code, 200, first_chunk.text)
            bundle = io.BytesIO()
            with tarfile.open(fileobj=bundle, mode="w") as archive:
                for name, filename in FILES.items():
                    data = payloads[name]
                    entry = tarfile.TarInfo(filename)
                    entry.size = len(data)
                    archive.addfile(entry, io.BytesIO(data))
            for _ in range(2):
                bundle.seek(0)
                with patch("sys.stdin", io.TextIOWrapper(io.BytesIO(bundle.getvalue()))):
                    import_episode(installation, episode)
            self.assertEqual(self.client.get("/api/v1/auth/me", headers=headers).json()["used_uploads"], 2)
            self.assertEqual(self.client.get(f"/api/v1/episodes/{episode}/files/video", headers=headers).content, payloads["video"])

    def test_development_key_is_scoped_audited_and_revocable(self):
        regular = self.enrolled()
        self.assertFalse(self.client.get("/api/v1/auth/me", headers=self.bearer(regular)).json()["development_session"])
        with patch.dict(os.environ, {"TMT_DEVELOPMENT_KEYS": "true"}):
            created = self.client.post("/api/v1/admin/development-keys", headers=self.admin_headers, json={"label": "Test phone"})
            self.assertEqual(created.status_code, 201)
            key, key_id = created.json()["key"], created.json()["id"]
            listing = self.client.get("/api/v1/admin/development-keys").json()
            self.assertNotIn(key, str(listing))
            self.assertEqual(self.client.post("/api/v1/admin/development-enroll", json={"key": "invalid"}).status_code, 401)
            enrolled = self.client.post("/api/v1/admin/development-enroll", json={"key": key})
            self.assertEqual(enrolled.status_code, 201)
            installation_id = enrolled.json()["installation_id"]
            self.assertEqual(self.client.get("/api/v1/auth/me", headers=self.bearer(enrolled.json())).status_code, 200)
            self.assertTrue(self.client.get("/api/v1/auth/me", headers=self.bearer(enrolled.json())).json()["development_session"])
            row = next(x for x in self.client.get("/api/v1/admin/installations").json() if x["id"] == installation_id)
            self.assertEqual(row["development_key_id"], key_id)
            self.assertEqual(self.client.get("/api/v1/admin/development-keys").json()[0]["installation_count"], 1)
            self.assertEqual(self.client.post(f"/api/v1/admin/development-keys/{key_id}/revoke", headers=self.admin_headers).status_code, 204)
            self.assertEqual(self.client.post("/api/v1/admin/development-enroll", json={"key": key}).status_code, 401)
            self.assertEqual(self.client.get("/api/v1/auth/me", headers=self.bearer(enrolled.json())).status_code, 200)
        with patch.dict(os.environ, {"TMT_DEVELOPMENT_KEYS": "false"}):
            self.assertEqual(self.client.post("/api/v1/admin/development-enroll", json={"key": key}).status_code, 404)

    def test_episode_upload_is_atomic_owned_and_idempotent(self):
        owner = self.enrolled()
        other = self.enrolled()
        episode = uuid4()
        manifest = {"schema_version": 1, "episode_id": str(episode), "complete": True,
                    "timing": {"start": 7, "press": 10, "release": 12, "end": 15},
                    "files": {"video": "video.mp4", "imu": "imu.jsonl", "poses": "poses.jsonl"},
                    "sensor_metadata": {"clock": "test"}}
        def files(video=b"test video"):
            return {"video": ("video.mp4", video, "video/mp4"),
                    "imu": ("imu.jsonl", b'{"timestamp":10}\n', "application/x-ndjson"),
                    "poses": ("poses.jsonl", b'{"timestamp":10}\n', "application/x-ndjson"),
                    "manifest": ("manifest.json", json.dumps(manifest).encode(), "application/json")}
        headers = {**self.bearer(owner), "Idempotency-Key": str(episode)}
        response = self.client.post("/api/v1/episodes", headers=headers, files=files())
        self.assertEqual(response.status_code, 202, response.text)
        self.assertEqual(len(response.json()["episode_bundle_sha256"]), 64)
        self.assertEqual(self.client.post("/api/v1/episodes", headers=headers, files=files()).json()["id"], response.json()["id"])
        self.assertEqual(self.client.post("/api/v1/episodes", headers=headers, files=files(b"different")).status_code, 409)
        for name in ("video", "imu", "poses", "manifest"):
            path = f"/api/v1/episodes/{episode}/files/{name}"
            self.assertEqual(self.client.get(path, headers=self.bearer(owner)).status_code, 200)
            self.assertEqual(self.client.get(path, headers=self.bearer(other)).status_code, 404)
        self.assertEqual(self.client.get("/api/v1/auth/me", headers=self.bearer(owner)).json()["used_uploads"], 1)
        manifest["timing"]["start"] = 9
        bad_episode = uuid4()
        manifest["episode_id"] = str(bad_episode)
        self.assertEqual(self.client.post("/api/v1/episodes", headers={**self.bearer(owner), "Idempotency-Key": str(bad_episode)}, files=files()).status_code, 400)

    def test_resumable_episode_survives_lost_ack_and_enforces_ownership(self):
        owner, stranger = self.enrolled(), self.enrolled()
        episode = uuid4()
        manifest = {"schema_version": 1, "episode_id": str(episode), "complete": True,
                    "timing": {"start": 7, "press": 10, "release": 12, "end": 15},
                    "files": {"video": "video.mp4", "imu": "imu.jsonl", "poses": "poses.jsonl"}, "sensor_metadata": {}}
        files = {"video": b"video", "imu": b"imu", "poses": b"poses", "manifest": json.dumps(manifest).encode()}
        descriptor = {name: {"size": len(data), "sha256": hashlib.sha256(data).hexdigest()} for name, data in files.items()}
        path = f"/api/v1/episodes/{episode}/transfer"
        token, other = self.bearer(owner), self.bearer(stranger)
        started = self.client.post(path, headers=token, json={"files": descriptor})
        self.assertEqual(started.status_code, 200, started.text)
        self.assertFalse(started.json()["complete"])
        self.assertEqual(self.client.post(path + "/finish", headers=token).status_code, 409)
        for name, data in files.items():
            chunk_path = f"{path}/{name}/0"
            self.assertEqual(self.client.put(chunk_path, headers={**other, "Content-Type": "application/octet-stream"}, content=data).status_code, 404)
            accepted = self.client.put(chunk_path, headers={**token, "Content-Type": "application/octet-stream"}, content=data)
            self.assertEqual(accepted.status_code, 200, accepted.text)
            self.assertEqual(self.client.put(chunk_path, headers={**token, "Content-Type": "application/octet-stream"}, content=data).status_code, 200)
            changed = bytes([data[0] ^ 1]) + data[1:]
            self.assertEqual(self.client.put(chunk_path, headers={**token, "Content-Type": "application/octet-stream"}, content=changed).status_code, 409)
        resumed = self.client.post(path, headers=token, json={"files": descriptor}).json()
        self.assertTrue(all(resumed["chunks"][name] == [0] for name in files))
        finished = self.client.post(path + "/finish", headers=token)
        self.assertEqual(finished.status_code, 202, finished.text)
        self.assertEqual(self.client.post(path + "/finish", headers=token).json()["id"], finished.json()["id"])
        self.assertTrue(self.client.post(path, headers=token, json={"files": descriptor}).json()["complete"])
        for name, data in files.items():
            self.assertEqual(self.client.get(f"/api/v1/episodes/{episode}/files/{name}", headers=token).content, data)
        self.assertEqual(self.client.get("/api/v1/auth/me", headers=token).json()["used_uploads"], 1)

    def test_resumable_reserves_quota_and_expired_staging_is_removed(self):
        credentials = self.enrolled(quota_bytes=40, quota_uploads=1)
        headers = self.bearer(credentials)
        episode = uuid4()
        path = f"/api/v1/episodes/{episode}/transfer"
        files = {name: {"size": 2, "sha256": hashlib.sha256(b"ab").hexdigest()} for name in ("video", "imu", "poses", "manifest")}
        self.assertEqual(self.client.post(path, headers=headers, json={"files": files}).status_code, 200)
        self.assertEqual(self.client.post(f"/api/v1/episodes/{uuid4()}/transfer", headers=headers, json={"files": files}).status_code, 429)
        self.assertEqual(self.client.post("/api/v1/media", headers=headers, files={"file": ("a.mp4", b"a", "video/mp4")}).status_code, 429)
        self.assertEqual(self.client.put(path + "/video/0", headers={**headers, "Content-Type": "application/octet-stream"}, content=b"ab").status_code, 200)
        self.assertTrue(any(key.startswith("episode-staging/") for key in self.blob.objects))
        with database() as connection:
            connection.execute("UPDATE episode_transfers SET expires_at=now()-interval '1 second'")
        second = f"/api/v1/episodes/{uuid4()}/transfer"
        self.assertEqual(self.client.post(second, headers=headers, json={"files": files}).status_code, 200)
        self.assertFalse(any(key.startswith("episode-staging/") for key in self.blob.objects))
        self.assertEqual(self.client.delete(second, headers=headers).status_code, 204)

    def test_resumable_partial_file_and_corrupt_staging(self):
        owner, episode = self.enrolled(), uuid4()
        headers = self.bearer(owner)
        manifest = {"schema_version": 1, "episode_id": str(episode), "complete": False,
                    "timing": {"start": 7, "press": 10, "release": 12, "end": 15},
                    "files": {"video": "video.mp4", "imu": "imu.jsonl", "poses": "poses.jsonl"}, "sensor_metadata": {}}
        payloads = {"video": b"v" * (1024 * 1024 + 5), "imu": b"a", "poses": b"p", "manifest": json.dumps(manifest).encode()}
        files = {name: {"size": len(data), "sha256": hashlib.sha256(data).hexdigest()} for name, data in payloads.items()}
        path = f"/api/v1/episodes/{episode}/transfer"
        self.assertEqual(self.client.post(path, headers=headers, json={"files": files}).status_code, 200)
        put = lambda name, index, data: self.client.put(f"{path}/{name}/{index}", headers={**headers, "Content-Type": "application/octet-stream"}, content=data)
        self.assertEqual(put("video", 0, payloads["video"][:1024 * 1024]).status_code, 200)
        resumed = self.client.post(path, headers={**headers, "X-TMT-Chunk-Size": "4194304"}, json={"files": files}).json()
        self.assertEqual(resumed["chunk_size"], 1024 * 1024)
        self.assertEqual(resumed["chunks"]["video"], [0])
        self.assertEqual(put("video", 1, payloads["video"][1024 * 1024:]).status_code, 200)
        for name in ("imu", "poses", "manifest"):
            self.assertEqual(put(name, 0, payloads[name]).status_code, 200)
        video_key = next(key for key in self.blob.objects if key.endswith("/video/00000001"))
        self.blob.objects[video_key] = b"bad!!"
        failed = self.client.post(path + "/finish", headers=headers)
        self.assertEqual(failed.status_code, 409)
        self.assertEqual(failed.json()["detail"]["code"], "transfer_corrupt")
        self.assertEqual(self.client.get("/api/v1/auth/me", headers=headers).json()["used_uploads"], 0)
        del self.blob.objects[video_key]
        resumed = self.client.post(path, headers=headers, json={"files": files})
        self.assertEqual(resumed.json()["chunks"]["video"], [0])
        self.assertEqual(put("video", 1, payloads["video"][1024 * 1024:]).status_code, 200)
        self.assertEqual(self.client.post(path + "/finish", headers=headers).status_code, 202)

    def test_resumable_chunk_size_is_negotiated_and_frozen(self):
        size = 4 * 1024 * 1024
        owner, episode = self.enrolled(quota_bytes=2 * size), uuid4()
        headers = self.bearer(owner)
        requested = {**headers, "X-TMT-Chunk-Size": str(size)}
        manifest = {"schema_version": 1, "episode_id": str(episode), "complete": True,
                    "timing": {"start": 7, "press": 10, "release": 12, "end": 15},
                    "files": {"video": "video.mp4", "imu": "imu.jsonl", "poses": "poses.jsonl"}, "sensor_metadata": {}}
        payloads = {"video": b"v" * size + b"last!", "imu": b"imu", "poses": b"poses", "manifest": json.dumps(manifest).encode()}
        files = {name: {"size": len(data), "sha256": hashlib.sha256(data).hexdigest()} for name, data in payloads.items()}
        path = f"/api/v1/episodes/{episode}/transfer"
        started = self.client.post(path, headers=requested, json={"files": files})
        self.assertEqual(started.status_code, 200, started.text)
        self.assertEqual(started.json()["chunk_size"], size)

        def put(name, index, data, chunk_headers=requested):
            return self.client.put(f"{path}/{name}/{index}",
                                   headers={**chunk_headers, "Content-Type": "application/octet-stream"}, content=data)

        self.assertEqual(put("video", 0, payloads["video"][:size], headers).status_code, 413)
        self.assertEqual(put("video", 0, payloads["video"][:size]).status_code, 200)
        resumed = self.client.post(path, headers=headers, json={"files": files}).json()
        self.assertEqual(resumed["chunk_size"], size)
        self.assertEqual(resumed["chunks"]["video"], [0])
        self.assertEqual(put("video", 1, payloads["video"][size:], headers).status_code, 400)
        self.assertEqual(put("video", 1, payloads["video"][size:]).status_code, 200)
        for name in ("imu", "poses", "manifest"):
            self.assertEqual(put(name, 0, payloads[name]).status_code, 200)
        finished = self.client.post(path + "/finish", headers=headers)
        self.assertEqual(finished.status_code, 202, finished.text)
        self.assertEqual(self.client.get(f"/api/v1/episodes/{episode}/files/video", headers=headers).content, payloads["video"])

    @unittest.skipUnless(os.environ.get("TMT_TEST_REAL_S3") == "1", "Requires isolated disposable S3")
    def test_development_deletion_with_disposable_object_storage(self):
        self.blob_patch.stop()
        try:
            from app.main import storage
            client = storage()
            with patch.dict(os.environ, {"TMT_DEVELOPMENT_KEYS": "true"}):
                key = self.client.post("/api/v1/admin/development-keys", headers=self.admin_headers,
                                       json={"label": "Deletion test"}).json()["key"]
                dev = self.client.post("/api/v1/admin/development-enroll", json={"key": key}).json()
                episode = uuid4()
                manifest = {"schema_version": 1, "episode_id": str(episode), "complete": False,
                            "timing": {"start": 7, "press": 10, "release": 12, "end": 15},
                            "files": {"video": "video.mp4", "imu": "imu.jsonl", "poses": "poses.jsonl"},
                            "sensor_metadata": {}}
                files = {"video": ("video.mp4", b"synthetic-video", "video/mp4"),
                         "imu": ("imu.jsonl", b"imu", "application/x-ndjson"),
                         "poses": ("poses.jsonl", b"poses", "application/x-ndjson"),
                         "manifest": ("manifest.json", json.dumps(manifest).encode(), "application/json")}
                headers = {**self.bearer(dev), "Idempotency-Key": str(episode)}
                response = self.client.post("/api/v1/episodes", headers=headers, files=files)
                self.assertEqual(response.status_code, 202, response.text)
                objects = client.list_objects_v2(Bucket=os.environ["S3_BUCKET"]).get("Contents", [])
                self.assertEqual(len(objects), 4)
                path = f"/api/v1/media/by-client/{episode}"
                self.assertEqual(self.client.delete(path, headers=self.bearer(dev)).status_code, 200)
                self.assertEqual(client.list_objects_v2(Bucket=os.environ["S3_BUCKET"]).get("Contents", []), [])
                self.assertEqual(self.keyed_upload(dev, episode).status_code, 409)
        finally:
            self.blob_patch.start()

    @unittest.skipUnless(os.environ.get("TMT_TEST_REAL_S3") == "1", "Requires isolated disposable S3")
    def test_resumable_round_trip_with_disposable_object_storage(self):
        self.blob_patch.stop()
        try:
            from app.main import storage
            storage().head_bucket(Bucket=os.environ["S3_BUCKET"])
            self.test_resumable_episode_survives_lost_ack_and_enforces_ownership()
        finally:
            self.blob_patch.start()

    @unittest.skipUnless(os.environ.get("TMT_TEST_REAL_S3") == "1", "Requires isolated disposable S3")
    def test_episode_round_trip_with_disposable_object_storage(self):
        self.blob_patch.stop()
        try:
            from app.main import storage
            client = storage()
            client.head_bucket(Bucket=os.environ["S3_BUCKET"])
            owner, episode = self.enrolled(), uuid4()
            manifest = {"schema_version": 1, "episode_id": str(episode), "complete": False,
                        "timing": {"start": 7, "press": 10, "release": 12, "end": 15},
                        "files": {"video": "video.mp4", "imu": "imu.jsonl", "poses": "poses.jsonl"},
                        "sensor_metadata": {"clock": "test"}}
            expected = {"video": b"synthetic-video", "imu": b'{"sample":1}\n', "poses": b'{"pose":1}\n',
                        "manifest": json.dumps(manifest).encode()}
            files = {"video": ("video.mp4", expected["video"], "video/mp4"),
                     "imu": ("imu.jsonl", expected["imu"], "application/x-ndjson"),
                     "poses": ("poses.jsonl", expected["poses"], "application/x-ndjson"),
                     "manifest": ("manifest.json", expected["manifest"], "application/json")}
            headers = {**self.bearer(owner), "Idempotency-Key": str(episode)}
            response = self.client.post("/api/v1/episodes", headers=headers, files=files)
            self.assertEqual(response.status_code, 202, response.text)
            for name, content in expected.items():
                downloaded = self.client.get(f"/api/v1/episodes/{episode}/files/{name}", headers=self.bearer(owner))
                self.assertEqual(downloaded.status_code, 200)
                self.assertEqual(downloaded.content, content)
        finally:
            self.blob_patch.start()

    def keyed_upload(self, credentials, key, data=b"data", filename="a.mov", content_type="video/quicktime"):
        return self.client.post("/api/v1/media", headers={**self.bearer(credentials), "Idempotency-Key": str(key)},
                                files={"file": (filename, data, content_type)})

    def test_keyed_upload_retries_lookup_and_quota(self):
        credentials = self.enrolled(quota_bytes=4, quota_uploads=1)
        key = uuid4()
        lookup = f"/api/v1/media/by-client/{key}"
        self.assertEqual(self.client.get(lookup, headers=self.bearer(credentials)).status_code, 404)
        first = self.keyed_upload(credentials, key)
        retry = self.keyed_upload(credentials, key)
        self.assertEqual(first.status_code, 202)
        self.assertEqual(retry.status_code, 202)
        self.assertEqual(first.json(), retry.json())
        self.assertEqual(first.json()["client_capture_id"], str(key))
        self.assertEqual(self.client.get(lookup, headers=self.bearer(credentials)).json(), first.json())
        self.assertEqual(self.client.get(first.json()["original_url"], headers=self.bearer(credentials)).content, b"data")
        self.assertEqual(len(self.blob.objects), 1)
        me = self.client.get("/api/v1/auth/me", headers=self.bearer(credentials)).json()
        self.assertEqual((me["used_bytes"], me["used_uploads"]), (4, 1))
        self.assertEqual(me["media_contract_version"], 1)
        self.assertEqual(self.keyed_upload(credentials, uuid4()).status_code, 429)
        with database() as connection:
            connection.execute("UPDATE captures SET status='failed',error='dummy processing failure' WHERE id=%s", (first.json()["id"],))
        current = self.keyed_upload(credentials, key)
        self.assertEqual(current.status_code, 202)
        self.assertEqual(current.json()["id"], first.json()["id"])
        self.assertEqual(current.json()["status"], "failed")
        self.assertEqual(self.client.get(current.json()["original_url"], headers=self.bearer(credentials)).content, b"data")

    def test_keyed_upload_conflicts_and_owner_scope(self):
        first, second = self.enrolled(), self.enrolled()
        key = uuid4()
        receipt = self.keyed_upload(first, key).json()
        for values in ({"data": b"evil"}, {"filename": "different.mov"}, {"content_type": "video/mp4"}):
            conflict = self.keyed_upload(first, key, **values)
            self.assertEqual(conflict.status_code, 409)
            self.assertEqual(conflict.json()["detail"]["code"], "idempotency_conflict")
        self.assertEqual(self.client.get(f"/api/v1/media/by-client/{key}").status_code, 401)
        self.assertEqual(self.client.get(f"/api/v1/media/by-client/{key}", headers=self.bearer(second)).status_code, 404)
        second_receipt = self.keyed_upload(second, key).json()
        self.assertNotEqual(receipt["id"], second_receipt["id"])
        self.assertEqual(self.client.get(receipt["original_url"], headers=self.bearer(second)).status_code, 404)
        self.assertEqual(self.keyed_upload(first, "not-a-uuid").status_code, 422)

    def test_concurrent_keyed_uploads_charge_once(self):
        credentials = self.enrolled(quota_bytes=4, quota_uploads=1)
        key = uuid4()
        with ThreadPoolExecutor(max_workers=4) as pool:
            results = list(pool.map(lambda _: self.keyed_upload(credentials, key), range(4)))
        self.assertTrue(all(result.status_code == 202 for result in results))
        self.assertEqual(len({result.json()["id"] for result in results}), 1)
        self.assertEqual(len(self.blob.objects), 1)
        self.assertEqual(self.client.get("/api/v1/auth/me", headers=self.bearer(credentials)).json()["used_uploads"], 1)

    def test_keyed_upload_lost_receipt_recovers_without_duplicate(self):
        credentials = self.enrolled(quota_bytes=4, quota_uploads=1)
        key = uuid4()
        with patch("app.main.capture_response", side_effect=RuntimeError("dummy lost receipt after commit")):
            with self.assertRaises(Exception):
                self.keyed_upload(credentials, key)
        lookup = self.client.get(f"/api/v1/media/by-client/{key}", headers=self.bearer(credentials))
        self.assertEqual(lookup.status_code, 200)
        self.assertEqual(self.keyed_upload(credentials, key).json(), lookup.json())
        self.assertEqual(len(self.blob.objects), 1)
        self.assertEqual(self.client.get("/api/v1/auth/me", headers=self.bearer(credentials)).json()["used_uploads"], 1)

    def test_keyed_upload_db_failure_retains_recoverable_object(self):
        credentials = self.enrolled(quota_bytes=4, quota_uploads=1)
        key = uuid4()
        class BrokenInsert:
            def __init__(self, connection): self.connection = connection
            def execute(self, query, *args):
                if "INSERT INTO captures" in query: raise RuntimeError("dummy DB insertion failure")
                return self.connection.execute(query, *args)
        @contextmanager
        def failing_database():
            with database() as connection:
                yield BrokenInsert(connection)
        with patch("app.main.database", new=failing_database):
            with self.assertRaises(Exception): self.keyed_upload(credentials, key)
        self.assertEqual(self.client.get(f"/api/v1/media/by-client/{key}", headers=self.bearer(credentials)).status_code, 404)
        self.assertEqual(self.client.get("/api/v1/auth/me", headers=self.bearer(credentials)).json()["used_uploads"], 0)
        self.assertEqual(self.keyed_upload(credentials, key).status_code, 202)
        self.assertEqual(len(self.blob.objects), 1)

    def test_end_session_is_self_only_retryable_and_retains_media(self):
        first, second = self.enrolled(), self.enrolled()
        receipt = self.keyed_upload(first, uuid4()).json()
        self.client.cookies.clear()  # No admin permission or access header required.
        unknown = self.client.post("/api/v1/auth/end-session", json={"refresh_token": "dummy-unknown"})
        self.assertEqual(unknown.status_code, 401)
        payload = {"refresh_token": first["refresh_token"], "installation_id": second["installation_id"]}
        ended = self.client.post("/api/v1/auth/end-session", json=payload)
        self.assertEqual(ended.status_code, 200)
        self.assertEqual(ended.json(), {"installation_id": first["installation_id"], "revoked": True})
        repeated = self.client.post("/api/v1/auth/end-session", json=payload)
        self.assertEqual(repeated.json(), ended.json())
        self.assertEqual(self.client.get("/api/v1/auth/me", headers=self.bearer(first)).status_code, 401)
        self.assertEqual(self.client.post("/api/v1/auth/token", json={"refresh_token": first["refresh_token"]}).status_code, 401)
        self.assertEqual(self.keyed_upload(first, uuid4()).status_code, 401)
        self.assertEqual(self.client.get("/api/v1/auth/me", headers=self.bearer(second)).status_code, 200)
        with database() as connection:
            self.assertIsNotNone(connection.execute("SELECT original_key FROM captures WHERE id=%s", (receipt["id"],)).fetchone())
        self.assertEqual(len(self.blob.objects), 1)

    def test_end_session_accepts_expired_secret_only_for_revocation(self):
        credentials = self.enrolled()
        with database() as connection:
            connection.execute("UPDATE installations SET refresh_expires_at=now()-interval '1 day'")
            connection.execute("UPDATE access_tokens SET expires_at=now()-interval '1 day'")
        self.assertEqual(self.client.post("/api/v1/auth/token", json={"refresh_token": credentials["refresh_token"]}).status_code, 401)
        for _ in range(2):
            ended = self.client.post("/api/v1/auth/end-session", json={"refresh_token": credentials["refresh_token"]})
            self.assertEqual(ended.status_code, 200)
            self.assertEqual(ended.json()["installation_id"], credentials["installation_id"])

    def test_end_session_lost_acknowledgement_retry(self):
        credentials = self.enrolled()
        payload = {"refresh_token": credentials["refresh_token"]}
        # Serialization fails only after the route committed the revocation.
        with patch("fastapi.routing.serialize_response", side_effect=RuntimeError("dummy lost End acknowledgement")):
            with self.assertRaises(Exception):
                self.client.post("/api/v1/auth/end-session", json=payload)
        with database() as connection:
            first_time = connection.execute("SELECT revoked_at FROM installations WHERE id=%s", (credentials["installation_id"],)).fetchone()["revoked_at"]
        self.assertIsNotNone(first_time)
        repeated = self.client.post("/api/v1/auth/end-session", json=payload)
        self.assertEqual(repeated.status_code, 200)
        self.assertEqual(repeated.json(), {"installation_id": credentials["installation_id"], "revoked": True})
        with database() as connection:
            self.assertEqual(connection.execute("SELECT revoked_at FROM installations WHERE id=%s", (credentials["installation_id"],)).fetchone()["revoked_at"], first_time)

    def test_upload_and_end_session_serialize(self):
        credentials = self.enrolled()
        entered, release, end_started = Event(), Event(), Event()
        actual_upload = self.blob.upload_fileobj
        def gated_upload(*args, **kwargs):
            entered.set()
            if not release.wait(5): raise RuntimeError("dummy upload gate timeout")
            return actual_upload(*args, **kwargs)
        class WatchEnd:
            def __init__(self, connection): self.connection = connection
            def execute(self, query, *args):
                if "UPDATE installations SET revoked_at" in query and "refresh_hash" in query: end_started.set()
                return self.connection.execute(query, *args)
        @contextmanager
        def watched_database():
            with database() as connection: yield WatchEnd(connection)
        with patch.object(self.blob, "upload_fileobj", side_effect=gated_upload), patch("app.onboarding.database", new=watched_database):
            with ThreadPoolExecutor(max_workers=2) as pool:
                upload = pool.submit(self.keyed_upload, credentials, uuid4())
                self.assertTrue(entered.wait(3))
                end = pool.submit(self.client.post, "/api/v1/auth/end-session", json={"refresh_token": credentials["refresh_token"]})
                self.assertTrue(end_started.wait(3))
                self.assertFalse(end.done())
                release.set()
                self.assertEqual(upload.result(timeout=5).status_code, 202)
                self.assertEqual(end.result(timeout=5).status_code, 200)
        self.assertEqual(self.keyed_upload(credentials, uuid4()).status_code, 401)
        self.assertEqual(len(self.blob.objects), 1)

    def test_end_session_wins_after_upload_prevalidation(self):
        credentials = self.enrolled()
        entered, release = Event(), Event()
        def gated_storage():
            entered.set()
            if not release.wait(5): raise RuntimeError("dummy storage gate timeout")
            return self.blob
        with patch("app.main.storage", side_effect=gated_storage):
            with ThreadPoolExecutor(max_workers=1) as pool:
                upload = pool.submit(self.keyed_upload, credentials, uuid4())
                self.assertTrue(entered.wait(3))
                ended = self.client.post("/api/v1/auth/end-session", json={"refresh_token": credentials["refresh_token"]})
                self.assertEqual(ended.status_code, 200)
                release.set()
                result = upload.result(timeout=5)
                self.assertEqual(result.status_code, 401)
                self.assertEqual(result.json()["detail"]["code"], "access_revoked")
        self.assertEqual(len(self.blob.objects), 0)
        with database() as connection:
            self.assertEqual(connection.execute("SELECT used_uploads FROM installations").fetchone()["used_uploads"], 0)

    def test_admin_auth_and_csrf(self):
        self.assertEqual(self.client.post("/api/v1/admin/invites", json={"label": "x"}).status_code, 403)
        self.client.cookies.clear()
        self.assertEqual(self.client.get("/api/v1/admin/invites").status_code, 401)
        self.assertEqual(self.client.post("/api/v1/admin/invites", headers=self.admin_headers, json={"label": "x"}).status_code, 401)
        self.assertEqual(self.client.get("/api/v1/admin/reachability").json(), {"service": "too-much-trash-admin", "version": 1})

    def test_admin_installation_label_comes_from_invitation(self):
        credentials = self.enrolled(label="Field tester")
        rows = self.client.get("/api/v1/admin/installations").json()
        self.assertEqual(len(rows), 1)
        self.assertEqual(rows[0]["tester_label"], "Field tester")
        self.assertEqual(rows[0]["installation_name"], "iPhone")
        self.assertEqual(rows[0]["id"], credentials["installation_id"])
        self.assertNotIn("refresh_hash", rows[0])
        self.assertNotIn("refresh_token", rows[0])

    def test_upload_rejections_and_uncacheable_errors(self):
        anonymous = self.client.post("/api/v1/media", content=b"not multipart")
        self.assertEqual(anonymous.status_code, 401)
        self.assertEqual(anonymous.headers["cache-control"], "no-store")
        headers = self.bearer(self.enrolled())
        empty = self.client.post("/api/v1/media", headers=headers, files={"file": ("empty.mov", b"", "video/quicktime")})
        self.assertEqual(empty.json()["detail"]["code"], "upload_empty")
        unsupported = self.client.post("/api/v1/media", headers=headers, files={"file": ("x.exe", b"x", "application/octet-stream")})
        self.assertEqual(unsupported.status_code, 415)
        large = self.client.post("/api/v1/media", headers={**headers, "Content-Length": str(202 * 1024 * 1024)}, content=b"x")
        self.assertEqual(large.status_code, 413)
        self.assertEqual(large.headers["cache-control"], "no-store")
        with patch("app.main.MAX_UPLOAD_BYTES", 2):
            large_file = self.client.post("/api/v1/media", headers=headers, files={"file": ("x.mov", b"xxx", "video/quicktime")})
        self.assertEqual(large_file.status_code, 413)
        self.assertEqual(self.client.get("/api/v1/auth/me", headers=headers).json()["used_uploads"], 0)

    def test_hashes_and_single_use(self):
        invite = self.invite()
        result = self.client.post("/api/v1/auth/enroll", json={"invite_code": invite["invite_code"]}).json()
        again = self.client.post("/api/v1/auth/enroll", json={"invite_code": invite["invite_code"]})
        self.assertEqual(again.status_code, 400)
        self.assertEqual(again.json()["detail"]["code"], "invite_invalid")
        with database() as connection:
            self.assertEqual(connection.execute("SELECT code_hash FROM invitations").fetchone()["code_hash"], digest(invite["invite_code"]))
            self.assertEqual(connection.execute("SELECT refresh_hash FROM installations").fetchone()["refresh_hash"], digest(result["refresh_token"]))
            self.assertEqual(connection.execute("SELECT token_hash FROM access_tokens").fetchone()["token_hash"], digest(result["access_token"]))
        self.assertNotIn("invite_code", self.client.get("/api/v1/admin/invites").text)
        self.assertNotIn("refresh_hash", self.client.get("/api/v1/admin/installations").text)
        self.assertEqual(len(invite["invite_code"].split()), 2)
        self.assertTrue(all(word in WORDS for word in invite["invite_code"].split()))
        self.assertGreaterEqual(len(result["refresh_token"]), 43)
        self.assertGreaterEqual(len(result["access_token"]), 43)

    def test_word_list_and_independent_generation(self):
        self.assertEqual(len(WORDS), 2048)
        self.assertEqual(len(set(WORDS)), 2048)
        with patch("app.invite_words.secrets.choice", side_effect=["abandon", "abandon"]) as choice:
            self.assertEqual(generate_invite_code(), "abandon abandon")
            self.assertEqual(choice.call_count, 2)
            self.assertTrue(all(call.args == (WORDS,) for call in choice.call_args_list))

    def test_pair_normalization_and_invalid_input(self):
        with patch("app.onboarding.generate_invite_code", return_value="abandon ability"):
            self.invite()
        for invalid in ("abandon", "abandon ability able", "abandon-ability", "abandon, ability", "abandn ability", "ability abandon", "abandon unknownword", "ａｂａｎｄｏｎ ability", "   "):
            # Independent malformed-code cases, not a guessing burst. Reset ONLY
            # the disposable test DB bucket; rolling-limit tests cover the cap.
            with database() as connection:
                connection.execute("DELETE FROM auth_rate_limits WHERE bucket=%s", (ENROLL_BUCKET,))
            self.assertEqual(self.client.post("/api/v1/auth/enroll", json={"invite_code": invalid}).json()["detail"]["code"], "invite_invalid")
        value = " \tABANDON\n\r  Ability\u00a0 "
        self.assertEqual(normalize_invite_code(value), "abandon ability")
        self.assertEqual(self.client.post("/api/v1/auth/enroll", json={"invite_code": value}).status_code, 201)
        self.assertEqual(self.client.post("/api/v1/auth/enroll", json={"invite_code": "abandon ability"}).status_code, 400)

    def test_opaque_invite_rejected_existing_credentials_unchanged(self):
        credentials = self.enrolled()
        legacy = "Legacy_ExactCase-Dummy9"
        with database() as connection:
            connection.execute("INSERT INTO invitations(id,code_hash,label,expires_at,quota_bytes,quota_uploads) VALUES (%s,%s,'Legacy dummy',now()+interval '1 hour',1024,1)", (uuid4(), digest(legacy)))
        self.assertEqual(self.client.post("/api/v1/auth/enroll", json={"invite_code": legacy.lower()}).status_code, 400)
        self.assertEqual(self.client.post("/api/v1/auth/enroll", json={"invite_code": " \n" + legacy + "\t "}).status_code, 400)
        self.assertIsNone(normalize_invite_code(legacy))
        me = self.client.get("/api/v1/auth/me", headers=self.bearer(credentials))
        self.assertEqual(me.status_code, 200)
        self.assertEqual(me.json()["installation_name"], "iPhone")
        self.assertEqual(self.client.post("/api/v1/auth/token", json={"refresh_token": credentials["refresh_token"]}).status_code, 200)
        with database() as connection:
            row = connection.execute("SELECT redeemed_at,revoked_at FROM invitations WHERE code_hash=%s", (digest(legacy),)).fetchone()
            self.assertIsNone(row["redeemed_at"])
            self.assertIsNone(row["revoked_at"])

    def test_collision_retry_includes_history_and_is_bounded(self):
        with patch("app.onboarding.generate_invite_code", return_value="abandon ability"):
            old = self.invite()
        with database() as connection:
            connection.execute("UPDATE invitations SET revoked_at=now(),expires_at=now()-interval '1 day' WHERE id=%s", (old["id"],))
        with patch("app.onboarding.generate_invite_code", side_effect=["abandon ability", "able about"]) as generate:
            new = self.invite()
            self.assertEqual(generate.call_count, 2)
            self.assertEqual(new["invite_code"], "able about")
            self.assertNotEqual(new["id"], old["id"])
        with patch("app.onboarding.generate_invite_code", return_value="abandon ability") as generate:
            result = self.client.post("/api/v1/admin/invites", headers=self.admin_headers, json={"label": "Collision test"})
            self.assertEqual(result.status_code, 503)
            self.assertEqual(result.json()["detail"]["code"], "invite_generation_unavailable")
            self.assertEqual(generate.call_count, 16)
        with database() as connection:
            self.assertEqual(connection.execute("SELECT count(*) AS n FROM invitations").fetchone()["n"], 2)

    def test_concurrent_generation_collision(self):
        # Constant dummy pair deliberately races: one succeeds, the other exhausts.
        with patch("app.onboarding.generate_invite_code", return_value="abandon ability"):
            with ThreadPoolExecutor(max_workers=2) as pool:
                statuses = list(pool.map(lambda _: self.client.post("/api/v1/admin/invites", headers=self.admin_headers, json={"label": "Concurrent dummy"}).status_code, range(2)))
        self.assertEqual(sorted(statuses), [201, 503])

    def test_concurrent_redemption(self):
        invite = self.invite()
        variants = [invite["invite_code"], "\t" + invite["invite_code"].upper().replace(" ", " \n ") + "\t"]
        with ThreadPoolExecutor(max_workers=2) as pool:
            statuses = list(pool.map(lambda code: self.client.post("/api/v1/auth/enroll", json={"invite_code": code}).status_code, variants))
        self.assertEqual(sorted(statuses), [201, 400])

    def test_expired_revoked_and_unknown_invites(self):
        invite = self.invite()
        self.client.post(f'/api/v1/admin/invites/{invite["id"]}/revoke', headers=self.admin_headers)
        expired = self.invite()
        with database() as connection:
            connection.execute("UPDATE invitations SET expires_at = now() - interval '1 second' WHERE id = %s", (expired["id"],))
        for code in (invite["invite_code"], expired["invite_code"], "unknown"):
            self.assertEqual(self.client.post("/api/v1/auth/enroll", json={"invite_code": code}).json()["detail"]["code"], "invite_invalid")

    def test_refresh_expiry_and_revocation(self):
        credentials = self.enrolled()
        headers = self.bearer(credentials)
        self.assertEqual(self.client.get("/api/v1/auth/me", headers=headers).status_code, 200)
        with database() as connection:
            connection.execute("UPDATE access_tokens SET expires_at = now() - interval '1 second'")
        self.assertEqual(self.client.get("/api/v1/auth/me", headers=headers).json()["detail"]["code"], "access_invalid")
        refreshed = self.client.post("/api/v1/auth/token", json={"refresh_token": credentials["refresh_token"]})
        self.assertEqual(refreshed.status_code, 200)
        self.assertEqual(self.client.get("/api/v1/auth/me", headers=self.bearer(refreshed.json())).status_code, 200)
        self.client.post(f'/api/v1/admin/installations/{credentials["installation_id"]}/revoke', headers=self.admin_headers)
        self.assertEqual(self.client.get("/api/v1/auth/me", headers=self.bearer(refreshed.json())).json()["detail"]["code"], "access_revoked")
        self.assertEqual(self.client.post("/api/v1/auth/token", json={"refresh_token": credentials["refresh_token"]}).json()["detail"]["code"], "access_revoked")

    def test_expired_refresh(self):
        credentials = self.enrolled()
        with database() as connection:
            connection.execute("UPDATE installations SET refresh_expires_at = now() - interval '1 second'")
        self.assertEqual(self.client.post("/api/v1/auth/token", json={"refresh_token": credentials["refresh_token"]}).json()["detail"]["code"], "refresh_invalid")

    def test_media_ownership_and_quota(self):
        first = self.enrolled(quota_bytes=6, quota_uploads=1)
        second = self.enrolled()
        self.assertEqual(self.client.post("/api/v1/media", files={"file": ("a.jpg", b"data", "image/jpeg")}).status_code, 401)
        result = self.client.post("/api/v1/media", headers=self.bearer(first), files={"file": ("a.jpg", b"data", "image/jpeg")})
        self.assertEqual(result.status_code, 202, result.text)
        paths = [result.json()["status_url"], result.json()["original_url"], f'/api/v1/media/{result.json()["id"]}/processed']
        for path in paths:
            self.assertEqual(self.client.get(path).status_code, 401)
            self.assertEqual(self.client.get(path, headers=self.bearer(second)).status_code, 404)
        self.assertEqual(self.client.get(paths[1], headers=self.bearer(first)).content, b"data")
        self.assertEqual(self.client.post("/api/v1/media", headers=self.bearer(first), files={"file": ("a.jpg", b"data", "image/jpeg")}).json()["detail"]["code"], "quota_exceeded")
        self.assertEqual(self.client.get("/api/v1/auth/me", headers=self.bearer(first)).json()["used_bytes"], 4)
        self.assertEqual(len(self.blob.objects), 1)

    def test_concurrent_quota(self):
        credentials = self.enrolled(quota_bytes=6)
        with ThreadPoolExecutor(max_workers=2) as pool:
            statuses = list(pool.map(lambda _: self.client.post("/api/v1/media", headers=self.bearer(credentials), files={"file": ("a.jpg", b"data", "image/jpeg")}).status_code, range(2)))
        self.assertEqual(sorted(statuses), [202, 429])

    def test_upload_failure_rolls_back_quota(self):
        credentials = self.enrolled()
        with patch.object(self.blob, "upload_fileobj", side_effect=RuntimeError("test failure")):
            with self.assertRaises(Exception):
                self.client.post("/api/v1/media", headers=self.bearer(credentials), files={"file": ("a.jpg", b"data", "image/jpeg")})
        self.assertEqual(self.client.get("/api/v1/auth/me", headers=self.bearer(credentials)).json()["used_bytes"], 0)

    def test_throttle(self):
        with patch("app.enrollment_limit.database_now_us", return_value=1_800_000_000_000_000):
            for _ in range(3):
                self.assertEqual(self.client.post("/api/v1/auth/enroll", json={"invite_code": "bad"}).status_code, 400)
            result = self.client.post("/api/v1/auth/enroll", json={"invite_code": "bad"})
        self.assertEqual(result.status_code, 429)
        self.assertEqual(result.json()["detail"]["code"], "rate_limited")
        self.assertEqual(result.headers["retry-after"], "60")
        self.assertEqual(result.headers["cache-control"], "no-store")

    def test_enrollment_limit_counts_json_and_validation_failures(self):
        self.assertEqual(self.client.post("/api/v1/auth/enroll", content="{", headers={"Content-Type": "application/json"}).status_code, 422)
        self.assertEqual(self.client.post("/api/v1/auth/enroll", json={}).status_code, 422)
        self.assertEqual(self.client.post("/api/v1/auth/enroll", json={"invite_code": ""}).status_code, 422)
        self.assertEqual(self.client.post("/api/v1/auth/enroll", json={"invite_code": "abandon ability"}).status_code, 429)
        with database() as connection:
            self.assertEqual(connection.execute("SELECT sum(attempts) AS n FROM auth_rate_limits WHERE bucket=%s", (ENROLL_BUCKET,)).fetchone()["n"], 3)

    def test_rolling_boundary_and_blocked_retry_do_not_extend_cooldown(self):
        base = 1_800_000_000_000_000
        with patch("app.enrollment_limit.database_now_us", return_value=base + 59_900_000) as clock:
            for _ in range(3):
                self.assertEqual(self.client.post("/api/v1/auth/enroll", json={"invite_code": "bad"}).status_code, 400)
            # Crossing a calendar minute does not reset the rolling budget.
            clock.return_value = base + 60_100_000
            blocked = self.client.post("/api/v1/auth/enroll", json={"invite_code": "bad"})
            self.assertEqual(blocked.status_code, 429)
            self.assertEqual(blocked.headers["retry-after"], "60")
            clock.return_value = base + 119_899_999
            blocked = self.client.post("/api/v1/auth/enroll", json={"invite_code": "bad"})
            self.assertEqual(blocked.headers["retry-after"], "1")
            with database() as connection:
                self.assertEqual(connection.execute("SELECT sum(attempts) AS n FROM auth_rate_limits WHERE bucket=%s", (ENROLL_BUCKET,)).fetchone()["n"], 3)
            clock.return_value = base + 119_900_000
            self.assertEqual(self.client.post("/api/v1/auth/enroll", json={"invite_code": "bad"}).status_code, 400)

    def test_retry_after_tracks_oldest_staggered_permit(self):
        base = 1_800_000_000_000_000
        with patch("app.enrollment_limit.database_now_us", return_value=base) as clock:
            for offset in (0, 10_000_000, 20_000_000):
                clock.return_value = base + offset
                self.assertEqual(self.client.post("/api/v1/auth/enroll", json={"invite_code": "bad"}).status_code, 400)
            clock.return_value = base + 25_200_000
            result = self.client.post("/api/v1/auth/enroll", json={"invite_code": "bad"})
            self.assertEqual(result.headers["retry-after"], "35")
            clock.return_value = base + 60_000_000
            self.assertEqual(self.client.post("/api/v1/auth/enroll", json={"invite_code": "bad"}).status_code, 400)
            self.assertEqual(self.client.post("/api/v1/auth/enroll", json={"invite_code": "bad"}).headers["retry-after"], "10")

    def test_concurrent_http_attempts_share_global_budget(self):
        def attempt(index):
            with TestClient(app) as client:
                return client.post("/api/v1/auth/enroll", json={"invite_code": "bad"},
                                   headers={"X-Forwarded-For": f"192.0.2.{index}"}).status_code
        with ThreadPoolExecutor(max_workers=8) as pool:
            statuses = list(pool.map(attempt, range(8)))
        self.assertEqual(statuses.count(400), 3)
        self.assertEqual(statuses.count(429), 5)

    def test_separate_processes_share_global_budget(self):
        with multiprocessing.get_context("spawn").Pool(4) as pool:
            statuses = pool.map(reserve_permit_in_process, range(8))
        self.assertEqual(statuses.count(200), 3)
        self.assertEqual(statuses.count(429), 5)

    def test_enrollment_cooldown_does_not_block_existing_auth(self):
        credentials = self.enrolled()
        for _ in range(2):
            self.assertEqual(self.client.post("/api/v1/auth/enroll", json={"invite_code": "bad"}).status_code, 400)
        self.assertEqual(self.client.post("/api/v1/auth/enroll", json={"invite_code": "bad"}).status_code, 429)
        self.assertEqual(self.client.get("/api/v1/auth/me", headers=self.bearer(credentials)).status_code, 200)
        self.assertEqual(self.client.post("/api/v1/auth/token", json={"refresh_token": credentials["refresh_token"]}).status_code, 200)
        self.assertEqual(self.client.post("/api/v1/admin/session", json={"token": "test-only-admin"}).status_code, 204)


if __name__ == "__main__":
    unittest.main()
