import Foundation
import Testing
@testable import SwivelCore

@Suite("Claude CLI refresh and freshness")
struct ClaudeUsageCommandTests {
    private func python(_ body: String, records: URL? = nil) throws {
        let script = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("scripts/_quota_usage.py")
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        process.arguments = ["python3", "-I", "-c", """
        import contextlib, io, json, runpy, sys, types
        from datetime import datetime, timezone
        g = runpy.run_path(sys.argv[1])["refresh"].__globals__
        class InputPath:
            def stat(self):
                return types.SimpleNamespace(st_dev=1, st_ino=1, st_mtime_ns=int(clock.now * 1e9), st_size=10)
        path = InputPath()
        class Clock:
            def __init__(self): self.now = 0
            def monotonic(self): return self.now
            def sleep(self, seconds): self.now += seconds
        clock = Clock()
        g["time"] = clock
        notifications = []
        def notify(*args, **kwargs):
            notifications.append(args[0])
            return types.SimpleNamespace(returncode=0)
        g["subprocess"] = types.SimpleNamespace(run=notify, DEVNULL=-3)
        \(body)
        """, script.path, records?.path ?? ""]
        let output = Pipe()
        process.standardOutput = output
        process.standardError = output
        try process.run()
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        let text = String(decoding: data, as: UTF8.self)
        #expect(process.terminationStatus == 0, "\(text)")
    }

    @Test @MainActor func blockedWriterPublishesOnlyLatestPendingRound() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("records.json")
        let started = DispatchSemaphore(value: 0)
        let resume = DispatchSemaphore(value: 0)
        var writes = 0
        let records = QuotaRecordStore(url: url) { file, path in
            QuotaRecordStore.save(file, to: path)
            writes += 1
            if writes == 1 {
                started.signal()
                _ = resume.wait(timeout: .now() + 5)
            }
        }
        records.markAttempt(["local/test"])
        #expect(started.wait(timeout: .now() + 3) == .success)
        let old = try FileHandle(forReadingFrom: url)
        defer { try? old.close() }
        for index in 1...20 { records.update("local/test") { $0.plan = "plan-\(index)" } }
        records.mutate { $0.completeSweep(.local) }
        resume.signal()
        records.flush()
        #expect(writes == 2)
        let previous = try JSONSerialization.jsonObject(with: old.readDataToEndOfFile()) as? [String: Any]
        #expect(previous?["sweeps"] == nil)
        try python("""
        from pathlib import Path
        data, note = g['refresh'](Path(sys.argv[2]), 'local', {}, 5)
        assert note is None and data['sweeps']['local']
        assert data['records']['local/test']['plan'] == 'plan-20'
        """, records: url)
    }

    @Test func ordinaryExportsKeepCompletionMarker() throws {
        try python("""
        class InputFile:
            text = ""
            def read_text(self, **kwargs): return self.text
        path = InputFile()
        path.text = json.dumps({"updatedAt": "first", "sweep": "complete-1"})
        assert g["sweep"](g["load"](path), "claude") == "complete-1"
        path.text = json.dumps({"updatedAt": "second", "sweep": "complete-1"})
        assert g["sweep"](g["load"](path), "claude") == "complete-1"
        path.text = json.dumps({"updatedAt": "third"})
        assert g["sweep"](g["load"](path), "claude") is None
        path.text = json.dumps({"sweep": ""})
        assert g["sweep"](g["load"](path), "claude") == ""
        path.text = "[]"
        assert g["load"](path) is None
        assert not notifications
        """)
    }

    @Test func refreshWaitsForCompletedRoundAfterOrdinaryExports() throws {
        try python("""
        exports = iter([
            {"updatedAt": "new", "sweep": "old"},
            {"updatedAt": "newer"},
            {"updatedAt": "newest", "sweep": "finished"}])
        g["load"] = lambda path: next(exports)
        data, note = g["refresh"](path, "claude", {"sweep": "old"}, 60)
        assert note is None and data["sweep"] == "finished"
        assert 0.89 < clock.now < 0.91
        assert notifications == [["pgrep", "-f", g["APP"]], ["notifyutil", "-p", "com.uhovohu.swivel-sync.refresh"]]
        """)
    }

    @Test func refreshWaitCoversBothClientRequests() throws {
        try python("""
        def load(path):
            marker = "finished" if clock.now >= 55 else "old"
            return {"sweep": marker}
        g["load"] = load
        data, note = g["refresh"](path, "claude", {"sweep": "old"}, 60)
        assert note is None and data["sweep"] == "finished"
        assert 55 <= clock.now < 56
        """)
    }

    @Test func refreshSkipsStableFilesAndRetriesIncompleteReplacements() throws {
        try python("""
        stamps = iter([None, 1, 1, 2, 2])
        def stat():
            inode = next(stamps)
            if inode is None: raise FileNotFoundError()
            return types.SimpleNamespace(st_dev=1, st_ino=inode, st_mtime_ns=1, st_size=10)
        path.stat = stat
        exports = iter([{"sweeps": {"api": "other"}}, None, {"sweeps": {"local": "done"}}])
        g["load"] = lambda path: next(exports)
        data, note = g["refresh"](path, "local", None, 60)
        assert note is None and data["sweeps"]["local"] == "done" and clock.now == 1.5
        """)
    }

    @Test func timeoutKeepsCachedDataAndCooldownRoundCanFinish() throws {
        try python("""
        cached = {"sweep": "old", "accounts": [{"name": "cached", "fetchedAt": "2026-11-18T01:00:00Z"}]}
        g["load"] = lambda path: cached
        data, note = g["refresh"](path, "claude", {"sweep": "old"}, 60)
        assert note is not None and data == cached
        assert 60 <= clock.now < 61
        # A fully cooled-down round still completes without changing any account's fetchedAt.
        finished = dict(cached, sweep="cooled-down-round")
        g["load"] = lambda path: finished
        data, note = g["refresh"](path, "claude", {"sweep": "old"}, 60)
        assert note is None and data["accounts"] == cached["accounts"]
        """)
    }

    @Test func outputUsesEachAccountFetchTime() throws {
        try python("""
        now = datetime(2026, 11, 18, 2, 0, tzinfo=timezone.utc)
        data = {"updatedAt": "invalid-export-time", "accounts": [
            {"name": "old", "fetchedAt": "2026-11-18T01:20:00Z"},
            {"name": "fresh", "fetchedAt": "2026-11-18T02:00:00Z"},
            {"name": "unknown"}]}
        output = io.StringIO()
        with contextlib.redirect_stdout(output):
            g["claude_output"](data, now)
        lines = output.getvalue().splitlines()
        assert "40 分钟前" in next(line for line in lines if "old" in line)
        assert g["ago"]("2026-11-18T00:00:00Z", now, minutes_only=True) == "120 分钟前"
        assert "刚刚" in next(line for line in lines if "fresh" in line)
        assert "尚未查询" in next(line for line in lines if "unknown" in line)
        assert "更新" not in lines[0]
        assert g["ago"]("invalid", now, minutes_only=True) == "尚未查询"
        assert g["ago"]("2026-11-18T03:00:00Z", now, minutes_only=True) == "刚刚"
        assert not notifications
        """)
    }

    @Test func failedAccountsShowLastFailureReason() throws {
        try python("""
        now = datetime(2026, 11, 18, 2, 0, tzinfo=timezone.utc)
        data = {"accounts": [
            {"name": "broken", "fetchedAt": "2026-11-18T01:20:00Z", "error": "HTTP 401\\n请重新登录"},
            {"name": "never", "error": "找不到 Cookie"},
            {"name": "fine", "fetchedAt": "2026-11-18T02:00:00Z"},
            {"name": "empty", "error": ""}]}
        output = io.StringIO()
        with contextlib.redirect_stdout(output):
            g["claude_output"](data, now)
        lines = output.getvalue().splitlines()
        def after(name):
            index = next(i for i, line in enumerate(lines) if name in line)
            return lines[index + 1] if index + 1 < len(lines) else ""
        assert after("broken") == "    上次查询失败：HTTP 401 请重新登录", lines
        assert after("never") == "    上次查询失败：找不到 Cookie", lines
        assert "失败" not in after("fine")
        assert sum("上次查询失败" in line for line in lines) == 2
        assert not notifications
        """)
    }

    @Test func apiOutputDisplaysSubscriptionsBeforeBalances() throws {
        try python("""
        now = datetime(2026, 11, 29, 12, 0, tzinfo=timezone.utc)
        sources = [
            {"id": "deep", "kind": "deepseek", "name": "Balance"},
            {"id": "go", "kind": "opencode", "name": "Go Account"},
            {"id": "bad", "kind": "opencode", "name": "Invalid Account"},
            {"id": "relay", "kind": "deeprelay", "name": "Relay Account"}]
        reset = "2026-11-29T15:00:00Z"
        data = {"apiServiceOrder": ["deepseek", "opencode"], "records": {
            "api/deep": {"balance": 10, "fetchedAt": "2026-11-29T12:00:00Z"},
            "api/go": {
                "fetchedAt": "2026-11-29T12:00:00Z",
                "subscriptionWindows": [
                    {"window": "5h", "remainingFraction": 0, "resetTime": reset},
                    {"window": "7d", "remainingFraction": 0.75, "resetTime": "2026-12-06T12:00:00Z"},
                    {"window": "M", "remainingFraction": 1, "resetTime": "2026-12-29T12:00:00Z"}],
                "cooldowns": [
                    {"model": "5h", "until": reset},
                    {"model": "7d", "until": "2026-11-29T11:00:00Z"}]},
            "api/bad": {"error": "密钥无效"},
            "api/relay": {
                "plan": "Base", "balance": 0, "fetchedAt": "2026-11-29T12:00:00Z",
                "subscriptionWindows": [
                    {"window": "weekly", "remainingFraction": 0.98460848, "resetTime": "2026-12-06T12:00:00Z"},
                    {"window": "monthly", "remainingFraction": 0.99615212, "resetTime": "2026-12-29T12:00:00Z"}]}}}
        output = io.StringIO()
        with contextlib.redirect_stdout(output):
            g["api_output"](data, sources, now)
        lines = output.getvalue().splitlines()
        assert lines == [
            "OpenCode Go",
            "  Go Account  刚刚",
            "    5h     100%  重置 3h  限流中",
            "    7d      25%  重置 7d",
            "    M        0%  重置 30d",
            "  Invalid Account  尚未查询",
            "    上次查询失败：密钥无效",
            "",
            "DeepRelay",
            "  Base  Relay Account  刚刚",
            "    7d       2%  重置 7d",
            "    M        0%  重置 30d",
            "",
            "API 余额",
            "",
            "DeepSeek",
            "  Balance  ¥10  到期 —  刚刚"], lines
        assert not notifications
        """)
    }

    @Test func disabledAccountsAreExcludedFromCommandOutput() throws {
        try python("""
        now = datetime(2026, 11, 18, 2, 0, tzinfo=timezone.utc)
        data = {"accounts": [
            {"name": "paused", "fetchedAt": "2026-11-18T01:20:00Z", "off": True},
            {"name": "paused_never", "off": True},
            {"name": "active", "fetchedAt": "2026-11-18T02:00:00Z", "off": False}]}
        output = io.StringIO()
        with contextlib.redirect_stdout(output):
            g["claude_output"](data, now)
        lines = output.getvalue().splitlines()
        assert "paused" not in output.getvalue()
        active_line = next(line for line in lines if "active" in line)
        assert active_line.endswith("刚刚") and "已关闭查询" not in active_line, active_line
        assert not notifications
        """)
    }

    @Test func commandsIgnoreVisibilityAndRespectQueryPreferences() throws {
        try python("""
        now = datetime(2026, 11, 18, 2, 0, tzinfo=timezone.utc)
        sources = [{"id": "hidden", "name": "background", "hidden": True, "kind": "deepseek"},
                   {"id": "off", "name": "paused", "usageDisabled": True, "kind": "deepseek"}]
        local = g["configuration"]({"localLogins": sources}, "localLogins")
        assert [item["id"] for item in local] == ["hidden"]
        for kind in ("api", "cpa", "quick"):
            output = io.StringIO()
            with contextlib.redirect_stdout(output):
                if kind == "api":
                    g["api_output"]({"apiHidden": ["hidden"], "apiUsageDisabled": ["off"]}, sources, now)
                else:
                    group = [{"id": "server"}]
                    data = {kind + "Lists": {"server": {"accounts": sources, "hidden": ["hidden"], "usageDisabled": ["off"]}}}
                    g["subscription_output"](data, group if kind == "cpa" else [], now, "cpa", group if kind == "quick" else [])
            text = output.getvalue()
            assert ("background" if kind == "api" else "hidden") in text, text
            assert "paused" not in text and "off" not in text, text
        """)
    }

    @Test func cpaOutputDisplaysOpenCodeGoWithStandardWindowLabels() throws {
        try python("""
        now = datetime(2026, 10, 1, 0, 0, tzinfo=timezone.utc)
        sources = [{"id": "cpa-1", "name": "Main CPA"}]
        data = {
            "cpaLists": {"cpa-1": {"accounts": [
                {"id": "Personal.json", "kind": "opencode-go", "email": "Personal"}
            ]}},
            "records": {"cpa/cpa-1/Personal.json": {
                "fetchedAt": "2026-10-01T00:00:00Z",
                "groups": [{"name": "OpenCode Go", "buckets": [
                    {"window": "monthly", "remainingFraction": 1, "resetTime": "2026-10-31T00:00:00Z"},
                    {"window": "five_hour", "remainingFraction": 0, "resetTime": "2026-10-01T03:00:00Z"},
                    {"window": "weekly", "remainingFraction": 0.5, "resetTime": "2026-10-08T00:00:00Z"}
                ]}]
            }}
        }
        output = io.StringIO()
        with contextlib.redirect_stdout(output):
            g["subscription_output"](data, sources, now, "cpa")
        lines = output.getvalue().splitlines()
        assert lines == [
            "CPA 用量（已用）",
            "",
            "Main CPA",
            "  OpenCode  Personal  刚刚",
            "    5h     100%  重置 3h",
            "    7d      50%  重置 7d",
            "    M        0%  重置 30d"], lines
        assert not notifications
        """)
    }
}
