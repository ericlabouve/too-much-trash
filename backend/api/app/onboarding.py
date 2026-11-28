"""Invite-only installation access. This is authentication, not app attestation."""

import hashlib
import os
import secrets
import time
from uuid import UUID, uuid4

from fastapi import APIRouter, Depends, HTTPException, Request, Response
from pydantic import BaseModel, Field

from app.admin_auth import require_admin
from app.db import database
from app.invite_words import generate_invite_code, normalize_invite_code

router = APIRouter(prefix="/api/v1")
ACCESS_SECONDS = 900
REFRESH_SECONDS = 2592000
INVITE_GENERATION_ATTEMPTS = 16


def fail(status: int, code: str, message: str, headers=None):
    raise HTTPException(status, {"code": code, "message": message}, headers=headers)


def digest(value: str) -> str:
    return hashlib.sha256(value.encode()).hexdigest()


def throttle(bucket: str, limit: int):
    """Global DB-backed fixed windows; works across API processes, no trusted-IP assumption."""
    window = int(time.time()) // 60
    with database() as connection:
        connection.execute("DELETE FROM auth_rate_limits WHERE window_id < %s", (window - 2,))
        row = connection.execute(
            """INSERT INTO auth_rate_limits(bucket, window_id, attempts) VALUES (%s, %s, 1)
               ON CONFLICT (bucket, window_id) DO UPDATE SET attempts = auth_rate_limits.attempts + 1
               RETURNING attempts""", (bucket, window),
        ).fetchone()
    if row["attempts"] > limit:
        fail(429, "rate_limited", "Try again later", {"Retry-After": str(60 - int(time.time()) % 60)})


def no_store(response: Response):
    response.headers["Cache-Control"] = "no-store"


def require_admin_write(request: Request):
    require_admin(request)
    # Browser cross-origin forms cannot supply this header; CORS is not enabled.
    if request.headers.get("X-TMT-Admin") != "1":
        fail(403, "admin_header_required", "Admin mutation header required")


class UploadQuota(BaseModel):
    quota_bytes: int = Field(ge=1, le=107374182400, strict=True)
    quota_uploads: int = Field(ge=1, le=10000, strict=True)


class InviteCreate(BaseModel):
    label: str = Field(min_length=1, max_length=80)
    expires_in_hours: int = Field(default=24, ge=1, le=168)
    quota_bytes: int = Field(default=1073741824, ge=1, le=107374182400)
    quota_uploads: int = Field(default=100, ge=1, le=10000)


class Enrollment(BaseModel):
    invite_code: str = Field(min_length=1, max_length=256)
    installation_name: str = Field(default="iPhone", min_length=1, max_length=80)


class Refresh(BaseModel):
    refresh_token: str = Field(min_length=1, max_length=256)


class DevelopmentKeyCreate(BaseModel):
    label: str = Field(min_length=1, max_length=80)


class DevelopmentEnrollment(BaseModel):
    key: str = Field(min_length=1, max_length=256)


def development_keys_enabled():
    return os.environ.get("TMT_DEVELOPMENT_KEYS", "false").lower() == "true"


def require_development_keys():
    if not development_keys_enabled():
        fail(404, "not_found", "Not found")


@router.post("/admin/development-keys", status_code=201, dependencies=[Depends(require_admin_write), Depends(require_development_keys)])
def create_development_key(payload: DevelopmentKeyCreate, response: Response):
    no_store(response)
    if not payload.label.strip():
        fail(400, "validation", "Label is required")
    key = secrets.token_urlsafe(32)
    with database() as connection:
        row = connection.execute(
            "INSERT INTO development_keys (id, key_hash, label) VALUES (%s,%s,%s) RETURNING id,label,created_at",
            (uuid4(), digest(key), payload.label.strip()),
        ).fetchone()
    return {**row, "key": key}


@router.get("/admin/development-keys", dependencies=[Depends(require_admin), Depends(require_development_keys)])
def list_development_keys(response: Response):
    no_store(response)
    with database() as connection:
        return connection.execute("""SELECT k.id,k.label,k.created_at,k.last_used_at,k.revoked_at,
            count(i.id) AS installation_count FROM development_keys k
            LEFT JOIN installations i ON i.development_key_id=k.id
            GROUP BY k.id ORDER BY k.created_at DESC LIMIT 200""").fetchall()


@router.post("/admin/development-keys/{key_id}/revoke", status_code=204, dependencies=[Depends(require_admin_write), Depends(require_development_keys)])
def revoke_development_key(key_id: UUID):
    with database() as connection:
        row = connection.execute("UPDATE development_keys SET revoked_at=COALESCE(revoked_at,now()) WHERE id=%s RETURNING id", (key_id,)).fetchone()
    if not row:
        fail(404, "not_found", "Not found")


@router.post("/admin/development-enroll", status_code=201, dependencies=[Depends(require_development_keys)])
def development_enroll(payload: DevelopmentEnrollment, response: Response):
    no_store(response)
    throttle("development_enroll", 10)
    installation_id, invite_id, refresh = uuid4(), uuid4(), secrets.token_urlsafe(32)
    with database() as connection:
        key = connection.execute("SELECT id,label FROM development_keys WHERE key_hash=%s AND revoked_at IS NULL FOR UPDATE", (digest(payload.key),)).fetchone()
        if not key:
            fail(401, "key_invalid", "Development key is invalid or revoked")
        connection.execute("UPDATE development_keys SET last_used_at=now() WHERE id=%s", (key["id"],))
        connection.execute("""INSERT INTO invitations(id,code_hash,label,expires_at,quota_bytes,quota_uploads,redeemed_at)
            VALUES (%s,%s,%s,now(),%s,%s,now())""", (invite_id, digest(secrets.token_urlsafe(32)), key["label"], 1073741824, 100))
        connection.execute("""INSERT INTO installations(id,invitation_id,installation_name,refresh_hash,refresh_expires_at,quota_bytes,quota_uploads,development_key_id)
            VALUES (%s,%s,'Admin iPhone',%s,now()+%s*interval '1 second',%s,%s,%s)""", (installation_id, invite_id, digest(refresh), REFRESH_SECONDS, 1073741824, 100, key["id"]))
        access = mint_access(connection, installation_id)
    return {**access, "installation_id": installation_id, "refresh_token": refresh, "refresh_expires_in": REFRESH_SECONDS}


def mint_access(connection, installation_id):
    token = secrets.token_urlsafe(32)
    connection.execute("DELETE FROM access_tokens WHERE expires_at <= now()")
    connection.execute(
        "INSERT INTO access_tokens VALUES (%s, %s, now() + %s * interval '1 second')",
        (digest(token), installation_id, ACCESS_SECONDS),
    )
    return {"access_token": token, "token_type": "Bearer", "expires_in": ACCESS_SECONDS}


@router.post("/admin/invites", status_code=201, dependencies=[Depends(require_admin_write)])
def create_invite(payload: InviteCreate, response: Response):
    no_store(response)
    with database() as connection:
        for _ in range(INVITE_GENERATION_ATTEMPTS):
            code = generate_invite_code()
            row = connection.execute(
                """INSERT INTO invitations(id, code_hash, label, expires_at, quota_bytes, quota_uploads)
                   VALUES (%s, %s, %s, now() + %s * interval '1 hour', %s, %s)
                   ON CONFLICT (code_hash) DO NOTHING
                   RETURNING id, label, expires_at, quota_bytes, quota_uploads""",
                (uuid4(), digest(code), payload.label, payload.expires_in_hours,
                 payload.quota_bytes, payload.quota_uploads),
            ).fetchone()
            if row:
                return {**row, "invite_code": code}
    fail(503, "invite_generation_unavailable", "Could not allocate unique invite words; try again later")


@router.get("/admin/invites", dependencies=[Depends(require_admin)])
def list_invites(response: Response):
    no_store(response)
    with database() as connection:
        return connection.execute(
            """SELECT id, label, expires_at, quota_bytes, quota_uploads, created_at,
               redeemed_at, revoked_at FROM invitations ORDER BY created_at DESC LIMIT 200"""
        ).fetchall()


@router.post("/admin/invites/{invite_id}/revoke", status_code=204,
             dependencies=[Depends(require_admin_write)])
def revoke_invite(invite_id: UUID):
    with database() as connection:
        row = connection.execute(
            "UPDATE invitations SET revoked_at = COALESCE(revoked_at, now()) WHERE id = %s RETURNING id",
            (invite_id,),
        ).fetchone()
    if not row:
        fail(404, "invite_not_found", "Invitation not found")


@router.get("/admin/installations", dependencies=[Depends(require_admin)])
def list_installations(response: Response):
    no_store(response)
    with database() as connection:
        return connection.execute(
            """SELECT i.id,i.invitation_id,i.development_key_id,i.installation_name,i.created_at,i.revoked_at,
               i.refresh_expires_at,i.quota_bytes,i.quota_uploads,i.used_bytes,i.used_uploads,
               v.label AS tester_label FROM installations i
               JOIN invitations v ON v.id=i.invitation_id
               ORDER BY i.created_at DESC LIMIT 200"""
        ).fetchall()


@router.post("/admin/installations/{installation_id}/revoke", status_code=204,
             dependencies=[Depends(require_admin_write)])
def revoke_installation(installation_id: UUID):
    with database() as connection:
        row = connection.execute(
            "UPDATE installations SET revoked_at = COALESCE(revoked_at, now()) WHERE id = %s RETURNING id",
            (installation_id,),
        ).fetchone()
    if not row:
        fail(404, "installation_not_found", "Installation not found")


@router.post("/admin/installations/{installation_id}/quota", status_code=204,
             dependencies=[Depends(require_admin_write)])
def update_installation_quota(installation_id: UUID, quota: UploadQuota):
    from app.episode_transfer import reserved

    with database() as connection:
        installation = connection.execute(
            """SELECT used_bytes, used_uploads, development_key_id FROM installations
               WHERE id=%s AND revoked_at IS NULL FOR UPDATE""",
            (installation_id,),
        ).fetchone()
        if not installation:
            fail(404, "installation_not_found", "Active installation not found")
        if installation["development_key_id"] is not None:
            fail(409, "quota_unlimited", "Development installations have unlimited quota")
        pending_bytes, pending_count = reserved(connection, installation_id)
        if (quota.quota_bytes < installation["used_bytes"] + pending_bytes
                or quota.quota_uploads < installation["used_uploads"] + pending_count):
            fail(409, "quota_below_usage", "Quota cannot be lower than used and reserved capacity")
        connection.execute(
            "UPDATE installations SET quota_bytes=%s, quota_uploads=%s WHERE id=%s",
            (quota.quota_bytes, quota.quota_uploads, installation_id),
        )


@router.post("/admin/invites/{invite_id}/quota", status_code=204, dependencies=[Depends(require_admin_write)])
def update_invite_quota(invite_id: UUID, quota: UploadQuota):
    with database() as connection:
        invite = connection.execute(
            """UPDATE invitations SET quota_bytes=%s, quota_uploads=%s
               WHERE id=%s AND redeemed_at IS NULL AND revoked_at IS NULL AND expires_at > now()
               RETURNING id""",
            (quota.quota_bytes, quota.quota_uploads, invite_id),
        ).fetchone()
    if not invite:
        fail(404, "invite_not_found", "Available invitation not found")


@router.post("/auth/enroll", status_code=201)
def enroll(payload: Enrollment, response: Response):
    no_store(response)
    code = normalize_invite_code(payload.invite_code)
    if code is None:
        fail(400, "invite_invalid", "Invite is invalid or no longer available")
    installation_id, refresh = uuid4(), secrets.token_urlsafe(32)
    with database() as connection:
        invite = connection.execute(
            """UPDATE invitations SET redeemed_at = now()
               WHERE code_hash = %s AND expires_at > now() AND revoked_at IS NULL
               AND redeemed_at IS NULL RETURNING id, quota_bytes, quota_uploads""",
            (digest(code),),
        ).fetchone()
        if not invite:
            fail(400, "invite_invalid", "Invite is invalid or no longer available")
        connection.execute(
            """INSERT INTO installations(id, invitation_id, installation_name, refresh_hash,
               refresh_expires_at, quota_bytes, quota_uploads)
               VALUES (%s, %s, %s, %s, now() + %s * interval '1 second', %s, %s)""",
            (installation_id, invite["id"], payload.installation_name, digest(refresh),
             REFRESH_SECONDS, invite["quota_bytes"], invite["quota_uploads"]),
        )
        access = mint_access(connection, installation_id)
    return {**access, "installation_id": installation_id, "refresh_token": refresh,
            "refresh_expires_in": REFRESH_SECONDS}


@router.post("/auth/token")
def refresh_access(payload: Refresh, response: Response):
    throttle("refresh", 120)
    no_store(response)
    with database() as connection:
        row = connection.execute(
            "SELECT id, revoked_at, refresh_expires_at > now() AS valid FROM installations WHERE refresh_hash = %s FOR UPDATE",
            (digest(payload.refresh_token),),
        ).fetchone()
        if row and row["revoked_at"]:
            fail(401, "access_revoked", "Installation access has been revoked")
        if not row or not row["valid"]:
            fail(401, "refresh_invalid", "Refresh credential is invalid or expired")
        return mint_access(connection, row["id"])


@router.post("/auth/end-session")
def end_session(payload: Refresh, response: Response):
    no_store(response)
    # Possession of this installation's strong secret authenticates ONLY
    # revocation. Keep recognizing it after expiry/revocation for lost-response
    # retries; this endpoint never grants access or needs an admin session.
    with database() as connection:
        row = connection.execute(
            """UPDATE installations SET revoked_at=COALESCE(revoked_at,now())
               WHERE refresh_hash=%s RETURNING id""", (digest(payload.refresh_token),),
        ).fetchone()
        if not row:
            fail(401, "refresh_invalid", "Session credential is invalid")
    return {"installation_id": str(row["id"]), "revoked": True}


def require_installation(request: Request):
    scheme, _, token = request.headers.get("Authorization", "").partition(" ")
    if scheme.lower() != "bearer" or not token or len(token) > 256:
        fail(401, "access_invalid", "Bearer access credential required")
    with database() as connection:
        row = connection.execute(
            """SELECT i.*, t.expires_at > now() AS access_valid FROM access_tokens t
               JOIN installations i ON i.id = t.installation_id WHERE t.token_hash = %s""",
            (digest(token),),
        ).fetchone()
    if row and row["revoked_at"]:
        fail(401, "access_revoked", "Installation access has been revoked")
    if not row or not row["access_valid"]:
        fail(401, "access_invalid", "Access credential is invalid or expired")
    return row


@router.get("/auth/me")
def me(response: Response, installation=Depends(require_installation)):
    no_store(response)
    return {"installation_id": installation["id"], "media_contract_version": 1, "episode_contract_version": 1, "resumable_episode_contract_version": 1, "continuous_recording_contract_version": 1, "squeeze_reference_contract_version": 1, "cleanup_session_contract_version": 1,
            "development_session": installation["development_key_id"] is not None,
            "development_continuous_delete_version": 1 if installation["development_key_id"] is not None and development_keys_enabled() else None,
            "development_video_delete_version": 1 if installation["development_key_id"] is not None and development_keys_enabled() else None, **{
        key: installation[key] for key in
        ("installation_name", "quota_bytes", "quota_uploads", "used_bytes", "used_uploads")}}


@router.get("/admin/reachability")
def reachability(response: Response):
    # Caddy exposes this ONLY on the private admin listener, never the public API.
    no_store(response)
    return {"service": "too-much-trash-admin", "version": 1}
