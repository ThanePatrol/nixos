import sqlite3
import os
from dataclasses import dataclass, astuple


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


def init_db_connection() -> sqlite3.Cursor:
    path = os.environ["DB_PATH"]
    assert path != ""

    con = sqlite3.connect(path)
    cursor = con.cursor()
    cursor.row_factory = lambda cursor, row: Event(*row)
    return cursor


def insert_into_db(cursor: sqlite3.Cursor, events: list[Event]):
    cursor.executemany("INSERT INTO Events VALUES (?)", [astuple(e) for e in events])


def gather_whats_on_sydney() -> list[Event]:
    url = "https://whatson.cityofsydney.nsw.gov.au/"
    # TODO: iterate through all child events coming up in the next week

    return []


def gather_oxford_art_factory() -> list[Event]:
    url = "https://oxfordartfactory.com/"
    # TODO: iterate through all child events coming up in the next week

    return []


def gather_home_bar() -> list[Event]:
    url = "https://www.homesydney.com/events/"
    # TODO: iterate through all child events coming up in the next week

    return []


def main():
    cursor = init_db_connection()
    events = []
    events.append(gather_home_bar())
    events.append(gather_oxford_art_factory())
    events.append(gather_whats_on_sydney())
    insert_into_db(cursor, events)


if __name__ == "__main__":
    main()
