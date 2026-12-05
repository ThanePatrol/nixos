from dataclasses import asdict, dataclass, field
import hashlib
import json
import os
from pathlib import Path
import re
import shutil
import sys
import tempfile
import time
from typing import Any

import requests


@dataclass
class Mapping:
    old_name: str
    new_name: str
    file_size: int | None = None
    file_hash: str = ""


@dataclass
class State:
    mappings: list[Mapping] = field(default_factory=list)


TORRENT_DIR = Path("/var/lib/qBittorrent/qBittorrent/downloads/")
JELLYFIN_MOVIE_DIR = Path("/var/lib/jellyfin/Movies")
JELLYFIN_SHOW_DIR = Path("/var/lib/jellyfin/Shows")
LLM_URL = "http://localhost:9000/v1/chat/completions"

FILETYPE_PATTERN = re.compile(r".*\.(mp4|mkv|srt)$", re.IGNORECASE)
VIDEO_PATTERN = re.compile(r".*\.(mp4|mkv)$", re.IGNORECASE)
SUBTITLE_PATTERN = re.compile(r".*\.srt$", re.IGNORECASE)
IGNORE_TMP_PARTS = re.compile(r"^(temp|\.unwanted|.*\.(parts?|!qB))$", re.IGNORECASE)

LLM_MAX_RETRIES = 3
LLM_RETRY_BASE_DELAY_SECONDS = 2.0
LLM_REQUEST_TIMEOUT_SECONDS = 120
RENAME_BATCH_SIZE = 25


def load_state(state_file: Path) -> State:
    if not state_file.exists():
        return State()

    raw = state_file.read_text(encoding="utf-8").strip()
    if not raw:
        return State()

    data = json.loads(raw)
    if not isinstance(data, dict):
        raise ValueError(f"State file {state_file} must contain a JSON object")

    raw_mappings = data.get("mappings", [])
    if not isinstance(raw_mappings, list):
        raise ValueError(f"State file {state_file} 'mappings' field must be a list")

    mappings: list[Mapping] = []
    for item in raw_mappings:
        if not isinstance(item, dict):
            continue
        mappings.append(
            Mapping(
                old_name=str(item.get("old_name", "")),
                new_name=str(item.get("new_name", "")),
                file_size=item.get("file_size"),
                file_hash=str(item.get("file_hash", "")),
            )
        )
    return State(mappings=mappings)


def save_state(state: State, state_file: Path) -> None:
    state_file.parent.mkdir(parents=True, exist_ok=True)
    serialized = json.dumps(asdict(state), indent=4)
    fd, tmp_name = tempfile.mkstemp(dir=state_file.parent, prefix=".state.", suffix=".tmp")
    tmp_path = Path(tmp_name)
    try:
        with os.fdopen(fd, "w", encoding="utf-8") as f:
            f.write(serialized)
        os.replace(tmp_path, state_file)
    except Exception:
        tmp_path.unlink(missing_ok=True)
        raise


def populate_jellyfin_state(
    state: State,
    movie_dir: Path = JELLYFIN_MOVIE_DIR,
    show_dir: Path = JELLYFIN_SHOW_DIR,
) -> None:
    # Prune stale mappings whose Jellyfin destination no longer exists.
    state.mappings = [
        m for m in state.mappings if m.new_name and Path(m.new_name).is_file()
    ]
    populate_state_from_dir(movie_dir, state)
    populate_state_from_dir(show_dir, state)


def populate_state_from_dir(directory: Path, state: State) -> None:
    if not directory.exists():
        return

    by_new_name: dict[str, list[Mapping]] = {}
    for mapping in state.mappings:
        by_new_name.setdefault(mapping.new_name, []).append(mapping)

    for jf_file in sorted(directory.rglob("*")):
        if not jf_file.is_file():
            continue
        resolved = str(jf_file.resolve())
        size = jf_file.stat().st_size
        existing = by_new_name.get(resolved)
        if existing:
            for mapping in existing:
                if mapping.file_size != size:
                    mapping.file_size = size
                    mapping.file_hash = ""
        else:
            new_mapping = Mapping(old_name="", new_name=resolved, file_size=size)
            state.mappings.append(new_mapping)
            by_new_name.setdefault(resolved, []).append(new_mapping)


def get_file_hash(filepath: Path, algorithm: str = "sha256", chunk_size: int = 65536) -> str:
    h = hashlib.new(algorithm)
    with open(filepath, "rb") as f:
        while chunk := f.read(chunk_size):
            h.update(chunk)
    return h.hexdigest()


def is_in_jellyfin(file: Path, state: State) -> bool:
    resolved_file = str(file.resolve())
    file_stat = file.stat()
    file_size = file_stat.st_size

    # Fast path 1: already recorded by source path with an existing Jellyfin destination.
    for mapping in state.mappings:
        if (
            mapping.old_name
            and mapping.new_name
            and mapping.old_name == resolved_file
            and Path(mapping.new_name).is_file()
        ):
            return True

    # Collect existing Jellyfin entries matching the exact file size (for inode & hash checks).
    size_candidates: list[Mapping] = []
    for mapping in state.mappings:
        if not mapping.new_name:
            continue
        jf_path = Path(mapping.new_name)
        if not jf_path.is_file():
            continue
        if mapping.file_size is None:
            mapping.file_size = jf_path.stat().st_size
        if mapping.file_size == file_size:
            size_candidates.append(mapping)

    if not size_candidates:
        return False

    # Fast path 2: hardlink (same device and inode).
    for mapping in size_candidates:
        jf_stat = Path(mapping.new_name).stat()
        if jf_stat.st_ino == file_stat.st_ino and jf_stat.st_dev == file_stat.st_dev:
            _record_existing_match(state, mapping, resolved_file, file_size, mapping.file_hash)
            return True

    # Content check: compare SHA-256 hashes lazily for non-empty size-matching candidates.
    if file_size == 0:
        return False

    src_hash = get_file_hash(file)
    for mapping in size_candidates:
        if not mapping.file_hash:
            mapping.file_hash = get_file_hash(Path(mapping.new_name))
        if mapping.file_hash == src_hash:
            _record_existing_match(state, mapping, resolved_file, file_size, src_hash)
            return True

    return False


def _record_existing_match(
    state: State,
    mapping: Mapping,
    resolved_src: str,
    file_size: int,
    file_hash: str,
) -> None:
    if not mapping.old_name:
        mapping.old_name = resolved_src
    elif mapping.old_name != resolved_src:
        state.mappings.append(
            Mapping(
                old_name=resolved_src,
                new_name=mapping.new_name,
                file_size=file_size,
                file_hash=file_hash,
            )
        )


def move_file(dst_path: Path, src_path: Path) -> None:
    dst_path.parent.mkdir(parents=True, exist_ok=True)
    shutil.move(str(src_path), str(dst_path))


def _extract_body_from_content(content: str) -> list[Any] | None:
    text = content.strip()
    candidates: list[str] = []

    fence_match = re.search(r"```(?:json)?\s*(.*?)\s*```", text, re.DOTALL | re.IGNORECASE)
    if fence_match:
        candidates.append(fence_match.group(1).strip())

    candidates.append(text)

    first_brace = text.find("{")
    last_brace = text.rfind("}")
    if first_brace != -1 and last_brace > first_brace:
        candidates.append(text[first_brace:last_brace + 1])

    for candidate in candidates:
        try:
            parsed = json.loads(candidate)
        except json.JSONDecodeError:
            continue
        if isinstance(parsed, dict) and isinstance(parsed.get("body"), list):
            return parsed["body"]

    return None


def make_llm_call(
    prompt: dict[str, Any],
    url: str = LLM_URL,
    max_retries: int = LLM_MAX_RETRIES,
    retry_base_delay: float = LLM_RETRY_BASE_DELAY_SECONDS,
    timeout: int = LLM_REQUEST_TIMEOUT_SECONDS,
) -> list[Any]:
    attempts = max(1, max_retries)
    for attempt in range(attempts):
        try:
            response = requests.post(url, json=prompt, timeout=timeout)
        except requests.RequestException as exc:
            print(f"LLM request failed (attempt {attempt + 1}/{attempts}): {exc}")
            if attempt + 1 < attempts:
                time.sleep(retry_base_delay * (2 ** attempt))
            continue

        if response.status_code != 200:
            print(
                f"LLM call failed with status {response.status_code} "
                f"(attempt {attempt + 1}/{attempts}): {response.text[:200]}"
            )
            if attempt + 1 < attempts:
                time.sleep(retry_base_delay * (2 ** attempt))
            continue

        try:
            body = response.json()
        except ValueError as exc:
            print(f"LLM returned non-JSON response (attempt {attempt + 1}/{attempts}): {exc}")
            if attempt + 1 < attempts:
                time.sleep(retry_base_delay * (2 ** attempt))
            continue

        choices = body.get("choices") if isinstance(body, dict) else None
        message = choices[0].get("message") if isinstance(choices, list) and len(choices) == 1 and isinstance(choices[0], dict) else None
        content = message.get("content") if isinstance(message, dict) else None

        if not isinstance(content, str) or not content.strip():
            print(f"Malformed LLM response body (attempt {attempt + 1}/{attempts}): {body}")
            if attempt + 1 < attempts:
                time.sleep(retry_base_delay * (2 ** attempt))
            continue

        parsed_body = _extract_body_from_content(content)
        if parsed_body is not None:
            print(f"LLM body: {parsed_body}")
            return parsed_body

        print(f"Failed to deserialize LLM JSON (attempt {attempt + 1}/{attempts}): {content}")
        if attempt + 1 < attempts:
            time.sleep(retry_base_delay * (2 ** attempt))

    return []


def chown_recursive(path: Path, user: str, group: str) -> None:
    if not path.exists():
        return

    shutil.chown(path.resolve(), user=user, group=group)

    for root, dirs, files in os.walk(path):
        for d in dirs:
            shutil.chown(os.path.join(root, d), user=user, group=group)
        for f in files:
            shutil.chown(os.path.join(root, f), user=user, group=group)


def _should_ignore_path(rel_path: Path) -> bool:
    return any(IGNORE_TMP_PARTS.match(part) for part in rel_path.parts)


def collect_pending_groups(torrent_dir: Path, state: State) -> list[list[Path]]:
    if not torrent_dir.exists():
        return []

    groups: list[list[Path]] = []
    top_videos: list[Path] = []
    top_subtitles: list[Path] = []

    for entry in sorted(torrent_dir.iterdir()):
        if IGNORE_TMP_PARTS.match(entry.name):
            print(f"Skipping temporary entry: {entry.name}")
            continue

        if entry.is_dir():
            dir_files: list[Path] = []
            for f in sorted(entry.rglob("*")):
                if not f.is_file():
                    continue
                if _should_ignore_path(f.relative_to(torrent_dir)):
                    continue
                if not FILETYPE_PATTERN.match(f.name):
                    continue
                if is_in_jellyfin(f, state):
                    print(f"Skipping {f} as already in Jellyfin")
                    continue
                dir_files.append(f)
            if dir_files:
                groups.append(dir_files)
        elif entry.is_file():
            if not FILETYPE_PATTERN.match(entry.name):
                continue
            if is_in_jellyfin(entry, state):
                print(f"Skipping {entry} as already in Jellyfin")
                continue
            if VIDEO_PATTERN.match(entry.name):
                top_videos.append(entry)
            elif SUBTITLE_PATTERN.match(entry.name):
                top_subtitles.append(entry)

    # Associate top-level .srt files with matching top-level video files so they get renamed together.
    # Sort videos by descending stem length so more specific names match first.
    associated_subs: dict[Path, list[Path]] = {v: [] for v in top_videos}
    unmatched_subs: list[Path] = []
    videos_by_stem_len = sorted(top_videos, key=lambda v: len(v.stem), reverse=True)

    for sub in top_subtitles:
        sub_stem_lower = sub.stem.lower()
        matched_video: Path | None = None
        for video in videos_by_stem_len:
            video_stem_lower = video.stem.lower()
            if sub_stem_lower == video_stem_lower or sub_stem_lower.startswith(video_stem_lower + "."):
                matched_video = video
                break
        if matched_video is not None:
            associated_subs[matched_video].append(sub)
        else:
            unmatched_subs.append(sub)

    for video in top_videos:
        groups.append([video, *associated_subs[video]])

    for sub in unmatched_subs:
        groups.append([sub])

    return groups


def _build_categorize_prompt(rel_paths: list[str]) -> dict[str, Any]:
    sample_msg = ",,,".join(rel_paths[:20])
    return {
        "messages": [
            {
                "role": "system",
                "content": (
                    "You are a specialized media management assistant. "
                    "Identify whether the provided file paths belong to a Movie or a TV show. "
                    'Output ONLY {"body": ["movie"]} or {"body": ["show"]}. '
                    "No explanations or chatter."
                ),
            },
            {"role": "user", "content": sample_msg},
        ],
        "temperature": 0,
        "max_tokens": 64,
    }


def _build_rename_prompt(rel_paths: list[str], is_show: bool) -> dict[str, Any]:
    msg = ",,,".join(rel_paths)
    if is_show:
        system_content = (
            "You are a specialized media management assistant. "
            "You are given relative paths of .mkv, .mp4, or .srt TV show files separated by ,,,. "
            'Output the new relative file paths in the format "Series Name (year)/Season 01/Series Name S01E01.<file-extension>". '
            'Keep each "old" value IDENTICAL to the exact input path string. '
            "Keep the original file extension for every file. "
            "Note .srt files must share the same base name as the episode they belong to; "
            "if there are multiple .srt files for the same episode, differentiate them with language/descriptor suffixes like .en.srt or .fr.srt. "
            'Output ONLY {"body": [{"old": "<exact_input_path>", "new": "Series Name (year)/Season 01/Series Name S01E01.<file-extension>"}]}. '
            "No explanations or chatter, only valid JSON."
        )
    else:
        system_content = (
            "You are a specialized media management assistant. "
            "You are given relative paths of .mkv, .mp4, or .srt movie files separated by ,,,. "
            'Output the new relative file paths in the format "Movie Name (year)/Movie Name (year).<file-extension>". '
            'Keep each "old" value IDENTICAL to the exact input path string. '
            "Keep the original file extension for every file. "
            "Note .srt files must share the same base name as the movie they belong to; "
            "if there are multiple .srt files for the same movie, differentiate them with language/descriptor suffixes like .en.srt or .fr.srt. "
            'Output ONLY {"body": [{"old": "<exact_input_path>", "new": "Movie Name (year)/Movie Name (year).<file-extension>"}]}. '
            "No explanations or chatter, only valid JSON."
        )

    return {
        "messages": [
            {"role": "system", "content": system_content},
            {"role": "user", "content": msg},
        ],
        "temperature": 0,
        "max_tokens": 4096,
    }


def _resolve_source_path(
    old_raw: str,
    torrent_dir: Path,
    by_rel: dict[str, Path],
    by_name: dict[str, list[Path]],
) -> Path | None:
    cleaned = old_raw.strip()
    if not cleaned:
        return None

    torrent_prefix = str(torrent_dir.resolve()) + "/"
    if cleaned.startswith(torrent_prefix):
        cleaned = cleaned[len(torrent_prefix):]
    if cleaned.startswith("./"):
        cleaned = cleaned[2:]
    cleaned = cleaned.lstrip("/")

    if cleaned in by_rel:
        return by_rel[cleaned]

    name = Path(cleaned).name
    matches = by_name.get(name, [])
    if len(matches) == 1:
        return matches[0]

    return None


def _disambiguate_subtitle_path(dst_path: Path, planned_dsts: set[Path]) -> Path:
    stem = dst_path.stem
    suffix = dst_path.suffix
    counter = 1
    while True:
        candidate = dst_path.with_name(f"{stem}.{counter}{suffix}")
        if candidate not in planned_dsts and not candidate.exists():
            return candidate
        counter += 1


def resolve_rename_mappings(
    renamed_paths: list[Any],
    batch_files: list[Path],
    torrent_dir: Path,
    target_base_dir: Path,
) -> list[tuple[Path, Path]]:
    by_rel: dict[str, Path] = {}
    by_name: dict[str, list[Path]] = {}
    for f in batch_files:
        rel = f.relative_to(torrent_dir).as_posix()
        by_rel[rel] = f
        by_name.setdefault(f.name, []).append(f)

    resolved_base = target_base_dir.resolve()
    matched_srcs: set[Path] = set()
    planned_dsts: set[Path] = set()
    planned_moves: list[tuple[Path, Path]] = []

    for item in renamed_paths:
        if not isinstance(item, dict):
            print(f"Skipping non-object rename entry: {item}")
            continue

        old_raw = item.get("old")
        new_raw = item.get("new")
        if not isinstance(old_raw, str) or not isinstance(new_raw, str):
            print(f"Skipping malformed rename entry: {item}")
            continue

        src_path = _resolve_source_path(old_raw, torrent_dir, by_rel, by_name)
        if src_path is None:
            print(f"Skipping unrecognized source path from LLM: {old_raw!r}")
            continue
        if src_path in matched_srcs:
            print(f"Skipping duplicate source path from LLM: {src_path}")
            continue

        new_rel_str = new_raw.strip().lstrip("/")
        if not new_rel_str or new_rel_str.endswith("/"):
            print(f"Skipping empty or directory destination path for {src_path}: {new_raw!r}")
            continue

        new_rel = Path(new_rel_str)
        if ".." in new_rel.parts:
            print(f"Skipping unsafe destination path with traversal: {new_raw!r}")
            continue

        src_ext = src_path.suffix.lower()
        if not new_rel.name.lower().endswith(src_ext):
            if FILETYPE_PATTERN.match(new_rel.name):
                print(f"Skipping destination with mismatched extension: {src_path.name} -> {new_raw!r}")
                continue
            new_rel = new_rel.with_name(new_rel.name + src_ext)

        dst_path = (resolved_base / new_rel).resolve()
        if dst_path == resolved_base or not dst_path.is_relative_to(resolved_base):
            print(f"Skipping destination outside target directory: {new_raw!r}")
            continue

        if dst_path in planned_dsts:
            if src_ext == ".srt":
                dst_path = _disambiguate_subtitle_path(dst_path, planned_dsts)
            else:
                print(f"Skipping colliding destination path in batch: {dst_path}")
                continue

        matched_srcs.add(src_path)
        planned_dsts.add(dst_path)
        planned_moves.append((dst_path, src_path))

    return planned_moves


def process_torrents(
    state: State,
    state_file: Path,
    torrent_dir: Path = TORRENT_DIR,
    movie_dir: Path = JELLYFIN_MOVIE_DIR,
    show_dir: Path = JELLYFIN_SHOW_DIR,
    llm_url: str = LLM_URL,
    chown_user: str | None = "jellyfin",
    chown_group: str | None = "jellyfin",
) -> int:
    populate_jellyfin_state(state=state, movie_dir=movie_dir, show_dir=show_dir)
    groups = collect_pending_groups(torrent_dir, state)
    moved_count = 0

    for group_files in groups:
        rel_paths = [f.relative_to(torrent_dir).as_posix() for f in group_files]
        print(f"Checking group: {rel_paths}")

        category_body = make_llm_call(_build_categorize_prompt(rel_paths), url=llm_url)
        if len(category_body) != 1 or not isinstance(category_body[0], str):
            print(f"Unexpected categorization response: {category_body}")
            continue

        category = category_body[0].strip().lower()
        if category not in ("movie", "show"):
            print(f"Unrecognized category from LLM: {category_body[0]!r}")
            continue

        is_show = category == "show"
        target_base_dir = show_dir if is_show else movie_dir

        group_moved = False
        for i in range(0, len(group_files), RENAME_BATCH_SIZE):
            batch_files = group_files[i:i + RENAME_BATCH_SIZE]
            batch_rel_paths = [f.relative_to(torrent_dir).as_posix() for f in batch_files]
            renamed_paths = make_llm_call(
                _build_rename_prompt(batch_rel_paths, is_show=is_show),
                url=llm_url,
            )
            if not renamed_paths:
                print(f"LLM returned no rename mappings for batch: {batch_rel_paths}")
                continue

            planned_moves = resolve_rename_mappings(
                renamed_paths=renamed_paths,
                batch_files=batch_files,
                torrent_dir=torrent_dir,
                target_base_dir=target_base_dir,
            )
            print(f"Planned movements: {[(str(src), str(dst)) for dst, src in planned_moves]}")

            for dst_path, src_path in planned_moves:
                if not src_path.is_file():
                    print(f"Skipping missing source file: {src_path}")
                    continue

                resolved_src = str(src_path.resolve())
                file_size = src_path.stat().st_size

                if dst_path.exists():
                    dst_hash = ""
                    is_identical = False
                    if (
                        dst_path.is_file()
                        and dst_path.stat().st_size == file_size
                        and file_size > 0
                    ):
                        dst_hash = get_file_hash(dst_path)
                        is_identical = get_file_hash(src_path) == dst_hash

                    if is_identical:
                        print(f"Destination {dst_path} already has identical content; recording mapping")
                        state.mappings.append(
                            Mapping(
                                old_name=resolved_src,
                                new_name=str(dst_path.resolve()),
                                file_size=file_size,
                                file_hash=dst_hash,
                            )
                        )
                    else:
                        print(f"Skipping move because destination already exists: {dst_path}")
                    continue

                move_file(dst_path=dst_path, src_path=src_path)
                state.mappings.append(
                    Mapping(
                        old_name=resolved_src,
                        new_name=str(dst_path.resolve()),
                        file_size=file_size,
                    )
                )
                moved_count += 1
                group_moved = True

        if group_moved:
            save_state(state, state_file)

    if moved_count > 0 and chown_user and chown_group:
        chown_recursive(show_dir, chown_user, chown_group)
        chown_recursive(movie_dir, chown_user, chown_group)

    save_state(state, state_file)
    return moved_count


def main() -> None:
    state_dir = os.environ.get("STATE_DIRECTORY")
    if not state_dir:
        print("STATE_DIRECTORY environment variable is not set", file=sys.stderr)
        sys.exit(1)

    state_file = Path(state_dir) / "state.json"
    try:
        global_state = load_state(state_file)
    except (json.JSONDecodeError, ValueError) as exc:
        print(f"Failed to load state from {state_file}: {exc}", file=sys.stderr)
        sys.exit(1)

    process_torrents(state=global_state, state_file=state_file)


if __name__ == "__main__":
    main()
