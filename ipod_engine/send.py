"""Inspect dropped files (converting when needed) into iOpenPod draft songs, off the main thread."""

from __future__ import annotations

import logging
import os
import threading
from concurrent.futures import ThreadPoolExecutor
from dataclasses import dataclass, field, replace
from pathlib import Path, PurePosixPath

from PySide6.QtCore import QObject, QRunnable, Signal

from iOpenPod.app.media.importing import ImportedSong, MusicImporter, relocate_song
from iOpenPod.app.media.inspection import MediaInspectionError
from iOpenPod.app.media.music_paths import MusicPathAllocator
from iOpenPod.app.track_conversion import convert_track_to_podcast
from iPodDB.library.models import MediaType
from storage import HostPath

from ipod_engine.convert import AUDIBLE_SUFFIXES, ConversionError, convert

logger = logging.getLogger("ipod_engine.send")

# Formats the iPod can't play: convert straight away instead of letting a full
# inspection fail first.
CONVERT_FIRST = {".flac", ".ogg", ".oga", ".opus", ".wma", ".ape", ".wv", ".mka", ".webm", ".dsf", ".dff", ".tta",
                 *AUDIBLE_SUFFIXES}  # (convert explains why Audible files can't be added)
# Files prepared at once (inspection copies and hashes each file; ffmpeg converts).
WORKERS = max(2, min(4, (os.cpu_count() or 4) // 2))


def quick_key(path: Path) -> tuple[str, str, str] | None:
    """The song_key from a cheap tag read, or None when the tags can't be read.

    Matches what the full inspection would produce (iOpenPod reads the same tags
    with mutagen and falls back to the file name for the title), so songs already
    on the iPod are skipped without copying and hashing the whole file.
    """
    try:
        import mutagen

        tags = mutagen.File(path, easy=True)
    except Exception:  # unreadable here; the full inspection decides
        return None
    if tags is None:
        return None

    def first(name: str) -> str:
        values = tags.get(name) or [""]
        return str(values[0])

    return song_key(first("title") or path.stem, first("artist"), first("album"))


def song_key(title: str, artist: str, album: str) -> tuple[str, str, str]:
    """Identity used to spot songs already on the iPod."""
    return (title.casefold().strip(), artist.casefold().strip(), album.casefold().strip())


def filed_key(key: tuple[str, str, str], kind: str, folder: str) -> tuple[str, str, str]:
    """The song_key a file gets once on the iPod: episodes and books without an album are
    filed under a name (see as_podcast and as_audiobook)."""
    title, artist, album = key
    if not album and kind == "podcast":
        album = artist or "podcasts"
    elif not album and kind == "audiobook":
        album = folder.casefold().strip() or title
    return (title, artist, album)


def as_podcast(song: ImportedSong, source: Path) -> ImportedSong:
    """Make a prepared song a podcast episode. The iPod orders episodes by release date,
    so files without one use the date of the dropped file."""
    track = convert_track_to_podcast(song.track)
    if not track.metadata.release_date:
        try:
            released = int(source.stat().st_mtime)
        except OSError:
            released = 0
        track = replace(track, metadata=replace(track.metadata, release_date=released))
    return replace(song, track=track)


def as_audiobook(song: ImportedSong, folder: str = "", part: int = 0) -> ImportedSong:
    """Make a prepared song an audiobook (or one part of it): the album is the book.

    Without an album tag, parts dropped in a folder belong to the book named after the
    folder; a loose file is its own book. Parts without a track number keep drop order."""
    track = song.track
    return replace(song, track=replace(
        track,
        album=track.album.strip() or folder.strip() or track.title,
        genre=track.genre.strip() or "Audiobook",
        track_number=track.track_number or part,
        media_types=(MediaType.AUDIOBOOK,),
        metadata=replace(track.metadata, podcast=False, remember_position=True, skip_shuffle=True),
    ))


@dataclass
class ImportOutcome:
    songs: list[ImportedSong] = field(default_factory=list)
    order: list[int | str] = field(default_factory=list)  # existing track id or new location
    failures: int = 0
    skipped: int = 0
    error: str | None = None  # the whole batch failed (nothing was added)


class _ImportSignals(QObject):
    item = Signal(str, str, str)  # file name, state (converting/ready/converted/existing/skipped/failed), detail
    progress = Signal(int, int)
    done = Signal(object)


class ImportJob(QRunnable):
    def __init__(self, files, profile, occupied, existing: dict, work_dir: Path,
                 kind: str = "music", folders: dict[Path, str] | None = None) -> None:
        super().__init__()
        self.files, self.profile, self.work_dir = files, profile, work_dir
        self.occupied, self.existing = occupied, existing
        self.kind = kind  # "music", "podcast" or "audiobook"
        self.folders = folders or {}  # the folder name of each file that came from a dropped folder
        self.signals = _ImportSignals()

    def run(self) -> None:
        # Always report back, or the engine would stay "busy" until a restart.
        try:
            self._run()
        except Exception as error:
            logger.exception("Preparing songs failed")
            self.signals.done.emit(ImportOutcome(error=str(error) or type(error).__name__))

    def _known(self, key: tuple[str, str, str], path: Path) -> tuple[str, str, str] | None:
        """The key this song is already on the iPod under, if it is."""
        if key in self.existing:
            return key
        kind = "audiobook" if self.kind == "music" and path.suffix.lower() == ".m4b" else self.kind
        filed = filed_key(key, kind, self.folders.get(path, ""))
        return filed if filed in self.existing else None

    def _run(self) -> None:
        outcome = ImportOutcome()
        allocator = MusicPathAllocator(
            self.profile.capabilities.database.music_directory_count, self.occupied
        )
        total = len(self.files)
        finished = 0
        lock = threading.Lock()
        local = threading.local()  # one importer per worker thread

        def prepare(path: Path):
            """Inspect (and convert if needed) one file; runs on a worker thread."""
            nonlocal finished
            try:
                key = quick_key(path)
                if key is not None and (known := self._known(key, path)) is not None:
                    return path, "existing", known, None
                importer = getattr(local, "importer", None) or MusicImporter()
                local.importer = importer
                return path, "song", self._inspect(importer, path), None
            except Exception as error:  # reported per file below; the batch goes on
                return path, "failed", None, error
            finally:
                with lock:
                    finished += 1
                    self.signals.progress.emit(finished, total)

        self.signals.progress.emit(0, total)
        seen: set[tuple[str, str, str]] = set()
        parts: dict[str, int] = {}  # files so far in each audiobook
        with ThreadPoolExecutor(max_workers=WORKERS, thread_name_prefix="prepare") as pool:
            # Results come back in drop order, so playlists keep the order dropped.
            for path, kind, value, error in pool.map(prepare, self.files):
                if kind == "failed":
                    if not isinstance(error, (MediaInspectionError, ConversionError, ValueError, OSError)):
                        logger.error("Import failed for %s", path, exc_info=error)
                    outcome.failures += 1
                    self.signals.item.emit(path.name, "failed", str(error))
                    continue
                if kind == "existing":
                    outcome.skipped += 1
                    outcome.order.append(self.existing[value])
                    self.signals.item.emit(path.name, "existing", "Already on iPod")
                    continue
                song, converted = value
                track = song.track
                label = f"{track.artist} – {track.title}" if track.artist else track.title
                key = song_key(track.title, track.artist, track.album)
                if (known := self._known(key, path)) is not None:
                    outcome.skipped += 1
                    outcome.order.append(self.existing[known])
                    self.signals.item.emit(path.name, "existing", label)
                    continue
                if key in seen:
                    outcome.skipped += 1
                    self.signals.item.emit(path.name, "skipped", "Duplicate in this drop")
                    continue
                seen.add(key)
                extension = PurePosixPath(song.source.media.file.relative_path).suffix[1:]
                song = relocate_song(song, allocator.allocate(extension))
                if self.kind == "podcast":
                    song = as_podcast(song, path)
                elif self.kind == "audiobook" or MediaType.AUDIOBOOK in track.media_types:
                    # .m4b files are audiobooks wherever they're dropped.
                    folder = self.folders.get(path, "")
                    book = (track.album or folder).casefold()
                    parts[book] = parts.get(book, 0) + 1
                    song = as_audiobook(song, folder, parts[book] if folder else 0)
                outcome.songs.append(song)
                outcome.order.append(song.track.metadata.location.casefold())
                self.signals.item.emit(path.name, "converted" if converted else "ready", label)
        self.signals.progress.emit(total, total)
        self.signals.done.emit(outcome)

    def _inspect(self, importer: MusicImporter, path: Path) -> tuple[ImportedSong, bool]:
        noop = lambda: None  # noqa: E731
        if path.suffix.lower() not in CONVERT_FIRST:
            try:
                return importer.inspect(HostPath(path.resolve()), self.profile, checkpoint=noop), False
            except MediaInspectionError as error:
                if error.code != "media.incompatible":
                    raise
        self.signals.item.emit(path.name, "converting", "")
        spoken = self.kind != "music" or path.suffix.lower() == ".m4b"
        converted = convert(path, self.work_dir, spoken=spoken)
        song = importer.inspect(HostPath(converted), self.profile, checkpoint=noop)
        return song, True
