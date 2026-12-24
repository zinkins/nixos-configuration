"""Test-only Immich HTTP client for the isolated VM. No real credentials."""
import hashlib
import json
import sys
import time
import urllib.error
import urllib.request
import uuid
from pathlib import Path

BASE = "http://127.0.0.1:2283/api/"
PASSWORD = "vm-only-password-123"
ADMIN = "admin@example.invalid"
OWNER = "owner@example.invalid"
EDITOR = "editor@example.invalid"
STATE = Path("/var/lib/immich-vm-state.json")
opener = urllib.request.build_opener(urllib.request.ProxyHandler({}))


def request(path, method="GET", token=None, data=None, content_type=None, raw=False):
    headers = {}
    if token:
        headers["Authorization"] = "Bearer " + token
    if isinstance(data, dict):
        data = json.dumps(data).encode()
        content_type = "application/json"
    if content_type:
        headers["Content-Type"] = content_type
    req = urllib.request.Request(BASE + path, data=data, headers=headers, method=method)
    try:
        with opener.open(req, timeout=30) as resp:
            body = resp.read()
            return body if raw else json.loads(body) if body else None
    except urllib.error.HTTPError as exc:
        # Never log Authorization headers or credentials.
        raise RuntimeError(f"{method} {path}: HTTP {exc.code}: {exc.read().decode(errors='replace')[:500]}") from exc


def denied(path, token=None):
    try:
        request(path, token=token)
    except RuntimeError as exc:
        assert any(f"HTTP {code}:" in str(exc) for code in (401, 403, 404)), str(exc)
    else:
        raise AssertionError("Unexpected permission to access " + path)


def login(email):
    return request("auth/login", "POST", data={"email": email, "password": PASSWORD})["accessToken"]


def wait_for(fn, message, seconds=120):
    end = time.monotonic() + seconds
    last = None
    while time.monotonic() < end:
        try:
            if result := fn():
                return result
        except (RuntimeError, OSError) as exc:
            last = exc
        time.sleep(2)
    raise RuntimeError(f"{message}: {last}")


def upload(token, file):
    boundary = "immich-vm-" + uuid.uuid4().hex
    parts = []
    for name in ("fileCreatedAt", "fileModifiedAt"):
        parts.append(f'--{boundary}\r\nContent-Disposition: form-data; name="{name}"\r\n\r\n2026-01-02T03:04:05.000Z\r\n'.encode())
    parts.append(f'--{boundary}\r\nContent-Disposition: form-data; name="assetData"; filename="{file.name}"\r\nContent-Type: image/jpeg\r\n\r\n'.encode())
    parts += [file.read_bytes(), f"\r\n--{boundary}--\r\n".encode()]
    return request("assets", "POST", token, b"".join(parts), "multipart/form-data; boundary=" + boundary)["id"]


def sha(data):
    return hashlib.sha256(data).hexdigest()


def verify_original(token, asset, expected):
    assert sha(request(f"assets/{asset}/original", token=token, raw=True)) == expected


def thumbnail(token, asset):
    data = request(f"assets/{asset}/thumbnail?size=thumbnail", token=token, raw=True)
    # JPEG, PNG or WebP, not a JSON error or the empty response.
    return len(data) > 32 and (data[:2] == b"\xff\xd8" or data[:8] == b"\x89PNG\r\n\x1a\n" or (data[:4] == b"RIFF" and data[8:12] == b"WEBP"))


def setup():
    request("auth/admin-sign-up", "POST", data={"email": ADMIN, "password": PASSWORD, "name": "VM admin"})
    admin = login(ADMIN)
    # Disable only model-dependent jobs: the VM has no external model downloads.
    cfg = request("system-config", token=admin)
    cfg["machineLearning"]["enabled"] = False
    if "newVersionCheck" in cfg:
        cfg["newVersionCheck"]["enabled"] = False
    request("system-config", "PUT", admin, cfg)
    accounts = {}
    for email, name in ((OWNER, "VM owner"), (EDITOR, "VM editor")):
        user = request("admin/users", "POST", admin, {"email": email, "password": PASSWORD,
                       "name": name, "shouldChangePassword": False, "notify": False, "isAdmin": False})
        accounts[email] = user["id"]
    owner, editor = login(OWNER), login(EDITOR)
    file = Path("/var/lib/immich-vm/managed.jpg")
    asset = upload(owner, file)
    # A private original is not accessible to another normal account.
    denied(f"assets/{asset}/original", editor)
    denied(f"assets/{asset}/original")
    verify_original(owner, asset, sha(file.read_bytes()))
    # Duplicate uploads must return the original asset ID.
    assert upload(owner, file) == asset
    album = request("albums", "POST", owner, {"albumName": "VM family album", "assetIds": [asset],
                    "albumUsers": [{"userId": accounts[EDITOR], "role": "editor"}]})["id"]
    verify_original(editor, asset, sha(file.read_bytes()))
    library = request("libraries", "POST", admin, {"ownerId": accounts[OWNER], "name": "VM archive",
                      "importPaths": ["/mnt/immich-family-archive"]})["id"]
    request(f"libraries/{library}/scan", "POST", admin)
    # Let thumbnail generation overlap the album and library API work.
    wait_for(lambda: thumbnail(owner, asset), "thumbnail was not generated", 180)
    wait_for(lambda: request(f"libraries/{library}/statistics", token=admin)["total"] == 1,
             "external library not indexed", 180)
    STATE.write_text(json.dumps({"accounts": accounts, "asset": asset, "album": album, "library": library,
                                "sha": sha(file.read_bytes())}))
    STATE.chmod(0o600)


def verify(include_archive=True):
    state = json.loads(STATE.read_text())
    owner, editor = login(OWNER), login(EDITOR)
    for token in (owner, editor):
        album = request("albums/" + state["album"], token=token)
        assert album["albumName"] == "VM family album" and album["assetCount"] == 1, album
        roles = {a["user"]["id"]: a["role"] for a in album["albumUsers"]}
        assert roles[state["accounts"][EDITOR]] == "editor", roles
        verify_original(token, state["asset"], state["sha"])
    if include_archive:
        admin = login(ADMIN)
        assert request(f'libraries/{state["library"]}/statistics', token=admin)["total"] == 1


def offline_upload():
    state = json.loads(STATE.read_text())
    token = login(EDITOR)
    file = Path("/var/lib/immich-vm/offline.jpg")
    asset = upload(token, file)
    wait_for(lambda: thumbnail(token, asset), "offline upload thumbnail missing", 180)
    verify_original(token, asset, sha(file.read_bytes()))
    denied(f"assets/{asset}/original", login(OWNER))
    state.update(offlineAsset=asset, offlineSha=sha(file.read_bytes()))
    STATE.write_text(json.dumps(state))


if __name__ == "__main__":
    mode = sys.argv[1]
    if mode == "setup":
        setup()
    elif mode == "verify":
        verify()
    elif mode == "verify-offline":
        verify(False)
        offline_upload()
    elif mode == "verify-restored":
        verify()
        state = json.loads(STATE.read_text())
        verify_original(login(EDITOR), state["offlineAsset"], state["offlineSha"])
    else:
        raise ValueError(mode)
