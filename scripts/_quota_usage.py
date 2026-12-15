"""Shared, read-only quota display for the isolated Python entry points."""
import argparse
import json
import math
import subprocess
import sys
import time
import unicodedata
from datetime import datetime, timedelta, timezone
from pathlib import Path

ROOT = Path.home() / "Library/Application Support/Swivel"
APP = "Swivel Sync.app/Contents/MacOS/Swivel"
SERVICES = {"codex": "Codex", "antigravity": "Antigravity", "gemini-web2api": "Gemini Web", "claude": "Claude", "xai": "xAI", "opencode-go": "OpenCode", "quick": "Quick"}
API_SERVICES = {"ollama": "Ollama", "openAI": "OpenAI", "claudeGrant": "Claude", "deepseek": "DeepSeek", "gemini": "Gemini",
                "exa": "Exa", "parallel": "Parallel", "opencode": "OpenCode Go", "deeprelay": "DeepRelay"}
WINDOWS = {"five_hour": "5h", "weekly": "7d", "seven_day": "7d", "seven_day_fable": "Fable", "monthly": "M"}
RANKS = {"five_hour": 0, "weekly": 1, "seven_day": 1, "seven_day_fable": 2, "monthly": 3}


def parse(value):
    try:
        if isinstance(value, str):
            result = datetime.fromisoformat(value.replace("Z", "+00:00"))
            return result if result.tzinfo else result.replace(tzinfo=timezone.utc)
        # Also accept Foundation's default Date Codable reference date.
        if isinstance(value, (int, float)) and not isinstance(value, bool):
            return datetime(2001, 1, 1, tzinfo=timezone.utc) + timedelta(seconds=value)
    except (ValueError, OverflowError, TypeError):
        pass
    return None


def clean(value):
    """Keep each stored label/error on one plain-text terminal line."""
    return " ".join("".join(c if c.isprintable() else " " for c in str(value)).split())


def load(path):
    try:
        data = json.loads(path.read_text(encoding="utf-8"))
        return data if isinstance(data, dict) else None
    except (OSError, ValueError):
        return None


def until(value, now, missing="—"):
    date = parse(value)
    if not date:
        return missing
    seconds = (date - now).total_seconds()
    if seconds <= 0:
        return "due"
    if seconds < 3600:
        return f"{int(seconds // 60)}m"
    if seconds < 86400:
        hours, minutes = int(seconds // 3600), int(seconds % 3600 // 60)
        return f"{hours}h {minutes}m" if minutes else f"{hours}h"
    days, hours = int(seconds // 86400), int(seconds % 86400 // 3600)
    return f"{days}d {hours}h" if hours else f"{days}d"


def ago(value, now, minutes_only=False):
    date = parse(value)
    if not date:
        return "尚未查询"
    seconds = max(0, (now - date).total_seconds())
    if seconds < 60:
        return "刚刚"
    if minutes_only or seconds < 3600:
        return f"{int(seconds // 60)} 分钟前"
    return f"{int(seconds // 3600)} 小时前"


def pad(value, columns):
    value = clean(value)
    return value + " " * (columns - width(value))


def width(value):
    return sum(2 if unicodedata.east_asian_width(c) in "WF" else 0 if unicodedata.combining(c) else 1 for c in clean(value))


def configuration(state, field):
    # Only project display metadata; never inspect URLs, grants or credentials.
    keys = ("id", "name")
    if field in ("localLogins", "apiSources"):
        keys += ("kind",)
    if field == "apiSources":
        keys += ("expiresAt",)
    return [{key: source[key] for key in keys if key in source}
            for source in state.get(field, []) if isinstance(source, dict) and isinstance(source.get("id"), str)
            and not (field == "localLogins" and source.get("usageDisabled"))]


def sweep(data, kind):
    data = data or {}
    return data.get("sweep") if kind == "claude" else (data.get("sweeps") or {}).get(kind)


def refresh(path, kind, old, timeout):
    def succeeds(command):
        try:
            return subprocess.run(command, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL).returncode == 0
        except OSError:
            return False

    if not succeeds(["pgrep", "-f", APP]):
        return old, "（Swivel Sync 没开，显示的是上次的数据）"
    previous = sweep(old, kind)
    notification = "com.uhovohu.swivel-sync.refresh" + ("" if kind == "claude" else "-" + kind)
    if succeeds(["notifyutil", "-p", notification]):
        deadline = time.monotonic() + timeout
        seen = None
        while (remaining := deadline - time.monotonic()) > 0:
            time.sleep(min(0.3, remaining))
            try:
                info = path.stat()
            except OSError:
                seen = None
                continue
            stamp = info.st_dev, info.st_ino, info.st_mtime_ns, info.st_size
            if stamp != seen:
                data = load(path)
                if sweep(data, kind) not in (None, "", previous):
                    return data, None
                seen = stamp if data is not None else None
        latest = load(path)
        if sweep(latest, kind) not in (None, "", previous):
            return latest, None
    else:
        latest = load(path)
    return (latest if kind == "claude" else latest or old), "（刷新超时，显示的是上次的数据）"


def claude_output(data, now):
    def cell(window):
        if not window:
            return f"{'—':>4}  {'':<7}"
        return f"{window['pct']:>3}%  {until(window.get('resetsAt'), now, missing=''):<7}"

    rows = [row for row in data.get("accounts", []) if not row.get("off")]
    width = max([len(r["name"]) for r in rows] + [4])
    print("Claude 用量")
    print(f"  {'账号':<{width - 2}}  {'5h':>4}  {'':<7}  {'7d':>4}  {'':<7}  查询时间")
    for r in rows:
        mark = "✓" if r.get("active") else " "
        print(f"{mark} {r['name']:<{width}}  {cell(r.get('fiveHour'))}  {cell(r.get('sevenDay'))}  {ago(r.get('fetchedAt'), now, minutes_only=True)}")
        if r.get("error"):
            print(f"    上次查询失败：{clean(r['error'])}")


def group_name(raw):
    if raw == "Gemini Models":
        return "Gemini"
    if "argon" in raw.lower():
        return "Argon"
    if "claude" in raw.lower() or "gpt" in raw.lower():
        return "Claude / GPT"
    return raw


def quota_row(label, bucket, now):
    remaining = bucket.get("remainingFraction")
    if isinstance(remaining, (int, float)) and math.isfinite(remaining):
        percent = f"{math.floor(max(0, min(1, 1 - remaining)) * 100 + 0.5)}%"
    else:
        percent = "—"
    return label, percent, until(bucket.get("resetTime"), now)


def print_quota_rows(rows, limited=()):
    label_width = max([width(row[0]) for row in rows] + [5])
    for label, percent, reset in rows:
        status = "  限流中" if label in limited else ""
        print(f"    {pad(label, label_width)}  {percent:>4}  重置 {reset}{status}")


def subscription_output(data, sources, now, kind, quick_sources=()):
    lists = data.get("cpaLists", {})
    records = data.get("records", {})
    local = kind == "local"
    title = "CLI" if local else "CPA"
    if local:
        # One group per tool (AGY …); the main login is marked, account homes show the email alone.
        lists = {}
        for source in sources:
            kind_name = source.get("kind", "")
            mark = "" if ":" in source["id"] else " · 主登录"
            lists.setdefault(kind_name, {"accounts": []})["accounts"].append(
                {"id": source["id"], "kind": kind_name, "email": f"{source.get('name') or source['id']}{mark}"})
        sources = [{"id": k, "name": "AGY" if k == "antigravity" else k.upper()} for k in lists]
    elif not sources:
        # A missing configuration still leaves the cached CPA accounts readable.
        sources = [{"id": identifier} for identifier in lists]
    print(f"{title} 用量（已用）")
    if not sources and not quick_sources:
        print(f"尚无 {title} 数据")
    groups = [(source, kind, lists) for source in sources]
    groups.extend((source, "quick", data.get("quickLists") or {}) for source in quick_sources)
    for source, source_kind, source_lists in groups:
        identifier = source["id"]
        account_list = source_lists.get(identifier, {})
        print(f"\n{clean(source.get('name') or identifier)}")
        if account_list.get("error"):
            print(f"  账号列表查询失败：{clean(account_list['error'])}")
        entries = account_list.get("accounts") or []
        disabled_ids = set(account_list.get("usageDisabled") or [])
        ranks = {}
        for index, account in enumerate(account_list.get("accountOrder") or []):
            ranks.setdefault(account, index)
        entries = sorted(entries, key=lambda entry: ranks.get(entry["id"], math.inf))
        if not entries:
            print("  没有账号" if account_list.get("accounts") is not None else "  尚未查询")
        for entry in entries:
            account_id = entry["id"]
            if account_id in disabled_ids:
                continue
            key = f"local/{account_id}" if local else f"{source_kind}/{identifier}/{account_id}"
            record = records.get(key, {})
            kind = entry.get("kind", "").lower()
            service = SERVICES.get(kind, entry.get("kind") or "未知服务")
            plan = f"{clean(record['plan'])}  " if record.get("plan") else ""
            print(f"  {clean(service)}  {plan}"
                  f"{clean(entry.get('email') or account_id)}  {ago(record.get('fetchedAt'), now)}")
            if record.get("error"):
                print(f"    上次查询失败：{clean(record['error'])}")
                if kind == "quick":
                    continue
            rows = []
            for group in record.get("groups") or []:
                buckets = group.get("buckets") or []
                if kind in SERVICES:
                    buckets = sorted(buckets, key=lambda b: RANKS.get(b.get("window"), 4))
                for bucket in buckets:
                    window = bucket.get("window", "")
                    label = WINDOWS.get(window, window) if kind in SERVICES else window
                    prefix = group_name(group.get("name", "")) if kind == "antigravity" else ""
                    label = " / ".join(filter(None, [prefix, label]))
                    rows.append(quota_row(label, bucket, now))
            print_quota_rows(rows)
            if kind == "codex" and record.get("resetCredits") is not None:
                print(f"    可主动重置：{clean(record['resetCredits'])} 次")
            if kind == "xai" and record.get("fetchedAt") and not rows:
                print("    7d  本周还没用过")
            for cooldown in record.get("cooldowns") or []:
                date = parse(cooldown.get("until"))
                if date and date > now:
                    minutes = math.ceil((date - now).total_seconds() / 60)
                    print(f"    冷却：{clean(cooldown.get('model') or '未知模型')} 到 "
                          f"{date.astimezone():%H:%M}（还有 {minutes} 分钟）")


def number(value):
    return f"{value:.0f}" if value == round(value) else f"{value:.2f}"


def api_amount(balance, allowance, currency):
    amount = "—"
    if isinstance(balance, (int, float)) and math.isfinite(balance):
        amount = currency + number(balance)
        if isinstance(allowance, (int, float)) and math.isfinite(allowance):
            amount += " / " + currency + number(allowance)
    return amount


def api_subscription_output(accounts, records, now, kind):
    service = API_SERVICES[kind]
    print(service)
    for source in accounts:
        record = records.get("api/" + source["id"], {})
        name = clean(source.get("name") or service) or service
        plan = f"{clean(record['plan'])}  " if kind == "deeprelay" and record.get("plan") else ""
        print(f"  {plan}{name}  {ago(record.get('fetchedAt'), now)}")
        if record.get("error"):
            print(f"    上次查询失败：{clean(record['error'])}")
            continue
        limited = set()
        for cooldown in record.get("cooldowns") or []:
            date = parse(cooldown.get("until"))
            if date and date > now:
                limited.add(cooldown.get("model"))
        rows = []
        for bucket in record.get("subscriptionWindows") or []:
            window = bucket.get("window", "")
            rows.append(quota_row(WINDOWS.get(window, window), bucket, now))
        print_quota_rows(rows, limited)


def api_output(data, sources, now):
    records = data.get("records", {})
    if not sources:
        sources = [{"id": key[4:], "kind": "opencode" if "subscriptionWindows" in record else ""}
                   for key, record in records.items() if key.startswith("api/")]
    groups = {}
    disabled = set(data.get("apiUsageDisabled") or [])
    for source in sources:
        if source["id"] not in disabled:
            groups.setdefault(source.get("kind", ""), []).append(source)
    subscriptions = False
    for kind in ("opencode", "deeprelay"):
        accounts = groups.pop(kind, [])
        if not accounts:
            continue
        if subscriptions:
            print()
        api_subscription_output(accounts, records, now, kind)
        subscriptions = True
    if subscriptions:
        if not groups:
            return
        print()
    service_order = data.get("apiServiceOrder")
    if isinstance(service_order, list):
        ordered_groups = {kind: groups[kind] for kind in service_order
                          if isinstance(kind, str) and kind in groups}
        ordered_groups.update(groups)
        groups = ordered_groups
    print("API 余额")
    if not groups:
        print("尚无 API 数据")
    for kind, accounts in groups.items():
        service = API_SERVICES.get(kind, kind or "未知服务")
        print(f"\n{clean(service)}")
        rows = []
        for source in accounts:
            record = records.get("api/" + source["id"], {})
            name = clean(source.get("name") or (service if kind else source["id"]))
            age = ago(record.get("fetchedAt"), now)
            error = record.get("error")
            if kind == "exa":
                rows.append((name, api_amount(record.get("balance"), record.get("allowance"), "$"),
                             until(record.get("expiresAt"), now), age, error, ""))
                rows.append(("", api_amount(record.get("permanentBalance"), None, "$"),
                             "—", age, error, ""))
                continue
            currency = "¥" if kind == "deepseek" else "$"
            amount = api_amount(record.get("balance"), record.get("allowance"), currency)
            cost = record.get("cpaTodayCost")
            estimate = (f"（含今天 CPA 估算 ${cost:.2f}）"
                        if type(cost) in (int, float) and math.isfinite(cost) and cost > 0 else "")
            if kind in ("gemini", "parallel"):
                date = parse(source.get("expiresAt"))
                expiry = until((date + timedelta(days=1)).isoformat(), now) if date else "—"
            else:
                expiry = until(record.get("expiresAt"), now)
            rows.append((name, amount, expiry, age, error, estimate))
        name_width = max(width(row[0]) for row in rows)
        amount_width = max(width(row[1]) for row in rows)
        expiry_width = max(width(row[2]) for row in rows)
        for name, amount, expiry, age, error, estimate in rows:
            failure = f"  上次查询失败：{clean(error)}" if error else ""
            print(f"  {pad(name, name_width)}  {pad(amount, amount_width)}  到期 {pad(expiry, expiry_width)}  {age}{failure}{estimate}")


def main(kind):
    if kind == "claude":
        path = ROOT / "usage.json"
        data, note = refresh(path, kind, load(path), 60)
        if data is None:
            sys.exit("还没有用量数据：先打开 Swivel Sync 并点击刷新")
        claude_output(data, datetime.now(timezone.utc))
        if note:
            print(note)
        return
    description = {"local": "CLI 用量", "cpa": "CPA 用量", "api": "API 余额"}
    parser = argparse.ArgumentParser(description=f"通过 Swivel Sync 查询 {description[kind]}")
    parser.add_argument("--records", type=Path, help="指定 quota-records.json；进入离线测试模式，不调用 pgrep/notifyutil")
    parser.add_argument("--state", type=Path, help="指定 state.json；进入离线测试模式，不调用 pgrep/notifyutil")
    parser.add_argument("--now", help="指定 ISO 时间用于复现输出（也进入离线测试模式）")
    args = parser.parse_args()
    testing = args.records is not None or args.state is not None or args.now is not None
    # One overridden path must never cause the other to read real user data.
    base = (args.records or args.state).parent if args.records or args.state else (Path.cwd() if testing else ROOT)
    records_path = args.records or base / "quota-records.json"
    state_path = args.state or base / "state.json"
    data = load(records_path)
    now = parse(args.now) if args.now else None
    if args.now and now is None:
        parser.error("--now 需要有效的 ISO 时间")
    if testing:
        note = "（测试数据，未发送刷新通知）"
    else:
        data, note = refresh(records_path, kind, data, 30 if kind == "api" else 60)
    # Checked after the refresh so a first run can still ask the app to fetch.
    state = load(state_path) or {}
    quick_sources = configuration(state, "quickSources") if kind == "cpa" else []
    if data is None and kind != "local" and not quick_sources:
        sys.exit("还没有额度数据：先打开 Swivel Sync 并点一次刷新。")
    now = now or datetime.now(timezone.utc)
    fields = {"local": "localLogins", "cpa": "cpaSources", "api": "apiSources"}
    sources = configuration(state, fields[kind])
    if kind == "api":
        api_output(data or {}, sources, now)
    else:
        subscription_output(data or {}, sources, now, kind, quick_sources)
    if note:
        print(note)
