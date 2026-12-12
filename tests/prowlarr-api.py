"""Test-only Prowlarr API client. All credentials here are synthetic."""
import json
import sys
import time
import urllib.error
import urllib.request
import xml.etree.ElementTree as ET

BASE = "http://127.0.0.1:9696/api/v1/"
key = ET.parse("/var/lib/prowlarr/config.xml").getroot().findtext("ApiKey")
opener = urllib.request.build_opener(urllib.request.ProxyHandler({}))


def api(path, data=None, method=None):
    req = urllib.request.Request(
        BASE + path, data=None if data is None else json.dumps(data).encode(),
        method=method, headers={"X-Api-Key": key, "Content-Type": "application/json"},
    )
    with opener.open(req, timeout=90) as response:
        body = response.read()
        return json.loads(body) if body else None


def command(name):
    result = api("command", {"name": name})
    for _ in range(60):
        status = api("command/" + str(result["id"]))["status"]
        if status in ("completed", "failed", "aborted", "cancelled"):
            return status
        time.sleep(1)
    raise RuntimeError("Command did not complete")


def provider_test(path, implementation, fields):
    provider = next(p for p in api(path + "/schema")
                    if p["implementation"].lower() == implementation.lower())
    provider.update(name="VM fixture", enable=True, priority=1, tags=[])
    for field in provider["fields"]:
        if field["name"] in fields:
            field["value"] = fields[field["name"]]
    api(path + "/test", provider)


mode = sys.argv[1]
if mode == "seed":
    config = api("config/host")
    config.update(username="vm-test", password="fixture-only-password",
                  passwordConfirmation="fixture-only-password",
                  authenticationMethod="forms", authenticationRequired="disabledForLocalAddresses",
                  proxyEnabled=False, proxyType="http", proxyHostname="127.0.0.1",
                  proxyPort=1080, historyCleanupDays=17)
    api("config/host", config, "PUT")
    config = api("config/host")
    with open("/tmp/prowlarr-seed.json", "w") as file:
        json.dump({k: config[k] for k in ("username", "password", "apiKey",
                  "historyCleanupDays", "authenticationMethod", "authenticationRequired")}, file)
elif mode == "verify":
    config = api("config/host")
    with open("/tmp/prowlarr-seed.json") as file:
        saved = json.load(file)
    assert all(config[k] == v for k, v in saved.items()), "unrelated settings changed"
    assert config["proxyEnabled"] and config["proxyType"] == "socks5", "wrong proxy"
    assert config["proxyHostname"] == "127.0.0.1" and config["proxyPort"] == 1080
    assert config["proxyBypassLocalAddresses"]
    assert config["updateMechanism"] == "external" and not config["updateAutomatically"]
    assert api("system/status")["packageUpdateMechanism"] == "external"
elif mode == "update":
    assert command("ApplicationUpdateCheck") == "completed"
    # If the updater incorrectly enqueues an install, it fails on the store.
    assert not any(c["name"] == "ApplicationUpdate" for c in api("command")), "unexpected self-update"
elif mode == "health":
    assert command("CheckHealth") == "completed"
elif mode == "definitions":
    assert command("IndexerDefinitionUpdate") == "completed"
elif mode in ("local", "qbittorrent"):
    provider_test("downloadclient", "QBittorrent", {"host": "127.0.0.1",
                  "port": 8080, "category": "", "username": "", "password": ""})
    if mode == "local":
        provider_test("indexerProxy", "FlareSolverr", {"host": "http://127.0.0.1:8191", "requestTimeout": 60})
elif mode == "failure":
    assert command("ApplicationUpdateCheck") == "failed"
else:
    raise RuntimeError("Unknown test mode")
