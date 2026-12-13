"""Tiny populated Immich fixture, shared API client from the recovery VM."""
import json
import sys
from pathlib import Path

from immich_api import (
    ADMIN, EDITOR, OWNER, PASSWORD, STATE, denied, login, request,
    sha, thumbnail, upload, verify, verify_original, wait_for,
)

def seed():
    request("auth/admin-sign-up", "POST", data={
        "email": ADMIN, "password": PASSWORD, "name": "VM admin",
    })
    admin = login(ADMIN)
    cfg = request("system-config", token=admin)
    cfg["machineLearning"]["enabled"] = False
    if "newVersionCheck" in cfg:
        cfg["newVersionCheck"]["enabled"] = False
    request("system-config", "PUT", admin, cfg)
    accounts = {}
    for email in (OWNER, EDITOR):
        accounts[email] = request("admin/users", "POST", admin, {
            "email": email, "password": PASSWORD, "name": email.split("@")[0],
            "shouldChangePassword": False, "notify": False, "isAdmin": False,
        })["id"]
    owner = login(OWNER)
    original = Path("/var/lib/immich-vm/managed.jpg")
    asset = upload(owner, original)
    denied(f"assets/{asset}/original", login(EDITOR))
    wait_for(lambda: thumbnail(owner, asset), "old-version thumbnail unavailable", 180)
    album = request("albums", "POST", owner, {
        "albumName": "VM family album", "assetIds": [asset],
        "albumUsers": [{"userId": accounts[EDITOR], "role": "editor"}],
    })["id"]
    STATE.write_text(json.dumps({
        "accounts": accounts, "asset": asset, "album": album,
        "sha": sha(original.read_bytes()),
    }))
    STATE.chmod(0o600)
    verify(False)

def check():
    verify(False)
    state = json.loads(STATE.read_text())
    if "newAsset" in state:
        verify_original(login(EDITOR), state["newAsset"], state["newSha"])
        denied(f'assets/{state["newAsset"]}/original', login(OWNER))

def add():
    state = json.loads(STATE.read_text())
    editor = login(EDITOR)
    original = Path("/var/lib/immich-vm/after.jpg")
    asset = upload(editor, original)
    wait_for(lambda: thumbnail(editor, asset), "new-version thumbnail unavailable", 180)
    state.update(newAsset=asset, newSha=sha(original.read_bytes()))
    STATE.write_text(json.dumps(state))
    check()

if __name__ == "__main__":
    {"seed": seed, "check": check, "add": add}[sys.argv[1]]()
