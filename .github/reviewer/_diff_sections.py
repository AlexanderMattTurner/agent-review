"""The one shared parse that splits a unified diff into per-file sections."""

# The only reliable boundary: an added line can forge `+++ b/...`, but never
# "diff --git" at column 0.
FILE_HEADER = "diff --git "


def split_into_files(diff_text: str) -> tuple[list[str], list[list[str]]]:
    """(preamble, files): the lines before the first header, and each file's lines."""
    lines = diff_text.splitlines(keepends=True)
    preamble: list[str] = []
    files: list[list[str]] = []
    for line in lines:
        if line.startswith(FILE_HEADER):
            files.append([line])
        elif files:
            files[-1].append(line)
        else:
            preamble.append(line)
    return preamble, files


def unquote_path(quoted: str) -> str:
    """Decode git's C-style path quoting. `\\303\\251` is two octal BYTES of one
    UTF-8 character, so the round trip through latin-1 recovers the bytes."""
    escaped = quoted.encode("utf-8", "backslashreplace").decode(
        "unicode_escape", "replace"
    )
    return escaped.encode("latin-1", "replace").decode("utf-8", "replace")


def file_path_of(section: list[str]) -> str:
    """The b-side path from a `diff --git a/x b/y` header.

    Split from the right, because a path can contain a space. Callers compare the
    path against GitHub's plain names, so a quoted path is decoded."""
    header = section[0].rstrip("\n")
    tail = header[len(FILE_HEADER) :]
    quoted = tail.rfind(' "b/')
    if quoted != -1 and tail.endswith('"'):
        return unquote_path(tail[quoted + 4 : -1])
    b_side = tail.rsplit(" b/", 1)
    return b_side[-1] if len(b_side) == 2 else tail
