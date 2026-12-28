"""Notify from local updater state only. Never forward journal or Git text."""
import http.client
import json
import os
from pathlib import Path
import re
import subprocess
import sys

SYNC = Path("/var/lib/nixos-config-sync")
SENT = Path("/var/lib/nixos-config-alert/sent")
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


def notify(message, sent):
    if message is None:
        return
    if not message:
        sent.unlink(missing_ok=True)
    elif not sent.exists() or sent.read_text() != message:
        send(message)
        tmp = sent.with_suffix(".tmp")
        tmp.write_text(message)
        tmp.replace(sent)


if __name__ == "__main__":
    test = "--test" in sys.argv
    try:
        if test:
            send("✅ NixOS · тест уведомлений с домашнего сервера")
        else:
            status = subprocess.check_output(
                ["systemctl", "show", "-p", "ActiveState", "--value", UNIT], text=True).strip()
            notify(incident(SYNC, status), SENT)
    except Exception as error:
        # A failed optional unit can break the next NixOS switch. Retry via the timer.
        print("Telegram alert failed (" + type(error).__name__ + ")", file=sys.stderr)
        sys.exit(1 if test else 0)
