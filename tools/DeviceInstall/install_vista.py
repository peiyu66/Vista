#!/usr/bin/env python3
"""Verify or install a signed Vista preview build on one explicitly named Vision Pro."""

import argparse
from dataclasses import dataclass
import json
from pathlib import Path
import plistlib
import re
import subprocess
import sys
import tempfile
import time

BUNDLE = "org.peiyu66.Vista.BrowserPrototype"
DEVICE_ID = re.compile(
    r"(?:[0-9a-f]{8}-[0-9a-f]{16}|[0-9a-f]{8}(?:-[0-9a-f]{4}){3}-[0-9a-f]{12})",
    re.I,
)

class PreflightError(Exception):
    pass

@dataclass(frozen=True)
class Version:
    release: str
    build: str

    def __str__(self):
        return f"{self.release} ({self.build})"


def validate_package(app: Path, expected: Version):
    try:
        with (app / "Info.plist").open("rb") as file:
            plist = plistlib.load(file)
    except (OSError, ValueError, plistlib.InvalidFileException) as exc:
        raise PreflightError("讀不到安裝包的 Info.plist。") from exc
    version = Version(plist.get("CFBundleShortVersionString"), plist.get("CFBundleVersion"))
    if (
        not app.is_dir() or app.suffix != ".app"
        or plist.get("CFBundleIdentifier") != BUNDLE
        or plist.get("CFBundlePackageType") != "APPL"
        or plist.get("CFBundleSupportedPlatforms") != ["XROS"]
        or 7 not in plist.get("UIDeviceFamily", [])
        or version != expected
    ):
        raise PreflightError("不是指定版號、識別碼或平台的 Vista 實機安裝包。")
    try:
        check = subprocess.run(
            ["/usr/bin/codesign", "--verify", "--deep", "--strict", str(app)],
            capture_output=True, timeout=25, check=False,
        )
    except (OSError, subprocess.TimeoutExpired) as exc:
        raise PreflightError("無法核對安裝包簽章。") from exc
    if check.returncode:
        raise PreflightError("安裝包未通過深層簽章檢查。")


class DeviceCtl:
    def __init__(self, scratch: Path):
        self.scratch = scratch
        self.index = 0

    def run(self, args, timeout, *, read_json=False):
        self.index += 1
        out = self.scratch / f"{self.index}.json"
        command = ["/usr/bin/xcrun", "devicectl", *args, "--timeout", str(timeout)]
        if read_json:
            command += ["--json-output", str(out)]
        try:
            proc = subprocess.run(
                command, capture_output=True, text=True, errors="replace",
                timeout=timeout + 6, check=False,
            )
        except subprocess.TimeoutExpired:
            return None, "timeout", None
        except OSError:
            return None, "tool-unavailable", None
        raw = f"{proc.stdout}\n{proc.stderr}".lower()
        if proc.returncode != 0:
            if re.search(r"timed?\s*out|timeout", raw):
                kind = "timeout"
            elif re.search(r"device (?:is )?locked|passcode|unlock (?:the |your )?device", raw):
                kind = "reported-lock"
            else:
                kind = "command-error"
            return proc.returncode, kind, None
        if not read_json:
            return 0, "success", None
        try:
            data = json.loads(out.read_text())["result"]
            if not isinstance(data, dict):
                return 0, "invalid-json", None
            return 0, "success", data
        except (OSError, KeyError, ValueError, TypeError):
            return 0, "invalid-json", None

    def target(self, identifier):
        _, _, data = self.run(["list", "devices"], 12, read_json=True)
        if not data or not isinstance(data.get("devices"), list):
            raise PreflightError("無法讀取 Xcode 裝置清單，未安裝。")
        matches = []
        for row in data["devices"]:
            hardware = row.get("hardwareProperties", {})
            ids = [row.get("identifier"), hardware.get("udid")]
            if identifier.lower() in {v.lower() for v in ids if isinstance(v, str)}:
                matches.append(row)
        if len(matches) != 1:
            raise PreflightError("裝置 ID 無法唯一核對，未安裝。")
        row = matches[0]
        hw, conn = row.get("hardwareProperties", {}), row.get("connectionProperties", {})
        core = row.get("identifier")
        if (
            hw.get("platform", "").lower() not in {"visionos", "xros"}
            or not re.fullmatch(r"[0-9a-f]{8}-[0-9a-f]{16}", hw.get("udid", ""), re.I)
            or conn.get("transportType") in {None, "sameMachine"}
            or conn.get("pairingState") != "paired"
            or not isinstance(core, str) or not DEVICE_ID.fullmatch(core)
        ):
            raise PreflightError("指定目標不是已配對的實體 Vision Pro，未安裝。")
        # Pin the same canonical CoreDevice identity for every subsequent call.
        return core, hw["udid"]

    def installed(self, target):
        core, udid = target
        _, kind, data = self.run(["device", "info", "apps", "--device", core], 12, read_json=True)
        if kind != "success" or not isinstance(data.get("apps"), list):
            raise PreflightError("無法讀回實機 App 清單。")
        got = data.get("deviceIdentifier")
        if not isinstance(got, str) or got.lower() not in {core.lower(), udid.lower()}:
            raise PreflightError("讀回資料的裝置 ID 不符。")
        rows = [r for r in data["apps"] if r.get("bundleIdentifier") == BUNDLE]
        if not rows:
            return None
        if len(rows) != 1:
            raise PreflightError("讀回有重複的 Vista 識別碼，無法核對。")
        version, build = rows[0].get("version"), rows[0].get("bundleVersion")
        if not isinstance(version, str) or not isinstance(build, str) or not build.isdecimal():
            raise PreflightError("讀回版號格式不完整。")
        return Version(version, build)

    def install(self, target, app):
        _, kind, _ = self.run(["device", "install", "app", "--device", target[0], str(app)], 40)
        return kind

    def diagnostic(self, target):
        # Advisory only, never consulted as an installation or authorization gate.
        _, kind, data = self.run(["device", "info", "lockState", "--device", target[0]], 8, read_json=True)
        if kind == "success" and data.get("passcodeRequired") is True:
            print("目前讀到裝置鎖定；這個狀態本身不能證明安裝失敗原因。", file=sys.stderr)


def workflow(device, target, app, expected, *, apply=False, allow_downgrade=False, sleep=time.sleep):
    before = device.installed(target)
    if not apply:
        print(f"唯讀核對：實機 {before or '未安裝'}；安裝包 {expected}。未改動裝置。")
        return 0 if before == expected else 3
    if before == expected:
        print(f"實機已是 {expected}，沒有重裝。")
        return 0
    if before is not None and int(before.build) >= int(expected.build):
        if int(before.build) == int(expected.build) or not allow_downgrade:
            raise PreflightError("現有版號不低於指定版號，未覆蓋；回退須另行批准。")
    kind = device.install(target, app)  # Exactly one attempt per invocation.
    last = before
    readable = False
    for delay in (0, 2, 5):
        if delay:
            sleep(delay)
        try:
            last = device.installed(target)
        except PreflightError:
            continue
        readable = True
        if last == expected:
            if kind == "success":
                print(f"已安裝，實機確認 Vista {expected}。未啟動。")
            else:
                print(f"安裝命令未回成功，但實機已確認 Vista {expected}。未重裝、未啟動。")
            return 0
    if kind == "reported-lock":
        print("安裝工具有回報鎖定相關錯誤，請核對裝置後再試。", file=sys.stderr)
    elif kind == "timeout":
        print("安裝命令逾時；不會自動重裝。", file=sys.stderr)
    else:
        print("安裝未得到預期的裝置讀回。", file=sys.stderr)
    if readable:
        print(f"最後一次可讀版號：{last or '未安裝'}；未確認指定版。", file=sys.stderr)
    else:
        print("無法讀回實機版號，安裝結果未確認。", file=sys.stderr)
    device.diagnostic(target)
    return 4


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--app", type=Path, required=True)
    parser.add_argument("--device", required=True, help="exact hardware UDID or CoreDevice UUID")
    parser.add_argument("--version", required=True, help="expected CFBundleShortVersionString")
    parser.add_argument("--build", required=True, help="expected integer CFBundleVersion")
    parser.add_argument("--apply", action="store_true", help="install once, only after device-specific approval")
    parser.add_argument("--allow-downgrade", action="store_true", help="only for separately approved rollback")
    args = parser.parse_args()
    if not DEVICE_ID.fullmatch(args.device) or not re.fullmatch(r"[0-9]+", args.build):
        parser.error("須提供精確的裝置 ID 和數字 build。")
    if args.allow_downgrade and not args.apply:
        parser.error("--allow-downgrade 只能與 --apply 並用。")
    app, expected = args.app.expanduser().resolve(), Version(args.version, args.build)
    try:
        validate_package(app, expected)
        with tempfile.TemporaryDirectory(prefix="vista-install-") as directory:
            device = DeviceCtl(Path(directory))
            return workflow(device, device.target(args.device), app, expected,
                            apply=args.apply, allow_downgrade=args.allow_downgrade)
    except PreflightError as exc:
        print(str(exc), file=sys.stderr)
        return 2


if __name__ == "__main__":
    sys.exit(main())
