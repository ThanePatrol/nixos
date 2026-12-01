import hashlib
import html
import json
import os
import random
import re
import sqlite3
import time
from dataclasses import astuple, dataclass
from datetime import datetime, timedelta, timezone
from pathlib import Path
from urllib.parse import quote, urljoin, urlparse
from zoneinfo import ZoneInfo

import requests
from bs4 import BeautifulSoup


@dataclass
class Event:
    # All times are UTC seconds from unix epoch.
    event_start_time: int
    # The end time of the event. If the end time is ambiguous, ie. it's an event
    # that runs for a whole day, we can assume it finishes at midnight on the day.
    event_end_time: int
    # A summary of the event.
    short_description: str
    # The full event description from the website/RSS feed.
    full_description: str
    # The location, a notable place, eg Hyde Park or an address.
    location: str
    # Always 0 unless notified. IE default should be 0
    notified_time: int
    # URL from where the event description was sourced.
    webpage_src: str = ""


class TinyJMAPClient:
    """The tiniest JMAP client you can imagine."""

    def __init__(self, hostname, username, token):
        """Initialize using a hostname, username and bearer token"""
        assert len(hostname) > 0
        assert len(username) > 0
        assert len(token) > 0

        self.hostname = hostname
        self.username = username
        self.token = token
        self.session = None
        self.api_url = None
        self.account_id = None
        self.identity_id = None

    def get_session(self):
        """Return the JMAP Session Resource as a Python dict"""
        if self.session:
            return self.session
        r = requests.get(
            "https://" + self.hostname + "/.well-known/jmap",
            headers={
                "Content-Type": "application/json",
                "Authorization": f"Bearer {self.token}",
            },
        )
        r.raise_for_status()
        self.session = session = r.json()
        self.api_url = session["apiUrl"]
        return session

    def get_account_id(self):
        """Return the accountId for the account matching self.username"""
        if self.account_id:
            return self.account_id

        session = self.get_session()

        account_id = session["primaryAccounts"]["urn:ietf:params:jmap:mail"]
        self.account_id = account_id
        return account_id

    def get_identity_id(self):
        """Return the identityId for an address matching self.username"""
        if self.identity_id:
            return self.identity_id

        identity_res = self.make_jmap_call(
            {
                "using": [
                    "urn:ietf:params:jmap:core",
                    "urn:ietf:params:jmap:submission",
                ],
                "methodCalls": [
                    ["Identity/get", {"accountId": self.get_account_id()}, "i"]
                ],
            }
        )

        identity_id = next(
            filter(
                lambda i: i["email"] == self.username,
                identity_res["methodResponses"][0][1]["list"],
            )
        )["id"]

        self.identity_id = str(identity_id)
        return self.identity_id

    def make_jmap_call(self, call):
        """Make a JMAP POST request to the API, returning the response as a
        Python data structure."""
        res = requests.post(
            self.api_url,
            headers={
                "Content-Type": "application/json",
                "Authorization": f"Bearer {self.token}",
            },
            data=json.dumps(call),
        )
        res.raise_for_status()
        return res.json()


def init_db_connection() -> sqlite3.Cursor:
    path = os.environ["DB_PATH"]
    state_dir = os.environ.get("STATE_DIRECTORY")
    assert state_dir

    state_file = Path(state_dir)
    state_file = state_file.joinpath(path)
    print(f"DB_PATH is {state_file} with path: {state_dir}")
    assert path != ""

    con = sqlite3.connect(state_file)
    con.execute("""
        CREATE TABLE IF NOT EXISTS Events (
            event_start_time INTEGER,
            event_end_time INTEGER,
            short_description TEXT,
            full_description TEXT,
            location TEXT,
            notified_time INTEGER,
            webpage_src TEXT
        )
        """)
    cols = {row[1] for row in con.execute("PRAGMA table_info(Events)").fetchall()}
    if "webpage_src" not in cols:
        con.execute("ALTER TABLE Events ADD COLUMN webpage_src TEXT DEFAULT ''")
    con.commit()
    cursor = con.cursor()
    cursor.row_factory = lambda cursor, row: Event(*row)
    return cursor


def insert_into_db(cursor: sqlite3.Cursor, events: list[Event]):
    con = cursor.connection
    for e in events:
        exists = con.execute(
            """
            SELECT 1 FROM Events
            WHERE event_start_time = ?
              AND event_end_time = ?
              AND full_description = ?
              AND location = ?
            LIMIT 1
            """,
            (e.event_start_time, e.event_end_time, e.full_description, e.location),
        ).fetchone()
        if exists is None:
            con.execute(
                """
                INSERT INTO Events (
                    event_start_time, event_end_time, short_description,
                    full_description, location, notified_time, webpage_src
                ) VALUES (?, ?, ?, ?, ?, ?, ?)
                """,
                astuple(e),
            )
    con.commit()


def format_event_time(event: Event) -> str:
    start = datetime.fromtimestamp(event.event_start_time, tz=SYDNEY)
    end = datetime.fromtimestamp(event.event_end_time, tz=SYDNEY)
    # Midnight at the end of the start day means an open-ended or all-day event.
    if end == end_of_day(start):
        if start.hour == 0 and start.minute == 0:
            return start.strftime("%a %d %b %Y")
        return (
            start.strftime("%a %d %b %Y %-I:%M%p")
            .lower()
            .replace(
                start.strftime("%a %d %b %Y").lower(), start.strftime("%a %d %b %Y")
            )
        )
    if start.date() == end.date():
        start_s = start.strftime("%a %d %b %Y %-I:%M") + start.strftime("%p").lower()
        end_s = end.strftime("%-I:%M") + end.strftime("%p").lower()
        return f"{start_s} – {end_s}"
    # If end is midnight, show the previous inclusive date for readability.
    display_end = (
        end - timedelta(days=1) if (end.hour == 0 and end.minute == 0) else end
    )
    if start.hour == 0 and start.minute == 0 and end.hour == 0 and end.minute == 0:
        if start.date() == display_end.date():
            return start.strftime("%a %d %b %Y")
        return (
            f"{start.strftime('%a %d %b %Y')} – {display_end.strftime('%a %d %b %Y')}"
        )
    start_s = start.strftime("%a %d %b %Y %-I:%M") + start.strftime("%p").lower()
    end_s = (
        display_end.strftime("%a %d %b %Y %-I:%M") + display_end.strftime("%p").lower()
    )
    return f"{start_s} – {end_s}"


def _ics_escape(value: str) -> str:
    return (
        value.replace("\\", "\\\\")
        .replace("\r\n", "\n")
        .replace("\r", "\n")
        .replace("\n", "\\n")
        .replace(";", "\\;")
        .replace(",", "\\,")
    )


def _ics_summary(event: Event) -> str:
    if event.short_description and event.short_description.strip():
        return event.short_description.strip()
    desc = (event.full_description or "").strip()
    if not desc:
        return "Sydney Event"
    # Use the title before the first sentence break if reasonably short.
    first = desc.split(". ", 1)[0].strip()
    if 0 < len(first) <= 80:
        return first
    return desc[:77].rstrip() + "..."


def build_event_ics(event: Event) -> str:
    start_local = datetime.fromtimestamp(event.event_start_time, tz=SYDNEY)
    end_local = datetime.fromtimestamp(event.event_end_time, tz=SYDNEY)
    all_day = (
        start_local.hour == 0
        and start_local.minute == 0
        and end_local.hour == 0
        and end_local.minute == 0
    )

    if all_day:
        dtstart_line = f"DTSTART;VALUE=DATE:{start_local.strftime('%Y%m%d')}"
        dtend_line = f"DTEND;VALUE=DATE:{end_local.strftime('%Y%m%d')}"
    else:
        start_utc = datetime.fromtimestamp(event.event_start_time, tz=timezone.utc)
        end_utc = datetime.fromtimestamp(event.event_end_time, tz=timezone.utc)
        dtstart_line = f"DTSTART:{start_utc.strftime('%Y%m%dT%H%M%SZ')}"
        dtend_line = f"DTEND:{end_utc.strftime('%Y%m%dT%H%M%SZ')}"

    uid_seed = f"{event.event_start_time}:{event.event_end_time}:{event.location}:{event.full_description}"
    uid = hashlib.sha256(uid_seed.encode("utf-8")).hexdigest()[:24] + "@homelab-dates"
    dtstamp = datetime.now(timezone.utc).strftime("%Y%m%dT%H%M%SZ")

    summary = _ics_summary(event)
    desc = (event.full_description or "").strip()
    if event.webpage_src:
        desc = f"{desc}\n\n{event.webpage_src}".strip()

    lines = [
        "BEGIN:VCALENDAR",
        "VERSION:2.0",
        "PRODID:-//Homelab Dates//Sydney Events//EN",
        "METHOD:PUBLISH",
        "BEGIN:VEVENT",
        f"UID:{uid}",
        f"DTSTAMP:{dtstamp}",
        dtstart_line,
        dtend_line,
        f"SUMMARY:{_ics_escape(summary)}",
        f"DESCRIPTION:{_ics_escape(desc)}",
        f"LOCATION:{_ics_escape(event.location or '')}",
    ]
    if event.webpage_src:
        lines.append(f"URL:{event.webpage_src}")
    lines.extend(["END:VEVENT", "END:VCALENDAR", ""])
    return "\r\n".join(lines)


def ics_data_uri(event: Event) -> str:
    return "data:text/calendar;charset=utf-8," + quote(build_event_ics(event), safe="")


def _ics_filename(event: Event) -> str:
    slug = re.sub(r"[^a-z0-9]+", "-", _ics_summary(event).lower()).strip("-")[:48]
    return f"{slug or 'event'}.ics"


def build_email_bodies(events: list[Event]) -> tuple[str, str]:
    plain_lines = [
        "What's on this week:",
        "",
        "| Location | Event Time | Full Description |",
        "| --- | --- | --- |",
    ]
    html_rows = []
    for e in events:
        loc = (e.location or "TBA").replace("\n", " ").strip()
        ev_time = format_event_time(e)
        desc = (e.full_description or "").replace("\n", " ").strip()
        src = (e.webpage_src or "").strip()

        plain_desc = f"{desc} [src]({src})" if src else desc
        plain_lines.append(
            f"| {loc.replace('|', '/')} | {ev_time} | {plain_desc.replace('|', '/')} |"
        )

        ics_href = ics_data_uri(e)
        ics_name = _ics_filename(e)
        time_html = (
            f'<a href="{ics_href}" download="{html.escape(ics_name)}" '
            'title="Add to calendar">'
            f"{html.escape(ev_time)}"
            "</a>"
        )
        desc_html = html.escape(desc)
        if src:
            desc_html += f' [<a href="{html.escape(src)}">src</a>]'

        html_rows.append(
            "<tr>"
            f"<td>{html.escape(loc)}</td>"
            f"<td>{time_html}</td>"
            f"<td>{desc_html}</td>"
            "</tr>"
        )
    plain_body = "\n".join(plain_lines)
    html_body = (
        "<!DOCTYPE html>"
        '<html lang="en">'
        '<head><meta charset="UTF-8"></head>'
        '<body style="font-family: Arial, sans-serif; color: #222;">'
        "<p>What's on this week:</p>"
        '<table border="1" cellpadding="6" cellspacing="0" '
        'style="border-collapse: collapse; width: 100%;">'
        "<thead>"
        '<tr style="background-color: #f2f2f2;">'
        '<th align="left">Location</th>'
        '<th align="left">Event Time</th>'
        '<th align="left">Full Description</th>'
        "</tr>"
        "</thead>"
        "<tbody>" + "".join(html_rows) + "</tbody>"
        "</table>"
        "</body>"
        "</html>"
    )
    return plain_body, html_body


def send_jmap_email(events: list[Event]):
    client = TinyJMAPClient(
        hostname=os.environ["JMAP_HOSTNAME"],
        username=os.environ["JMAP_USERNAME"],
        token=os.environ["JMAP_TOKEN"],
    )
    account_id = client.get_account_id()

    recipients_env = os.environ.get("JMAP_RECIPIENTS", "").strip()
    if recipients_env:
        to = [
            {"email": addr.strip()}
            for addr in recipients_env.split(",")
            if addr.strip()
        ]
    else:
        to = [{"email": client.username}]

    query_res = client.make_jmap_call(
        {
            "using": ["urn:ietf:params:jmap:core", "urn:ietf:params:jmap:mail"],
            "methodCalls": [
                [
                    "Mailbox/query",
                    {"accountId": account_id, "filter": {"name": "Drafts"}},
                    "a",
                ]
            ],
        }
    )
    ids = query_res["methodResponses"][0][1]["ids"]
    if not ids:
        query_res = client.make_jmap_call(
            {
                "using": ["urn:ietf:params:jmap:core", "urn:ietf:params:jmap:mail"],
                "methodCalls": [
                    [
                        "Mailbox/query",
                        {"accountId": account_id, "filter": {"role": "drafts"}},
                        "a",
                    ]
                ],
            }
        )
        ids = query_res["methodResponses"][0][1]["ids"]
    draft_mailbox_id = ids[0]
    assert len(draft_mailbox_id) > 0

    plain_body, html_body = build_email_bodies(events)
    draft = {
        "from": [{"email": client.username}],
        "to": to,
        "subject": "What's on this week",
        "keywords": {"$draft": True},
        "mailboxIds": {draft_mailbox_id: True},
        "bodyValues": {
            "htmlContent": {"value": html_body, "charset": "utf-8"},
            "textContent": {"value": plain_body, "charset": "utf-8"},
        },
        "htmlBody": [{"partId": "htmlContent", "type": "text/html"}],
        "textBody": [{"partId": "textContent", "type": "text/plain"}],
    }

    identity_id = client.get_identity_id()
    create_res = client.make_jmap_call(
        {
            "using": [
                "urn:ietf:params:jmap:core",
                "urn:ietf:params:jmap:mail",
                "urn:ietf:params:jmap:submission",
            ],
            "methodCalls": [
                [
                    "Email/set",
                    {"accountId": account_id, "create": {"draft": draft}},
                    "a",
                ],
                [
                    "EmailSubmission/set",
                    {
                        "accountId": account_id,
                        "onSuccessDestroyEmail": ["#sendIt"],
                        "create": {
                            "sendIt": {
                                "emailId": "#draft",
                                "identityId": identity_id,
                            }
                        },
                    },
                    "b",
                ],
            ],
        }
    )
    for method_name, result, _ in create_res.get("methodResponses", []):
        if method_name == "error" or result.get("notCreated"):
            raise RuntimeError(f"JMAP {method_name} failed: {result}")


def read_events_from_db(cursor: sqlite3.Cursor) -> list[Event]:
    con = cursor.connection
    rows = con.execute("""
        SELECT rowid, event_start_time, event_end_time, short_description,
               full_description, location, notified_time, COALESCE(webpage_src, '')
        FROM Events
        WHERE notified_time = 0 OR notified_time IS NULL
        ORDER BY event_start_time ASC
        """).fetchall()
    if not rows:
        print("No unnotified events to send.", flush=True)
        return []

    rowids = [r[0] for r in rows]
    events = [Event(*r[1:]) for r in rows]

    send_jmap_email(events)

    now_epoch = int(time.time())
    con.executemany(
        "UPDATE Events SET notified_time = ? WHERE rowid = ?",
        [(now_epoch, rid) for rid in rowids],
    )
    con.commit()
    print(f"Sent email for {len(events)} events and marked as notified.", flush=True)
    return events


HEADERS = {
    "User-Agent": "Mozilla/5.0 (X11; Linux x86_64; rv:120.0) Gecko/20100101 Firefox/120.0"
}
SYDNEY = ZoneInfo("Australia/Sydney")
WHATS_ON_LOOKAHEAD = timedelta(days=7)
DEFAULT_LOOKAHEAD = timedelta(days=90)


MIN_DELAY = 4.0  # seconds between requests to the same host (humans are slower than this on average)
MAX_DELAY = 9.0
MAX_ATTEMPTS = 4
_last_request: dict[str, float] = {}
_page_cache: dict[str, BeautifulSoup] = {}
_session = requests.Session()
_session.headers.update(HEADERS)


def polite_sleep(host: str):
    """Sleep so that requests to a single host are spaced by a random, human-ish delay."""
    wait = random.uniform(MIN_DELAY, MAX_DELAY)
    elapsed = time.monotonic() - _last_request.get(host, 0.0)
    if elapsed < wait:
        time.sleep(wait - elapsed)


def fetch_soup(url: str) -> BeautifulSoup:
    """Fetch a page politely: cached, spaced out, and backing off on blocks/errors."""
    if url in _page_cache:
        return _page_cache[url]
    host = urlparse(url).netloc
    for attempt in range(1, MAX_ATTEMPTS + 1):
        polite_sleep(host)
        try:
            resp = _session.get(url, timeout=30)
        except requests.RequestException as e:
            status, retry_after = None, None
            print(f"[fetch] {url}: {e}", flush=True)
        else:
            _last_request[host] = time.monotonic()
            status = resp.status_code
            if status < 400:
                soup = BeautifulSoup(resp.text, "html.parser")
                _page_cache[url] = soup
                return soup
            retry_after = resp.headers.get("Retry-After")
            print(f"[fetch] {url}: HTTP {status}", flush=True)
            if status not in (403, 408, 425, 429) and status < 500:
                resp.raise_for_status()
        if attempt == MAX_ATTEMPTS:
            break
        backoff = 60 * 2 ** (attempt - 1) + random.uniform(0, 30)
        if retry_after and retry_after.isdigit():
            backoff = max(backoff, int(retry_after))
        print(f"[fetch] backing off {backoff:.0f}s (attempt {attempt})", flush=True)
        time.sleep(backoff)
    raise RuntimeError(f"giving up on {url}")


def window(lookahead: timedelta = DEFAULT_LOOKAHEAD) -> tuple[datetime, datetime]:
    now = datetime.now(SYDNEY)
    return now, now + lookahead


def in_window(
    start: datetime, end: datetime, lookahead: timedelta = DEFAULT_LOOKAHEAD
) -> bool:
    """True if [start, end] overlaps [now, now + lookahead]."""
    now, limit = window(lookahead)
    return start <= limit and end >= now


def to_epoch(dt: datetime) -> int:
    return int(dt.timestamp())


def end_of_day(dt: datetime) -> datetime:
    return (dt + timedelta(days=1)).replace(hour=0, minute=0, second=0, microsecond=0)


EVENT_LD_TYPES = {"Event", "TheaterEvent", "MusicEvent", "DanceEvent", "ComedyEvent"}


def find_all_ld_events(soup: BeautifulSoup) -> list[dict]:
    """Find all schema.org Event-like objects in ld+json blocks on the page."""
    found: list[dict] = []
    for script in soup.find_all("script", type="application/ld+json"):
        try:
            data = json.loads(script.string or "")
        except json.JSONDecodeError:
            continue
        nodes = data.get("@graph", [data]) if isinstance(data, dict) else data
        if not isinstance(nodes, list):
            continue
        for node in nodes:
            if isinstance(node, dict) and node.get("@type") in EVENT_LD_TYPES:
                found.append(node)
    return found


def find_ld_event(soup: BeautifulSoup) -> dict | None:
    """Find the first schema.org Event object in any ld+json block on the page."""
    events = find_all_ld_events(soup)
    return events[0] if events else None


def parse_iso(value: str, default_tz=SYDNEY) -> datetime:
    dt = datetime.fromisoformat(value)
    if dt.tzinfo is None:
        dt = dt.replace(tzinfo=default_tz)
    return dt


def format_full_description(name: str, desc: str) -> str:
    name = (name or "").strip()
    desc = (desc or "").strip()
    if not name:
        return desc
    if not desc:
        return name
    if desc.lower().startswith(name.lower()):
        return desc
    return f"{name}. {desc}"


MONTH_PATTERN = (
    r"Jan(?:uary)?|Feb(?:ruary)?|Mar(?:ch)?|Apr(?:il)?|May|Jun(?:e)?|"
    r"Jul(?:y)?|Aug(?:ust)?|Sep(?:t|tember)?|Oct(?:ober)?|Nov(?:ember)?|Dec(?:ember)?"
)


def _parse_month(month_str: str) -> int:
    clean = month_str.strip().title()
    if clean == "Sept":
        clean = "Sep"
    for fmt in ("%b", "%B"):
        try:
            return datetime.strptime(clean, fmt).month
        except ValueError:
            continue
    raise ValueError(f"Unknown month: {month_str!r}")


def _infer_year(day: int, month: int, ref: datetime) -> int:
    year = ref.year
    try:
        candidate = datetime(year, month, day, tzinfo=SYDNEY)
    except ValueError:
        candidate = datetime(year + 1, month, day, tzinfo=SYDNEY)
        return candidate.year
    if candidate.date() < ref.date() - timedelta(days=60):
        return year + 1
    return year


def parse_date_range(
    text: str, ref: datetime | None = None
) -> tuple[datetime, datetime] | None:
    """Parse human date ranges like '26 Nov – 6 Dec 2026', '5 Dec 2026',
    '10 & 11 Dec 2026', 'NOW PLAYING UNTIL 20 DECEMBER', '2 JANUARY - 31 JANUARY'."""
    if not text:
        return None
    if ref is None:
        ref = datetime.now(SYDNEY)
    s = re.sub(r"\s+", " ", text).strip()

    # "NOW PLAYING UNTIL 20 DECEMBER [2026]"
    m = re.search(
        rf"\buntil\s+(\d{{1,2}})\s+({MONTH_PATTERN})\b(?:\s+(\d{{4}})\b)?", s, re.I
    )
    if m:
        day, mon = int(m.group(1)), _parse_month(m.group(2))
        year = int(m.group(3)) if m.group(3) else _infer_year(day, mon, ref)
        end = end_of_day(datetime(year, mon, day, tzinfo=SYDNEY))
        start = ref.replace(hour=0, minute=0, second=0, microsecond=0)
        return start, end

    # "11 Dec 2026 – 31 Jan 2027" or "26 Nov – 6 Dec 2026" or "6 February - 14 March"
    m = re.search(
        rf"\b(\d{{1,2}})\s+({MONTH_PATTERN})\b(?:\s+(\d{{4}})\b)?\s*(?:[-–—&]|to)\s*"
        rf"\b(\d{{1,2}})\s+({MONTH_PATTERN})\b(?:\s+(\d{{4}})\b)?",
        s,
        re.I,
    )
    if m:
        d1, m1 = int(m.group(1)), _parse_month(m.group(2))
        d2, m2 = int(m.group(4)), _parse_month(m.group(5))
        y2 = int(m.group(6)) if m.group(6) else _infer_year(d2, m2, ref)
        if m.group(3):
            y1 = int(m.group(3))
        else:
            y1 = y2 - 1 if m1 > m2 else y2
        start = datetime(y1, m1, d1, tzinfo=SYDNEY)
        end = end_of_day(datetime(y2, m2, d2, tzinfo=SYDNEY))
        if end < start and not m.group(6):
            end = end_of_day(datetime(y2 + 1, m2, d2, tzinfo=SYDNEY))
        return start, end

    # "2 – 5 Dec 2026" or "10 & 11 Dec 2026" or "4 - 23 December 2026"
    m = re.search(
        rf"\b(\d{{1,2}})\s*(?:[-–—&]|to)\s*(\d{{1,2}})\s+({MONTH_PATTERN})\b(?:\s+(\d{{4}})\b)?",
        s,
        re.I,
    )
    if m:
        d1, d2 = int(m.group(1)), int(m.group(2))
        mon = _parse_month(m.group(3))
        year = int(m.group(4)) if m.group(4) else _infer_year(d2, mon, ref)
        start = datetime(year, mon, d1, tzinfo=SYDNEY)
        end = end_of_day(datetime(year, mon, d2, tzinfo=SYDNEY))
        return start, end

    # "December 5, 2026"
    m = re.search(rf"\b({MONTH_PATTERN})\s+(\d{{1,2}}),?\s+(\d{{4}})\b", s, re.I)
    if m:
        mon, day, year = _parse_month(m.group(1)), int(m.group(2)), int(m.group(3))
        start = datetime(year, mon, day, tzinfo=SYDNEY)
        return start, end_of_day(start)

    # "5 Dec 2026"
    m = re.search(rf"\b(\d{{1,2}})\s+({MONTH_PATTERN})\b(?:\s+(\d{{4}})\b)?", s, re.I)
    if m:
        day, mon = int(m.group(1)), _parse_month(m.group(2))
        year = int(m.group(3)) if m.group(3) else _infer_year(day, mon, ref)
        start = datetime(year, mon, day, tzinfo=SYDNEY)
        return start, end_of_day(start)

    return None


def parse_state_theatre_dt(value: str) -> datetime:
    """Parse State Theatre ld+json dates like 'Dec 6, 2026 7.00pm'."""
    cleaned = re.sub(r"\s+", " ", value).strip()
    for fmt in (
        "%b %d, %Y %I.%M%p",
        "%B %d, %Y %I.%M%p",
        "%b %d, %Y %I:%M%p",
        "%B %d, %Y %I:%M%p",
        "%b %d, %Y",
        "%B %d, %Y",
    ):
        try:
            return datetime.strptime(cleaned, fmt).replace(tzinfo=SYDNEY)
        except ValueError:
            continue
    return parse_iso(cleaned)


def ld_location(loc: dict | None) -> str:
    if not loc:
        return ""
    addr = loc.get("address") or {}
    parts = [
        loc.get("name"),
        addr.get("streetAddress") if isinstance(addr, dict) else None,
        addr.get("addressLocality") if isinstance(addr, dict) else None,
    ]
    out = []
    for part in parts:
        if part and part not in out:
            out.append(part)
    return ", ".join(out)


def meta_description(soup: BeautifulSoup) -> str:
    tag = soup.find("meta", attrs={"name": "description"}) or soup.find(
        "meta", attrs={"property": "og:description"}
    )
    return tag.get("content", "").strip() if tag else ""


def event_from_ld(url: str, lookahead: timedelta = DEFAULT_LOOKAHEAD) -> Event | None:
    """Build an Event from a child page exposing schema.org ld+json."""
    try:
        node = find_ld_event(fetch_soup(url))
    except Exception as e:
        print(f"[ld] skipping {url}: {e}", flush=True)
        return None
    if not node or not node.get("startDate"):
        return None
    start = parse_iso(node["startDate"])
    if node.get("endDate"):
        end = parse_iso(node["endDate"])
    else:
        end = end_of_day(start)
    if not in_window(start, end, lookahead):
        return None
    full = format_full_description(node.get("name", ""), node.get("description", ""))
    return Event(
        event_start_time=to_epoch(start),
        event_end_time=to_epoch(end),
        short_description=summarise_description(full),
        full_description=full,
        location=ld_location(node.get("location")),
        notified_time=0,
        webpage_src=url,
    )


def gather_whats_on_sydney(lookahead: timedelta = WHATS_ON_LOOKAHEAD) -> list[Event]:
    base = "https://whatson.cityofsydney.nsw.gov.au"
    # Plain HTML, child pages carry schema.org Event ld+json.
    links: list[str] = []
    for page in (base + "/", base + "/dates/this-weekend", base + "/dates/next-week"):
        for a in fetch_soup(page).find_all("a", href=True):
            href = a["href"]
            if href.startswith("/events/"):
                full = base + href
                if full not in links:
                    links.append(full)
    events = []
    for link in links:
        ev = event_from_ld(link, lookahead=lookahead)
        if ev:
            events.append(ev)
    return events


def gather_oxford_art_factory(lookahead: timedelta = DEFAULT_LOOKAHEAD) -> list[Event]:
    # Homepage carousel lists "NAME" + "2 DECEMBER 2026" with a Moshtix link
    # for each event. The Moshtix page has the actual start time.
    soup = fetch_soup("https://oxfordartfactory.com/")
    seen = set()
    events = []
    for a in soup.find_all("a", href=lambda h: h and "moshtix" in h):
        url = a["href"]
        if url in seen:
            continue
        seen.add(url)
        try:
            page = fetch_soup(url)
        except Exception as e:
            print(f"[oxford] skipping {url}: {e}", flush=True)
            continue
        text = page.get_text(" ", strip=True)
        m = re.search(
            r"(\d{1,2}:\d{2}\s*[ap]m),\s*\w+\s+(\d{1,2}\s+\w+),\s*(\d{4})", text
        )
        if not m:
            continue
        start = datetime.strptime(
            f"{m.group(2)} {m.group(3)} {m.group(1).replace(' ', '')}",
            "%d %B %Y %I:%M%p",
        ).replace(tzinfo=SYDNEY)
        end = end_of_day(start)
        if not in_window(start, end, lookahead):
            continue
        title = page.find("meta", attrs={"property": "og:title"})
        full = meta_description(page)
        name = title.get("content", "") if title else ""
        full = format_full_description(name, full)
        events.append(
            Event(
                event_start_time=to_epoch(start),
                event_end_time=to_epoch(end),
                short_description=summarise_description(full),
                full_description=full,
                location="Oxford Art Factory, 38-46 Oxford St, Darlinghurst NSW 2010",
                notified_time=0,
                webpage_src=url,
            )
        )
    return events


def gather_home_bar(lookahead: timedelta = DEFAULT_LOOKAHEAD) -> list[Event]:
    soup = fetch_soup("https://www.homesydney.com/events/")
    seen = set()
    events = []
    for card in soup.select(".event-card"):
        link = card.find("a", href=lambda h: h and "/event/" in h)
        date_el = card.select_one(".event-card__date")
        if not link or not date_el or link["href"] in seen:
            continue
        seen.add(link["href"])
        date_txt = re.sub(r"\s+", " ", date_el.get_text(" ", strip=True))
        m = re.search(r"(\d{1,2} \w{3} \d{4})", date_txt)
        time_el = card.select_one(".event-card__time")
        time_txt = time_el.get_text(strip=True).lower() if time_el else "12:00am"
        if not m:
            continue
        try:
            start = datetime.strptime(f"{m.group(1)} {time_txt}", "%d %b %Y %I:%M%p")
        except ValueError:
            start = datetime.strptime(m.group(1), "%d %b %Y")
        start = start.replace(tzinfo=SYDNEY)
        end = end_of_day(start)
        if not in_window(start, end, lookahead):
            continue
        try:
            page = fetch_soup(link["href"])
        except Exception as e:
            print(f"[home] skipping {link['href']}: {e}", flush=True)
            continue
        title_el = card.select_one(".event-card__title")
        title = title_el.get_text(strip=True) if title_el else ""
        full = format_full_description(title, meta_description(page))
        events.append(
            Event(
                event_start_time=to_epoch(start),
                event_end_time=to_epoch(end),
                short_description=summarise_description(full),
                full_description=full,
                location="Home The Venue, 101/1-5 Wheat Rd, Sydney NSW 2000",
                notified_time=0,
                webpage_src=link["href"],
            )
        )
    return events


def gather_sydney_opera_house(lookahead: timedelta = DEFAULT_LOOKAHEAD) -> list[Event]:
    base = "https://www.sydneyoperahouse.com"
    seen: set[str] = set()
    events: list[Event] = []
    now, limit = window(lookahead)
    consecutive_past_pages = 0

    for page_num in range(15):
        url = (
            f"{base}/whats-on" if page_num == 0 else f"{base}/whats-on?page={page_num}"
        )
        soup = fetch_soup(url)
        cards = soup.select(".card")
        if not cards:
            break
        added_any = False
        page_has_in_window = False
        for card in cards:
            link = card.find("a", href=True)
            if not link:
                continue
            href = urljoin(base, link["href"])
            if href in seen or "/whats-on" in href:
                continue
            seen.add(href)
            added_any = True

            dates_el = card.select_one(".card__dates")
            date_range = (
                parse_date_range(dates_el.get_text(" ", strip=True), now)
                if dates_el
                else None
            )
            if date_range and not in_window(*date_range, lookahead):
                continue
            page_has_in_window = True

            try:
                child = fetch_soup(href)
            except Exception as e:
                print(f"[soh] skipping {href}: {e}", flush=True)
                continue

            node = find_ld_event(child)
            if not node:
                continue

            if date_range:
                start, end = date_range
                # For single-day events, use the exact start time from ld+json
                # (SOH emits UTC timestamps without a Z suffix).
                if end == end_of_day(start) and node.get("startDate"):
                    try:
                        exact = parse_iso(
                            node["startDate"], default_tz=timezone.utc
                        ).astimezone(SYDNEY)
                        if exact.date() == start.date():
                            start = exact
                            end = end_of_day(start)
                    except ValueError:
                        pass
            elif node.get("startDate"):
                start = parse_iso(
                    node["startDate"], default_tz=timezone.utc
                ).astimezone(SYDNEY)
                end = (
                    parse_iso(node["endDate"], default_tz=timezone.utc).astimezone(
                        SYDNEY
                    )
                    if node.get("endDate")
                    else end_of_day(start)
                )
            else:
                continue

            if not in_window(start, end, lookahead):
                continue

            name = node.get("name", "")
            desc = node.get("description", "") or meta_description(child)
            full = format_full_description(name, desc)
            location = (
                ld_location(node.get("location"))
                or "Sydney Opera House, Bennelong Point, Sydney"
            )
            events.append(
                Event(
                    event_start_time=to_epoch(start),
                    event_end_time=to_epoch(end),
                    short_description=summarise_description(full),
                    full_description=full,
                    location=location,
                    notified_time=0,
                    webpage_src=href,
                )
            )
        if not added_any:
            break
        if page_has_in_window:
            consecutive_past_pages = 0
        else:
            consecutive_past_pages += 1
            if consecutive_past_pages >= 2:
                break
    return events


def _gather_foundation_theatre(
    base_url: str,
    default_location: str,
    lookahead: timedelta = DEFAULT_LOOKAHEAD,
) -> list[Event]:
    soup = fetch_soup(f"{base_url}/whats-on")
    seen: set[str] = set()
    events: list[Event] = []

    for tile in soup.select("a.grid-tile[href]"):
        if (tile.get("data-filter") or "").strip().lower() == "coming soon":
            continue
        href = urljoin(base_url, tile["href"])
        if href in seen:
            continue
        seen.add(href)

        try:
            child = fetch_soup(href)
        except Exception as e:
            print(f"[foundation] skipping {href}: {e}", flush=True)
            continue

        ld_nodes = find_all_ld_events(child)
        in_win: list[tuple[datetime, datetime, dict]] = []
        for node in ld_nodes:
            if not node.get("startDate"):
                continue
            try:
                start = parse_iso(node["startDate"], default_tz=SYDNEY)
                end = (
                    parse_iso(node["endDate"], default_tz=SYDNEY)
                    if node.get("endDate")
                    else end_of_day(start)
                )
            except ValueError:
                continue
            if in_window(start, end, lookahead):
                in_win.append((start, end, node))

        if not in_win:
            continue

        earliest_start = min(s for s, _, _ in in_win)
        latest_end = max(e for _, e, _ in in_win)
        sample = in_win[0][2]
        name = sample.get("name", "")
        desc = sample.get("description", "") or meta_description(child)
        full = format_full_description(name, desc)
        location = ld_location(sample.get("location")) or default_location
        events.append(
            Event(
                event_start_time=to_epoch(earliest_start),
                event_end_time=to_epoch(latest_end),
                short_description=summarise_description(full),
                full_description=full,
                location=location,
                notified_time=0,
                webpage_src=href,
            )
        )
    return events


def gather_capitol_theatre(lookahead: timedelta = DEFAULT_LOOKAHEAD) -> list[Event]:
    return _gather_foundation_theatre(
        "https://www.capitoltheatre.com.au",
        "Capitol Theatre, 13 Campbell Street, Haymarket",
        lookahead=lookahead,
    )


def gather_sydney_lyric(lookahead: timedelta = DEFAULT_LOOKAHEAD) -> list[Event]:
    return _gather_foundation_theatre(
        "https://www.sydneylyric.com.au",
        "Sydney Lyric, 55 Pirrama Road, Pyrmont",
        lookahead=lookahead,
    )


def gather_state_theatre(lookahead: timedelta = DEFAULT_LOOKAHEAD) -> list[Event]:
    url = "https://www.statetheatre.com.au/show-calendar/"
    soup = fetch_soup(url)
    seen: set[str] = set()
    events: list[Event] = []
    now, limit = window(lookahead)

    for card in soup.select(".booking-events .event"):
        link = card.find(
            "a",
            href=lambda h: h
            and "/show-calendar/" in h
            and h.rstrip("/") != url.rstrip("/"),
        )
        if not link or link["href"] in seen:
            continue
        href = link["href"]
        seen.add(href)

        # Skip cards whose listed date starts strictly after our lookahead window.
        card_text = card.get_text(" ", strip=True)
        card_dates = parse_date_range(card_text, now)
        if card_dates and card_dates[0] > limit:
            continue

        try:
            child = fetch_soup(href)
        except Exception as e:
            print(f"[state] skipping {href}: {e}", flush=True)
            continue

        node = find_ld_event(child)
        if not node or not node.get("startDate"):
            continue
        try:
            start = parse_state_theatre_dt(node["startDate"])
            end = (
                parse_state_theatre_dt(node["endDate"])
                if node.get("endDate")
                else end_of_day(start)
            )
        except ValueError:
            continue
        if end <= start:
            end = end_of_day(start)
        if not in_window(start, end, lookahead):
            continue

        name = node.get("name", "")
        desc = node.get("description", "") or meta_description(child)
        full = format_full_description(name, desc)
        location = (
            ld_location(node.get("location")) or "State Theatre, 49 Market St, Sydney"
        )
        events.append(
            Event(
                event_start_time=to_epoch(start),
                event_end_time=to_epoch(end),
                short_description=summarise_description(full),
                full_description=full,
                location=location,
                notified_time=0,
                webpage_src=href,
            )
        )
    return events


def gather_theatre_royal(lookahead: timedelta = DEFAULT_LOOKAHEAD) -> list[Event]:
    base = "https://theatreroyalsydney.com"
    soup = fetch_soup(f"{base}/shows/")
    seen: set[str] = set()
    events: list[Event] = []
    now, _ = window(lookahead)

    for item in soup.select(".e-loop-item"):
        classes = item.get("class") or []
        if "shows_categories-past-shows" in classes:
            continue
        link = item.find(
            "a",
            href=lambda h: h
            and "/shows/" in h
            and h.rstrip("/") not in ("/shows", f"{base}/shows"),
        )
        if not link:
            continue
        href = urljoin(base, link["href"])
        if href in seen:
            continue
        seen.add(href)

        date_el = item.select_one(".start-date")
        date_text = date_el.get_text(" ", strip=True) if date_el else ""
        date_range = parse_date_range(date_text, now)
        if not date_range or not in_window(*date_range, lookahead):
            continue

        try:
            child = fetch_soup(href)
        except Exception as e:
            print(f"[royal] skipping {href}: {e}", flush=True)
            continue

        og_title = child.find("meta", attrs={"property": "og:title"})
        name = og_title.get("content", "") if og_title else ""
        name = re.sub(r"\s*[-–|]\s*Theatre Royal Sydney$", "", name).strip()
        desc = meta_description(child)
        full = format_full_description(name, desc)
        start, end = date_range
        events.append(
            Event(
                event_start_time=to_epoch(start),
                event_end_time=to_epoch(end),
                short_description=summarise_description(full),
                full_description=full,
                location="Theatre Royal Sydney, 108 King St, Sydney NSW 2000",
                notified_time=0,
                webpage_src=href,
            )
        )
    return events


def gather_musicals(lookahead: timedelta = DEFAULT_LOOKAHEAD) -> list[Event]:
    events: list[Event] = []
    events += run_gatherer(lambda: gather_sydney_opera_house(lookahead), "gather_sydney_opera_house")
    events += run_gatherer(lambda: gather_capitol_theatre(lookahead), "gather_capitol_theatre")
    events += run_gatherer(lambda: gather_state_theatre(lookahead), "gather_state_theatre")
    events += run_gatherer(lambda: gather_sydney_lyric(lookahead), "gather_sydney_lyric")
    events += run_gatherer(lambda: gather_theatre_royal(lookahead), "gather_theatre_royal")
    return events


def summarise_description(full_desc: str) -> str:
    return ""


def run_gatherer(fn, name: str | None = None) -> list[Event]:
    label = name or fn.__name__
    print(f"== {label} ==", flush=True)
    try:
        return fn()
    except Exception as e:
        print(f"[main] {label} failed: {e!r}", flush=True)
        return []


def main():
    cursor = init_db_connection()

    events: list[Event] = []
    events += run_gatherer(
        lambda: gather_home_bar(DEFAULT_LOOKAHEAD), "gather_home_bar"
    )
    events += run_gatherer(
        lambda: gather_oxford_art_factory(DEFAULT_LOOKAHEAD),
        "gather_oxford_art_factory",
    )
    events += run_gatherer(
        lambda: gather_whats_on_sydney(WHATS_ON_LOOKAHEAD),
        "gather_whats_on_sydney",
    )
    events += run_gatherer(
        lambda: gather_musicals(DEFAULT_LOOKAHEAD), "gather_musicals"
    )

    insert_into_db(cursor, events)
    for e in events:
        print(e)
    read_events_from_db(cursor)


if __name__ == "__main__":
    main()
