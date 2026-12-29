"""Persist local updater incidents before attempting VPN-only delivery."""
from contextlib import contextmanager
import fcntl
import http.client
import json
import os
from pathlib import Path
import re
import subprocess
import sys

SYNC = Path("/var/lib/nixos-config-sync")
QUEUE = Path("/var/lib/nixos-config-alert/queue.json")
UNIT = "nixos-config-sync.service"
PHASES = {
    "preflight": "прервана предварительная проверка",
    "activating": "прервано применение конфигурации",
    "activation-failed": "ошибка применения конфигурации",
    "health-check": "прервана проверка сервисов",
    "health-failed": "после применения не прошла проверка сервисов или состояния системы",
    "build": "обе попытки сборки завершились ошибкой",
    "dry-activate": "ошибка пробной активации",
    "release": "для смены версии требуется ручное обновление",
}


def incident(state, status):
    if status in ("activating", "active", "deactivating", "reloading"):
        return None  # The updater also holds a temporary latch during normal operation.
    blocked = state / "blocked"
    failed = state / "failed-revision"
    if blocked.exists():
        fields = dict(line.split("=", 1) for line in blocked.read_text().splitlines() if "=" in line)
        phase = fields.get("phase")
        if phase == "manual-release-maintenance":
            return ""
        revision = fields.get("candidate_revision", "")
        reason = PHASES.get(phase, "обновление прервано") + "\nАвтообновления заблокированы."
    elif failed.exists():
        revision = failed.read_text().strip()
        detail = state / "failed-stage"
        stage = detail.read_text().strip() if detail.exists() else ""
        reason = PHASES.get(stage, "ошибка предварительной проверки") + "\nЭта ревизия пропускается."
    elif status == "failed":
        revision = ""
        reason = "ошибка проверки или загрузки конфигурации"
    else:
        return ""
    if re.fullmatch("[0-9a-f]{40,64}", revision):
        reason += "\nКоммит " + revision[:12]
    return "🔴 NixOS · " + reason + "\njournalctl -u " + UNIT + " -n 80 --no-pager"


def send(message):
    # Refuse even a manual invocation outside the VPN namespace, before DNS.
    if not os.path.samefile("/proc/self/ns/net", "/run/netns/ai-vpn"):
        raise RuntimeError("VPN namespace required")
    credentials = Path(os.environ["CREDENTIALS_DIRECTORY"]) / "telegram"
    token, chat = credentials.read_text().strip().splitlines()
    if not re.fullmatch(r"[0-9]+:[A-Za-z0-9_-]+", token) or not re.fullmatch(r"-?[0-9]+", chat):
        raise ValueError("Invalid credentials")
    connection = http.client.HTTPSConnection("api.telegram.org", timeout=15)
    try:
        connection.request("POST", "/bot" + token + "/sendMessage",
                           json.dumps({"chat_id": chat, "text": message}),
                           {"Content-Type": "application/json"})
        response = connection.getresponse()
        if response.status != 200 or json.load(response).get("ok") is not True:
            raise ValueError("Delivery rejected")
    finally:
        connection.close()


@contextmanager
def locked(path):
    with path.open("a") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX)
        yield


def load_queue(path):
    if path.exists():
        return json.loads(path.read_text())
    # Preserve deduplication if the previous implementation was activated.
    sent = path.with_name("sent")
    return {"current": sent.read_text() if sent.exists() else "", "pending": []}


def save_queue(path, state):
    tmp = path.with_suffix(".tmp")
    with tmp.open("w") as out:
        json.dump(state, out, ensure_ascii=False)
        out.flush()
        os.fsync(out.fileno())
    tmp.replace(path)
    fd = os.open(path.parent, os.O_RDONLY | os.O_DIRECTORY)
    try:
        os.fsync(fd)
    finally:
        os.close(fd)


def record(message, path):
    if message is None:
        return
    with locked(path.with_suffix(".lock")):
        state = load_queue(path)
        if state["current"] == message:
            return
        state["current"] = message
        if message and message not in state["pending"]:
            state["pending"].append(message)
        save_queue(path, state)


def deliver(path):
    # Only one sender; do not hold the state lock during network calls.
    with locked(path.with_suffix(".delivery-lock")):
        with locked(path.with_suffix(".lock")):
            pending = load_queue(path)["pending"]
        if not pending:
            return
        # Coalesce distinct incidents during an outage into one notification.
        # Leave space for Telegram's 4096-character limit, including emoji.
        batch = []
        size = 0
        for message in pending:
            if batch and size + len(message.encode("utf-16-le")) // 2 + 2 > 3500:
                break
            batch.append(message)
            size += len(message.encode("utf-16-le")) // 2 + 2
        text = "\n\n".join(batch)
        send(text)
        # Keep every pending incident until Telegram acknowledges delivery.
        with locked(path.with_suffix(".lock")):
            state = load_queue(path)
            state["pending"] = [message for message in state["pending"] if message not in batch]
            save_queue(path, state)


if __name__ == "__main__":
    test = "--test" in sys.argv
    try:
        if test:
            send("✅ NixOS · тест уведомлений с домашнего сервера")
        elif "--deliver" in sys.argv:
            deliver(QUEUE)
        else:
            status = subprocess.check_output(
                ["systemctl", "show", "-p", "ActiveState", "--value", UNIT], text=True).strip()
            record(incident(SYNC, status), QUEUE)
    except Exception as error:
        # A failed optional unit can break the next NixOS switch. Retry via the timer.
        print("Telegram alert failed (" + type(error).__name__ + ")", file=sys.stderr)
        sys.exit(1 if test else 0)
