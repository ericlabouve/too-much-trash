"""Source-bound squeeze entries; raw callbacks are immutable, exclusions are separate."""
import hashlib
import json
import math
import subprocess
import tempfile
from pathlib import Path
from uuid import UUID
from fastapi import APIRouter, Depends
from fastapi.responses import StreamingResponse
from pydantic import BaseModel, ConfigDict, Field, model_validator
from psycopg.types.json import Jsonb
from app.db import database
from app.onboarding import fail, require_installation, require_development_keys
from app.episode_transfer import owner_locked

router = APIRouter(prefix="/api/v1/squeezes", tags=["squeeze references"])

class Squeeze(BaseModel):
    model_config = ConfigDict(extra="forbid", allow_inf_nan=False)
    id: UUID
    recording_id: UUID
    cleanup_session_id: UUID | None = None
    source: str = Field(min_length=1, max_length=64)
    created_at: float = Field(ge=0)
    press: float = Field(ge=0)
    release: float | None = Field(default=None, ge=0)
    start: float = Field(ge=0)
    end: float = Field(ge=0)
    reason: str | None = Field(default=None, max_length=256)
    @model_validator(mode="after")
    def timing(self):
        if self.start > self.press or self.end < self.press or (self.release is not None and not self.press <= self.release <= self.end):
            raise ValueError("Invalid squeeze interval")
        if self.release is None and self.reason is None:
            raise ValueError("Incomplete hold requires a reason")
        return self

def register(c, owner, recording, manifest):
    entries = manifest.get("squeeze_entries", [])
    if not isinstance(entries, list) or len(entries) > 100000:
        fail(400, "squeeze_invalid", "Invalid squeeze entries")
    seen = set()
    for entry in entries:
        try: ref = Squeeze.model_validate(entry)
        except ValueError: fail(400, "squeeze_invalid", "Invalid squeeze entry")
        if ref.recording_id != recording or ref.id in seen or not manifest["start"] <= ref.press <= manifest["end"]:
            fail(400, "squeeze_invalid", "Squeeze source mismatch")
        if (str(ref.cleanup_session_id) if ref.cleanup_session_id else None) != manifest.get("cleanup_session_id"):
            fail(400, "squeeze_invalid", "Squeeze walk mismatch")
        seen.add(ref.id)
        document = ref.model_dump(mode="json")
        old = c.execute("SELECT reference FROM continuous_squeezes WHERE installation_id=%s AND id=%s", (owner, ref.id)).fetchone()
        if old and old["reference"] != document: fail(409, "idempotency_conflict", "Squeeze identity already used")
        c.execute("INSERT INTO continuous_squeezes(installation_id,id,recording_id,reference) VALUES(%s,%s,%s,%s) ON CONFLICT DO NOTHING", (owner, ref.id, recording, Jsonb(document)))

def source_bytes(owner, recording, name, descriptors):
    from app.main import storage, BUCKET
    descriptor = descriptors.get(name)
    if not descriptor: fail(404, "media_not_found", "File not found")
    response = storage().get_object(Bucket=BUCKET, Key=f"continuous/{owner}/{recording}/files/{name}")
    try: data = response["Body"].read()
    finally: response["Body"].close()
    if len(data) != descriptor["size"] or hashlib.sha256(data).hexdigest() != descriptor["sha256"]:
        fail(409, "transfer_corrupt", "Source checksum mismatch")
    return data

def status(row):
    return {"schema": "tmt-squeeze-reference-v1", "reference": row["reference"], "excluded": row["excluded"],
            "exclusion_revision": row["exclusion_revision"], "materialized": row["materialized"], "updated_at": row["updated_at"]}

@router.get("")
def list_squeezes(installation=Depends(require_installation)):
    with database() as c:
        rows = c.execute("SELECT * FROM continuous_squeezes WHERE installation_id=%s ORDER BY updated_at,id", (installation["id"],)).fetchall()
    return {"schema": "tmt-squeeze-index-v1", "items": [status(r) for r in rows]}

@router.delete("/{squeeze}", dependencies=[Depends(require_development_keys)])
def exclude(squeeze: UUID, installation=Depends(require_installation)):
    with database() as c:
        owner = owner_locked(c, installation)
        if owner["development_key_id"] is None: fail(403, "development_required", "Development login required")
        row = c.execute("SELECT * FROM continuous_squeezes WHERE installation_id=%s AND id=%s FOR UPDATE", (owner["id"], squeeze)).fetchone()
        if not row: fail(404, "media_not_found", "Squeeze not found")
        # Keep tombstone/provenance; never convert exclusion into a negative label.
        c.execute("UPDATE continuous_squeezes SET excluded=true,exclusion_revision=GREATEST(exclusion_revision,1),updated_at=CASE WHEN excluded THEN updated_at ELSE now() END WHERE installation_id=%s AND id=%s", (owner["id"], squeeze))
    cleanup_excluded(owner["id"],squeeze)
    return {"squeeze_id": squeeze, "excluded": True, "exclusion_revision": 1}

def cleanup_excluded(owner=None, squeeze=None):
    from app.main import storage, BUCKET
    with database() as c:
        pending=c.execute("SELECT installation_id,id FROM continuous_squeezes WHERE excluded AND materialized IS NOT NULL AND (%s::uuid IS NULL OR installation_id=%s::uuid) AND (%s::uuid IS NULL OR id=%s::uuid)",(owner,owner,squeeze,squeeze)).fetchall()
    for item in pending:
        with database() as c:
            c.execute("SELECT id FROM installations WHERE id=%s FOR UPDATE",(item["installation_id"],)).fetchone()
            row=c.execute("SELECT * FROM continuous_squeezes WHERE installation_id=%s AND id=%s FOR UPDATE",(item["installation_id"],item["id"])).fetchone()
            if not row["excluded"] or not row["materialized"]: continue
            for name in row["materialized"]:
                storage().delete_object(Bucket=BUCKET,Key=f"derived/{item['installation_id']}/{item['id']}/{name}")
            c.execute("UPDATE continuous_squeezes SET materialized=NULL WHERE installation_id=%s AND id=%s",(item["installation_id"],item["id"]))


def probe_frames(file):
    result = subprocess.run(["ffprobe", "-v", "error", "-select_streams", "v:0", "-show_frames", "-show_entries", "frame=best_effort_timestamp_time", "-of", "json", str(file)], check=True, capture_output=True, timeout=120)
    return [float(f["best_effort_timestamp_time"]) for f in json.loads(result.stdout)["frames"]]

def materialize(c, owner, row):
    """Independent, checksummed interchange bundle. Data Reviewer chooses dataset layout."""
    from app.main import storage, BUCKET
    if row["materialized"]: return row["materialized"]
    parent = c.execute("SELECT * FROM continuous_recordings WHERE installation_id=%s AND id=%s", (owner, row["recording_id"])).fetchone()
    if not parent or not parent["complete"]: fail(409, "transfer_incomplete", "Source is not complete")
    ref = row["reference"]
    manifest = json.loads(source_bytes(owner, row["recording_id"], "session.json", parent["files"]))
    frames, coverage = [], {}
    with tempfile.TemporaryDirectory() as scratch:
        root = Path(scratch); clips = []
        for i, part in enumerate(sorted(manifest["video_parts"], key=lambda p: p["first"])):
            if part["last"] < ref["start"] or part["first"] > ref["end"]: continue
            times = part.get("frame_timestamps", [])
            pts = part.get("frame_pts", [])
            # New sources have actual decoded-PTS maps; older ones require explicit unverified handling.
            if (not isinstance(times,list) or not isinstance(pts,list) or len(times) != part.get("frames")
                or len(pts) != len(times) or not pts or part.get("frame_clock_mapping") != "encoded_pts_to_input_uptime_v1"
                or any(isinstance(t,bool) or not isinstance(t,(int,float)) or not math.isfinite(t) for t in times+pts)
                or any(a>=b for seq in (times,pts) for a,b in zip(seq,seq[1:]))):
                fail(409, "source_timing_unverified", "Precise source frame mapping is unavailable")
            indexes = [j for j,t in enumerate(times) if ref["start"] <= t <= ref["end"]]
            if not indexes: continue
            original = root / f"source-{i}.mp4"
            original.write_bytes(source_bytes(owner, row["recording_id"], part["file"], parent["files"]))
            actual = probe_frames(original)
            if len(actual) != len(pts) or any(abs(a-b)>0.000002 for a,b in zip(actual,pts)):
                fail(409, "source_timing_unverified", "Encoded source frame map differs")
            clip = root / f"clip-{i}.mp4"
            subprocess.run(["ffmpeg", "-v", "error", "-nostdin", "-i", str(original), "-an", "-vf", f"select=between(n\\,{indexes[0]}\\,{indexes[-1]}),setpts=PTS-STARTPTS", "-fps_mode", "passthrough", "-c:v", "libx264", "-crf", "18", "-threads", "1", str(clip)], check=True, capture_output=True, timeout=600)
            clips.append(clip)
            frames.extend(times[j] for j in indexes)
        if not clips: fail(409, "source_coverage_missing", "No video frames cover the squeeze")
        listing = root / "parts.txt"
        listing.write_text("".join(f"file '{p.name}'\n" for p in clips))
        video = root / "video.mp4"
        subprocess.run(["ffmpeg", "-v", "error", "-nostdin", "-f", "concat", "-safe", "1", "-i", str(listing), "-an", "-c", "copy", str(video)], check=True, capture_output=True, timeout=600)
        output_pts = probe_frames(video)
        if len(output_pts) != len(frames): fail(409, "derived_frame_mismatch", "Derived frame count differs")
        coverage["video"] = {"first": frames[0], "last": frames[-1], "count": len(frames)}
        for name in ["imu.jsonl", "poses.jsonl"]:
            data = source_bytes(owner, row["recording_id"], name, parent["files"])
            chosen = []
            for line in data.splitlines():
                sample = json.loads(line)
                time = sample.get("timestamp")
                if isinstance(time, (int,float)) and ref["start"] <= time <= ref["end"]: chosen.append((time,line))
            (root/name).write_bytes(b"".join(line+b"\n" for _,line in chosen))
            coverage[name] = {"first": min((t for t,_ in chosen), default=None), "last": max((t for t,_ in chosen), default=None), "count": len(chosen)}
        derived = {"schema": "tmt-derived-squeeze-v1", "reference": ref, "source_bundle_sha256": parent["bundle_sha256"],
                   "coverage": coverage, "clock_alignment": "unverified", "button_timing": "callback_not_physical_edge",
                   "video_frame_map": [{"pts":p,"uptime":t} for p,t in zip(output_pts,frames)],
                   "timeline": "derived_preview_pts_require_frame_map_not_uniform_native_time",
                   "requested_interval": [ref["start"],ref["end"]], "source_interval": [manifest["start"],manifest["end"]]}
        (root/"manifest.json").write_text(json.dumps(derived,sort_keys=True))
        descriptors = {}
        for name in ["video.mp4","imu.jsonl","poses.jsonl","manifest.json"]:
            data = (root/name).read_bytes()
            descriptors[name] = {"size":len(data),"sha256":hashlib.sha256(data).hexdigest()}
            storage().upload_fileobj(__import__('io').BytesIO(data),BUCKET,f"derived/{owner}/{row['id']}/{name}")
            response = storage().get_object(Bucket=BUCKET, Key=f"derived/{owner}/{row['id']}/{name}")
            try: checked = response["Body"].read()
            finally: response["Body"].close()
            if hashlib.sha256(checked).hexdigest() != descriptors[name]["sha256"] or len(checked) != len(data):
                fail(409,"derived_checksum_mismatch","Derived file verification failed")
        c.execute("UPDATE continuous_squeezes SET materialized=%s,updated_at=now() WHERE installation_id=%s AND id=%s",(Jsonb(descriptors),owner,row["id"]))
        return descriptors

@router.get("/{squeeze}/files/{name}")
def derived_file(squeeze: UUID, name: str, installation=Depends(require_installation)):
    return derived_file_response(installation["id"], squeeze, name, installation=installation)


def derived_file_response(owner_id, squeeze, name, installation=None):
    if name not in {"video.mp4","imu.jsonl","poses.jsonl","manifest.json"}: fail(404,"media_not_found","File not found")
    from app.main import storage, BUCKET
    with database() as c:
        if installation is not None: owner_locked(c,installation)
        else: c.execute("SELECT id FROM installations WHERE id=%s FOR UPDATE",(owner_id,)).fetchone()
        row = c.execute("SELECT * FROM continuous_squeezes WHERE installation_id=%s AND id=%s FOR UPDATE",(owner_id,squeeze)).fetchone()
        if not row or row["excluded"]: fail(404,"media_not_found","Squeeze not found")
        descriptors = materialize(c,owner_id,row)
    response=storage().get_object(Bucket=BUCKET,Key=f"derived/{owner_id}/{squeeze}/{name}")
    def chunks():
        try:
            while block:=response["Body"].read(1024*1024): yield block
        finally: response["Body"].close()
    return StreamingResponse(chunks(),media_type="video/mp4" if name.endswith('.mp4') else "application/json" if name.endswith('.json') else "application/x-ndjson",
        headers={"Content-Length":str(descriptors[name]["size"]),"X-Content-SHA256":descriptors[name]["sha256"],"Cache-Control":"private,no-store"})
