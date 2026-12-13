"""SQLite retention and snapshot pagination for scanner event history."""
from contextlib import contextmanager
import json
import secrets
import sqlite3
import time
from typing import NamedTuple

DAY_MS = 86_400_000
RETENTION_MS = 15 * DAY_MS
WINDOWS = (DAY_MS, 7 * DAY_MS, RETENTION_MS)
PAGE_TTL = 300
PAGE_SESSIONS = 16


class PageCursor(NamedTuple):
    expires: float
    db: sqlite3.Connection
    start: int
    end: int
    after: tuple
    coverage: dict


class EventHistory:
    def __init__(self, path):
        self.path = path
        self.db = sqlite3.connect(path, check_same_thread=False)
        self.db.execute("PRAGMA journal_mode = WAL")
        self.db.executescript("""
            CREATE TABLE IF NOT EXISTS events (
                identity TEXT PRIMARY KEY, started INTEGER NOT NULL, last INTEGER NOT NULL,
                is_open INTEGER NOT NULL, body TEXT NOT NULL
            );
            CREATE INDEX IF NOT EXISTS event_order ON events(started, identity);
            CREATE INDEX IF NOT EXISTS event_retention ON events(last);
            CREATE INDEX IF NOT EXISTS event_open ON events(is_open) WHERE is_open = 1;
            CREATE TABLE IF NOT EXISTS coverage (
                id INTEGER PRIMARY KEY, started INTEGER NOT NULL, last INTEGER NOT NULL, state TEXT NOT NULL
            );
            CREATE INDEX IF NOT EXISTS coverage_retention ON coverage(last);
            CREATE TABLE IF NOT EXISTS route_coverage (
                route TEXT NOT NULL, started INTEGER NOT NULL, last INTEGER NOT NULL,
                evaluated INTEGER NOT NULL, PRIMARY KEY (route, started, evaluated)
            ) WITHOUT ROWID;
            CREATE INDEX IF NOT EXISTS route_coverage_retention ON route_coverage(last);
            CREATE TABLE IF NOT EXISTS gaps (wall_ms INTEGER NOT NULL, body TEXT NOT NULL);
            CREATE INDEX IF NOT EXISTS gap_retention ON gaps(wall_ms);
        """)
        if "state" not in {column[1] for column in self.db.execute("PRAGMA table_info(coverage)")}:
            self.db.execute("ALTER TABLE coverage ADD COLUMN state TEXT NOT NULL DEFAULT 'partial'")
        self.pages = {}
        self.coverage_head = None
        self.route_heads = {}
        self.route_head_at = None
        self.last_pruned = None
        self.count, = self.db.execute("SELECT count(*) FROM events").fetchone()
        with self.write():
            for (body,) in self.db.execute("SELECT body FROM events WHERE is_open = 1").fetchall():
                event = json.loads(body)
                event.update(ended_ns=event["last_ns"], end_reason="restart")
                self.save_event(event)

    @contextmanager
    def write(self):
        try:
            with self.db:
                yield
        except sqlite3.Error as error:
            raise OSError(f"scanner history: {error}") from error

    def save_event(self, row):
        self.db.execute("""
            INSERT INTO events VALUES (?, ?, ?, ?, ?)
            ON CONFLICT(identity) DO UPDATE SET last=excluded.last, is_open=excluded.is_open, body=excluded.body
        """, (row["identity"], row["wall_ms"], row["last_wall_ms"], row["ended_ns"] is None,
              json.dumps(row, separators=(",", ":"))))

    def observe(self, wall_ms, state):
        if self.coverage_head is None or self.coverage_head[1] != state:
            head = self.db.execute("INSERT INTO coverage(started, last, state) VALUES (?, ?, ?)",
                                   (wall_ms, wall_ms, state)).lastrowid
        else:
            head, _ = self.coverage_head
            self.db.execute("UPDATE coverage SET last = ? WHERE id = ?", (wall_ms, head))
        return head, state

    def gap(self, row):
        with self.write():
            self.db.execute("INSERT INTO gaps VALUES (?, ?)", (row["wall_ms"], json.dumps(row)))
        self.coverage_head = None
        self.route_heads.clear()

    def observe_routes(self, wall_ms, states):
        heads = {}
        for route, evaluated in states.items():
            start, previous = self.route_heads.get(route, (wall_ms, evaluated))
            heads[route] = (start if previous == evaluated else wall_ms, evaluated)
        self.db.executemany("""
            INSERT INTO route_coverage VALUES (?, ?, ?, ?)
            ON CONFLICT(route, started, evaluated) DO UPDATE SET last = excluded.last
        """, ((route, start, wall_ms, evaluated) for route, (start, evaluated) in heads.items()))
        return heads

    def prune(self, now):
        self.expire_pages()
        if self.last_pruned is not None and now - self.last_pruned < 60_000:
            return
        cutoff = now - RETENTION_MS
        with self.write():
            dropped = self.db.execute("DELETE FROM events WHERE last < ?", (cutoff,)).rowcount
            self.db.execute("DELETE FROM gaps WHERE wall_ms < ?", (cutoff,))
            self.db.execute("DELETE FROM coverage WHERE last < ?", (cutoff,))
            self.db.execute("DELETE FROM route_coverage WHERE last < ?", (cutoff,))
        if self.coverage_head is not None and self.db.execute(
                "SELECT 1 FROM coverage WHERE id = ?", (self.coverage_head[0],)).fetchone() is None:
            self.coverage_head = None
        if self.route_head_at is not None and self.route_head_at < cutoff:
            self.route_heads.clear()
        self.count -= dropped
        self.last_pruned = now

    def event(self, identity, now):
        found = self.db.execute("SELECT body FROM events WHERE identity = ? AND last >= ?",
                                (identity, now - RETENTION_MS)).fetchone()
        return json.loads(found[0]) if found else None

    def rows(self, now):
        return (json.loads(body) for (body,) in self.db.execute("""
            SELECT body FROM events WHERE last >= ? ORDER BY started, identity
        """, (now - RETENTION_MS,)))

    def approval_evidence(self, event, start, end, now):
        if (type(start) is not int or type(end) is not int or end > now
                or not 0 <= start < end or end - start not in WINDOWS
                or end < now - RETENTION_MS or event["wall_ms"] > end or event["last_wall_ms"] < start):
            raise ValueError("history event outside selected window")
        coverage = self.coverage(self.db, start, end)
        count, duration = self.db.execute("""
            SELECT count(*), coalesce(sum(min(last, ?) - max(started, ?)), 0) FROM events
            WHERE last >= ? AND started <= ? AND json_extract(body, '$.payload.candidate.id') = ?
        """, (end, start, start, end, event["payload"]["candidate"]["id"])).fetchone()
        observed, evaluated = self.db.execute("""
            SELECT sum(min(last, ?) - max(started, ?)),
                   sum(evaluated * (min(last, ?) - max(started, ?))) FROM route_coverage
            WHERE route = ? AND last >= ? AND started <= ?
        """, (end, start, end, start, event["payload"]["candidate"]["id"], start, end)).fetchone()
        return dict(window_start_wall_ms=start, window_end_wall_ms=end, route_events=count,
                    route_qualified_wall_ms=duration, route_observed_wall_ms=observed,
                    route_evaluated_wall_ms=evaluated, coverage_gaps=len(coverage["gaps"]),
                    **{key: coverage[key] for key in ("observed_wall_ms", "evaluated_wall_ms", "coverage_complete")})

    def coverage(self, db, start, end):
        covered_until = start
        gaps = []
        durations = dict(evaluated=0, partial=0, unevaluable=0)
        states = set()
        first = end
        for left, right, state in db.execute("""
            SELECT started, last, state FROM coverage WHERE last >= ? AND started <= ? ORDER BY started, id
        """, (start, end)):
            left, right = max(start, left), min(end, right)
            first = min(first, left)
            if left > covered_until:
                gaps.append(dict(from_wall_ms=covered_until, to_wall_ms=left, reason="not_observed"))
            durations[state] += max(0, right - max(covered_until, left))
            states.add(state)
            if state != "evaluated":
                gaps.append(dict(from_wall_ms=left, to_wall_ms=right, reason=state))
            covered_until = max(covered_until, right)
        if covered_until < end:
            gaps.append(dict(from_wall_ms=covered_until, to_wall_ms=end, reason="not_observed"))
        gaps.extend(json.loads(body) for (body,) in db.execute(
            "SELECT body FROM gaps WHERE wall_ms BETWEEN ? AND ? ORDER BY wall_ms", (start, end)))
        qualified = db.execute("SELECT 1 FROM events WHERE last >= ? AND started <= ? LIMIT 1",
                               (start, end)).fetchone()
        evaluable = bool(states & {"evaluated", "partial"})
        return dict(coverage_complete=not gaps, gaps=gaps, coverage_from_wall_ms=first,
                    observed_wall_ms=sum(durations.values()),
                    evaluated_wall_ms=durations["evaluated"]+durations["partial"],
                    unevaluable_wall_ms=durations["unevaluable"],
                    opportunity_state=("qualified" if qualified else "below_threshold" if evaluable else
                                       "unevaluable" if states else "not_observed"))

    def expire_pages(self):
        now = time.monotonic()
        for token, query in list(self.pages.items()):
            if query.expires <= now:
                del self.pages[token]
                query.db.close()

    def cancel(self, cursor):
        state = self.pages.pop(cursor, None)
        if state is not None:
            state.db.close()

    def page(self, now, *, window_ms=None, cursor=None, limit=100):
        if type(limit) is not int or not 1 <= limit <= 500:
            raise ValueError("history pagination")
        self.expire_pages()
        if cursor is None:
            if window_ms not in WINDOWS:
                raise ValueError("history window")
            if len(self.pages) >= PAGE_SESSIONS:
                raise OSError("too many history queries; retry shortly")
            start, end = max(0, now-window_ms), now
            db = sqlite3.connect(self.path, check_same_thread=False)
            db.execute("BEGIN")
            expires = time.monotonic() + PAGE_TTL
            after = (-1, "")
        else:
            if window_ms is not None or not isinstance(cursor, str):
                raise ValueError("history cursor")
            state = self.pages.pop(cursor, None)
            if state is None:
                raise ValueError("history query conflict; refresh history")
            expires, db, start, end, after, coverage = state
        keep = False
        try:
            if cursor is None:
                coverage = self.coverage(db, start, end)
            elif start < now - RETENTION_MS and db.execute("""
                SELECT 1 FROM events WHERE last >= ? AND last < ? AND started <= ? LIMIT 1
            """, (start, now-RETENTION_MS, end)).fetchone():
                raise ValueError("history retention conflict; refresh history")
            rows = db.execute("""
                SELECT started, identity, body FROM events
                WHERE (started, identity) > (?, ?) AND started <= ? AND last >= ?
                ORDER BY started, identity LIMIT ?
            """, (*after, end, start, limit+1)).fetchall()
            next_cursor = None
            if len(rows) > limit:
                next_cursor = secrets.token_hex(16)
                self.pages[next_cursor] = PageCursor(expires, db, start, end, rows[limit-1][:2], coverage)
                keep = True
            return dict(rows=[json.loads(body) for _, _, body in rows[:limit]], next_cursor=next_cursor,
                        window_start_wall_ms=start, window_end_wall_ms=end, **coverage)
        except sqlite3.Error as error:
            raise OSError(f"scanner history: {error}") from error
        finally:
            if not keep:
                db.close()

    def close(self):
        for query in self.pages.values():
            query.db.close()
        self.pages.clear()
        self.db.close()
