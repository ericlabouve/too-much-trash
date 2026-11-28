"""Versioned archival reads; reviewers do not depend on internal S3 key layouts."""
import json
import hashlib
from uuid import UUID
from fastapi import APIRouter, Depends, Query
from fastapi.responses import StreamingResponse
from app.admin_auth import require_admin
from app.db import database
from app.onboarding import fail, require_installation
from app.squeeze_references import source_bytes, status

router = APIRouter(prefix="/api/v1", tags=["recording archive"])

def listing(owner=None, offset=0, limit=100):
    with database() as c:
        rows=c.execute("SELECT installation_id,id,complete,bundle_sha256,total_size,created_at,completed_at FROM continuous_recordings WHERE (%s::uuid IS NULL OR installation_id=%s::uuid) ORDER BY installation_id,id OFFSET %s LIMIT %s",(owner,owner,offset,limit+1)).fetchall()
    return {"schema":"tmt-recording-index-v1","items":rows[:limit],"next_offset":offset+limit if len(rows)>limit else None}

def metadata(owner, recording):
    with database() as c:
        row=c.execute("SELECT * FROM continuous_recordings WHERE installation_id=%s AND id=%s",(owner,recording)).fetchone()
        if not row: fail(404,"media_not_found","Recording not found")
        entries=c.execute("SELECT * FROM continuous_squeezes WHERE installation_id=%s AND recording_id=%s ORDER BY id",(owner,recording)).fetchall()
    manifest=json.loads(source_bytes(owner,recording,"session.json",row["files"])) if row["complete"] else None
    return {"schema":"tmt-recording-archive-v1","installation_id":owner,"recording_id":recording,
            "complete":row["complete"],"bundle_sha256":row["bundle_sha256"],"size_bytes":row["total_size"],
            "files":row["files"],"manifest":manifest,"squeezes":[status(r) for r in entries],
            "exclusion_state_sha256":hashlib.sha256(json.dumps([
                {"id":str(r["id"]),"excluded":r["excluded"],"revision":r["exclusion_revision"]} for r in entries
            ],sort_keys=True,separators=(",",":")).encode()).hexdigest()}

def file_response(owner, recording, name):
    from app.main import storage, BUCKET
    with database() as c:
        row=c.execute("SELECT * FROM continuous_recordings WHERE installation_id=%s AND id=%s",(owner,recording)).fetchone()
        if not row: fail(404,"media_not_found","Recording not found")
        if not row["complete"]: fail(409,"transfer_incomplete","Recording not complete")
        descriptor=row["files"].get(name)
        if not descriptor: fail(404,"media_not_found","File not found")
    response=storage().get_object(Bucket=BUCKET,Key=f"continuous/{owner}/{recording}/files/{name}")
    def chunks():
        try:
            while block:=response["Body"].read(1024*1024): yield block
        finally: response["Body"].close()
    return StreamingResponse(chunks(),media_type="video/mp4" if name.endswith('.mp4') else "application/json" if name.endswith('.json') else "application/x-ndjson",
        headers={"Content-Length":str(descriptor["size"]),"X-Content-SHA256":descriptor["sha256"],"Cache-Control":"private,no-store"})

@router.get("/continuous")
def own_list(offset: int=Query(0,ge=0),limit: int=Query(100,ge=1,le=200),installation=Depends(require_installation)):
    return listing(installation["id"],offset,limit)
@router.get("/continuous/{recording}/metadata")
def own_metadata(recording: UUID,installation=Depends(require_installation)): return metadata(installation["id"],recording)
@router.get("/continuous/{recording}/files/{name}")
def own_file(recording: UUID,name: str,installation=Depends(require_installation)): return file_response(installation["id"],recording,name)
@router.get("/admin/recordings",dependencies=[Depends(require_admin)])
def admin_list(offset: int=Query(0,ge=0),limit: int=Query(100,ge=1,le=200)): return listing(None,offset,limit)
@router.get("/admin/recordings/{owner}/{recording}",dependencies=[Depends(require_admin)])
def admin_metadata(owner: UUID,recording: UUID): return metadata(owner,recording)
@router.get("/admin/recordings/{owner}/{recording}/files/{name}",dependencies=[Depends(require_admin)])
def admin_file(owner: UUID,recording: UUID,name: str): return file_response(owner,recording,name)
@router.get("/admin/cleanup-sessions",dependencies=[Depends(require_admin)])
def admin_walks(offset: int=Query(0,ge=0),limit: int=Query(100,ge=1,le=200)):
    with database() as c: rows=c.execute("SELECT * FROM cleanup_sessions ORDER BY installation_id,id OFFSET %s LIMIT %s",(offset,limit+1)).fetchall()
    return {"schema":"tmt-walk-index-v1","items":rows[:limit],"next_offset":offset+limit if len(rows)>limit else None}
@router.get("/admin/squeezes",dependencies=[Depends(require_admin)])
def admin_squeezes(offset: int=Query(0,ge=0),limit: int=Query(100,ge=1,le=200)):
    with database() as c: rows=c.execute("SELECT * FROM continuous_squeezes ORDER BY installation_id,id OFFSET %s LIMIT %s",(offset,limit+1)).fetchall()
    return {"schema":"tmt-squeeze-index-v1","items":[{"installation_id":r["installation_id"],**status(r)} for r in rows[:limit]],"next_offset":offset+limit if len(rows)>limit else None}

@router.get("/admin/squeezes/{owner}/{squeeze}/files/{name}",dependencies=[Depends(require_admin)])
def admin_squeeze_file(owner: UUID,squeeze: UUID,name: str):
    from app.squeeze_references import derived_file_response
    return derived_file_response(owner,squeeze,name)

@router.get("/admin/recording-deletions",dependencies=[Depends(require_admin)])
def admin_deletions(offset: int=Query(0,ge=0),limit: int=Query(100,ge=1,le=200)):
    with database() as c:
        rows=c.execute("SELECT installation_id,recording_id,created_at,pending_keys IS NOT NULL AS cleanup_pending FROM continuous_deletions ORDER BY installation_id,recording_id OFFSET %s LIMIT %s",(offset,limit+1)).fetchall()
    return {"schema":"tmt-recording-deletions-v1","items":rows[:limit],"next_offset":offset+limit if len(rows)>limit else None}
