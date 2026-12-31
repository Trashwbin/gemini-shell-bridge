"""Streaming UTF-8 + ANSI/VT terminal emulator and clean text renderer.

Zero third-party dependencies (Python stdlib only).
Handles:
- Incremental UTF-8 decoding across arbitrary read() chunk boundaries.
- Streaming ANSI/VT escape parsing (CSI, OSC, DCS/APC/PM, 2-byte ESC) without tearing.
- Alternate screen buffer detection (?1049h/l, ?1047h/l, ?47h/l) and 2D screen grid rendering.
- Clean incremental text rendering for normal CLI output (strips control sequences,
  normalizes CRLF, folds carriage-return progress overwrites, handles backspace).
"""
from __future__ import annotations

import codecs


class _ScreenBuffer:
    """2D character cell grid for VT screen snapshots."""

    def __init__(self, cols: int, rows: int) -> None:
        self.cols = max(1, cols)
        self.rows = max(1, rows)
        self.grid: list[list[str]] = [[" "] * self.cols for _ in range(self.rows)]
        self.row = 0
        self.col = 0
        self.saved_row = 0
        self.saved_col = 0
        self.scroll_top = 0
        self.scroll_bottom = self.rows - 1
        self._wrap_pending = False

    def clear(self) -> None:
        self.grid = [[" "] * self.cols for _ in range(self.rows)]
        self.row = 0
        self.col = 0
        self._wrap_pending = False

    def resize(self, cols: int, rows: int) -> None:
        new_cols = max(1, cols)
        new_rows = max(1, rows)
        new_grid: list[list[str]] = [[" "] * new_cols for _ in range(new_rows)]
        copy_rows = min(self.rows, new_rows)
        copy_cols = min(self.cols, new_cols)
        for r in range(copy_rows):
            new_grid[r][:copy_cols] = self.grid[r][:copy_cols]
        self.cols = new_cols
        self.rows = new_rows
        self.grid = new_grid
        self.row = min(self.row, self.rows - 1)
        self.col = min(self.col, self.cols - 1)
        self.scroll_top = 0
        self.scroll_bottom = self.rows - 1
        self._wrap_pending = False

    def _scroll_up(self, count: int = 1) -> None:
        top, bot = self.scroll_top, self.scroll_bottom
        for _ in range(max(1, count)):
            del self.grid[top]
            self.grid.insert(bot, [" "] * self.cols)

    def _scroll_down(self, count: int = 1) -> None:
        top, bot = self.scroll_top, self.scroll_bottom
        for _ in range(max(1, count)):
            del self.grid[bot]
            self.grid.insert(top, [" "] * self.cols)

    def linefeed(self) -> None:
        self._wrap_pending = False
        if self.row == self.scroll_bottom:
            self._scroll_up(1)
        elif self.row < self.rows - 1:
            self.row += 1

    def reverse_index(self) -> None:
        self._wrap_pending = False
        if self.row == self.scroll_top:
            self._scroll_down(1)
        elif self.row > 0:
            self.row -= 1

    def put_char(self, ch: str) -> None:
        if self._wrap_pending:
            self.col = 0
            self.linefeed()
        self.grid[self.row][self.col] = ch
        if self.col >= self.cols - 1:
            self._wrap_pending = True
        else:
            self.col += 1

    def erase_in_display(self, mode: int) -> None:
        self._wrap_pending = False
        if mode == 0:
            for c in range(self.col, self.cols):
                self.grid[self.row][c] = " "
            for r in range(self.row + 1, self.rows):
                self.grid[r] = [" "] * self.cols
        elif mode == 1:
            for r in range(0, self.row):
                self.grid[r] = [" "] * self.cols
            for c in range(0, self.col + 1):
                self.grid[self.row][c] = " "
        elif mode in (2, 3):
            for r in range(self.rows):
                self.grid[r] = [" "] * self.cols

    def erase_in_line(self, mode: int) -> None:
        self._wrap_pending = False
        if mode == 0:
            for c in range(self.col, self.cols):
                self.grid[self.row][c] = " "
        elif mode == 1:
            for c in range(0, self.col + 1):
                self.grid[self.row][c] = " "
        elif mode == 2:
            self.grid[self.row] = [" "] * self.cols

    def render(self) -> str:
        lines = ["".join(r).rstrip() for r in self.grid]
        while lines and not lines[-1]:
            lines.pop()
        return "\n".join(lines)


class _VTStateMachine:
    """Streaming VT100/xterm escape sequence parser."""

    ST_GROUND = 0
    ST_ESC = 1
    ST_CSI = 2
    ST_OSC = 3
    ST_OSC_ESC = 4
    ST_DCS = 5
    ST_DCS_ESC = 6
    ST_CHARSET = 7

    def __init__(self, on_char, on_csi, on_esc) -> None:
        self._on_char = on_char
        self._on_csi = on_csi
        self._on_esc = on_esc
        self._state = self.ST_GROUND
        self._buf: list[str] = []

    def feed(self, text: str) -> None:
        st = self._state
        buf = self._buf
        on_char = self._on_char
        on_csi = self._on_csi
        on_esc = self._on_esc

        for ch in text:
            if st == self.ST_GROUND:
                if ch == "\x1b":
                    st = self.ST_ESC
                    buf.clear()
                else:
                    on_char(ch)
            elif st == self.ST_ESC:
                if ch == "[":
                    st = self.ST_CSI
                    buf.clear()
                elif ch == "]":
                    st = self.ST_OSC
                    buf.clear()
                elif ch in ("P", "_", "^", "X"):
                    st = self.ST_DCS
                    buf.clear()
                elif ch in ("(", ")", "*", "+"):
                    st = self.ST_CHARSET
                else:
                    on_esc(ch)
                    st = self.ST_GROUND
            elif st == self.ST_CHARSET:
                st = self.ST_GROUND
            elif st == self.ST_CSI:
                code = ord(ch)
                if 0x40 <= code <= 0x7E:
                    on_csi("".join(buf), ch)
                    buf.clear()
                    st = self.ST_GROUND
                elif len(buf) < 64:
                    buf.append(ch)
            elif st == self.ST_OSC:
                if ch == "\x07":
                    st = self.ST_GROUND
                    buf.clear()
                elif ch == "\x1b":
                    st = self.ST_OSC_ESC
            elif st == self.ST_OSC_ESC:
                if ch == "\\":
                    st = self.ST_GROUND
                elif ch != "\x1b":
                    st = self.ST_OSC
            elif st == self.ST_DCS:
                if ch == "\x1b":
                    st = self.ST_DCS_ESC
            elif st == self.ST_DCS_ESC:
                if ch == "\\":
                    st = self.ST_GROUND
                elif ch != "\x1b":
                    st = self.ST_DCS

        self._state = st


class TerminalEmulator:
    """Tracks live VT screen state (main + alternate screen) from streaming PTY bytes."""

    def __init__(self, cols: int = 120, rows: int = 36) -> None:
        self.cols = max(1, cols)
        self.rows = max(1, rows)
        self._decoder = codecs.getincrementaldecoder("utf-8")(errors="replace")
        self._main = _ScreenBuffer(self.cols, self.rows)
        self._alt = _ScreenBuffer(self.cols, self.rows)
        self.alternate_screen = False
        self._parser = _VTStateMachine(self._handle_char, self._handle_csi, self._handle_esc)

    @property
    def active_screen(self) -> _ScreenBuffer:
        return self._alt if self.alternate_screen else self._main

    def feed(self, data: bytes) -> None:
        if not data:
            return
        text = self._decoder.decode(data, final=False)
        if text:
            self._parser.feed(text)

    def flush(self) -> None:
        tail = self._decoder.decode(b"", final=True)
        if tail:
            self._parser.feed(tail)

    def resize(self, cols: int, rows: int) -> None:
        self.cols = max(1, cols)
        self.rows = max(1, rows)
        self._main.resize(self.cols, self.rows)
        self._alt.resize(self.cols, self.rows)

    def snapshot(self) -> dict:
        scr = self.active_screen
        return {
            "screen": scr.render(),
            "cursorPos": {"row": scr.row + 1, "col": scr.col + 1},
            "cols": self.cols,
            "rows": self.rows,
            "alternateScreen": self.alternate_screen,
        }

    def _handle_char(self, ch: str) -> None:
        scr = self.active_screen
        if ch == "\r":
            scr.col = 0
            scr._wrap_pending = False
        elif ch in ("\n", "\x0b", "\x0c"):
            scr.linefeed()
        elif ch == "\b":
            scr._wrap_pending = False
            if scr.col > 0:
                scr.col -= 1
        elif ch == "\t":
            scr._wrap_pending = False
            scr.col = min(scr.cols - 1, ((scr.col // 8) + 1) * 8)
        elif ch >= " " and ch != "\x7f":
            scr.put_char(ch)

    def _handle_esc(self, ch: str) -> None:
        scr = self.active_screen
        if ch == "7":
            scr.saved_row, scr.saved_col = scr.row, scr.col
        elif ch == "8":
            scr.row = min(scr.rows - 1, scr.saved_row)
            scr.col = min(scr.cols - 1, scr.saved_col)
            scr._wrap_pending = False
        elif ch == "M":
            scr.reverse_index()
        elif ch == "c":
            self.alternate_screen = False
            self._main.clear()
            self._alt.clear()

    def _handle_csi(self, params_raw: str, cmd: str) -> None:
        scr = self.active_screen
        private = params_raw.startswith("?")
        clean = params_raw[1:] if private else params_raw
        if clean and clean[0] in (">", "<", "="):
            return

        def _ints(default: int = 1) -> list[int]:
            if not clean:
                return [default]
            out: list[int] = []
            for part in clean.split(";"):
                if not part:
                    out.append(default)
                else:
                    try:
                        out.append(int(part))
                    except ValueError:
                        out.append(default)
            return out

        if private:
            if cmd in ("h", "l"):
                enable = cmd == "h"
                for code in _ints(0):
                    if code in (47, 1047, 1049):
                        if enable:
                            if code == 1049:
                                self._main.saved_row, self._main.saved_col = self._main.row, self._main.col
                            self.alternate_screen = True
                            self._alt.clear()
                        else:
                            self.alternate_screen = False
                            if code == 1049:
                                self._main.row = min(self._main.rows - 1, self._main.saved_row)
                                self._main.col = min(self._main.cols - 1, self._main.saved_col)
                                self._main._wrap_pending = False
            return

        if cmd in ("H", "f"):
            vals = _ints(1)
            r = (vals[0] if len(vals) >= 1 else 1) - 1
            c = (vals[1] if len(vals) >= 2 else 1) - 1
            scr.row = max(0, min(scr.rows - 1, r))
            scr.col = max(0, min(scr.cols - 1, c))
            scr._wrap_pending = False
        elif cmd == "A":
            scr.row = max(0, scr.row - max(1, _ints(1)[0]))
            scr._wrap_pending = False
        elif cmd == "B":
            scr.row = min(scr.rows - 1, scr.row + max(1, _ints(1)[0]))
            scr._wrap_pending = False
        elif cmd == "C":
            scr.col = min(scr.cols - 1, scr.col + max(1, _ints(1)[0]))
            scr._wrap_pending = False
        elif cmd == "D":
            scr.col = max(0, scr.col - max(1, _ints(1)[0]))
            scr._wrap_pending = False
        elif cmd == "E":
            scr.row = min(scr.rows - 1, scr.row + max(1, _ints(1)[0]))
            scr.col = 0
            scr._wrap_pending = False
        elif cmd == "F":
            scr.row = max(0, scr.row - max(1, _ints(1)[0]))
            scr.col = 0
            scr._wrap_pending = False
        elif cmd == "G":
            scr.col = max(0, min(scr.cols - 1, _ints(1)[0] - 1))
            scr._wrap_pending = False
        elif cmd == "d":
            scr.row = max(0, min(scr.rows - 1, _ints(1)[0] - 1))
            scr._wrap_pending = False
        elif cmd == "J":
            scr.erase_in_display(_ints(0)[0])
        elif cmd == "K":
            scr.erase_in_line(_ints(0)[0])
        elif cmd == "X":
            n = max(1, _ints(1)[0])
            for c in range(scr.col, min(scr.cols, scr.col + n)):
                scr.grid[scr.row][c] = " "
        elif cmd == "L":
            n = max(1, _ints(1)[0])
            if scr.scroll_top <= scr.row <= scr.scroll_bottom:
                for _ in range(min(n, scr.scroll_bottom - scr.row + 1)):
                    del scr.grid[scr.scroll_bottom]
                    scr.grid.insert(scr.row, [" "] * scr.cols)
        elif cmd == "M":
            n = max(1, _ints(1)[0])
            if scr.scroll_top <= scr.row <= scr.scroll_bottom:
                for _ in range(min(n, scr.scroll_bottom - scr.row + 1)):
                    del scr.grid[scr.row]
                    scr.grid.insert(scr.scroll_bottom, [" "] * scr.cols)
        elif cmd == "r":
            vals = _ints(0)
            top = (vals[0] - 1) if len(vals) >= 1 and vals[0] > 0 else 0
            bot = (vals[1] - 1) if len(vals) >= 2 and vals[1] > 0 else (scr.rows - 1)
            if 0 <= top < bot < scr.rows:
                scr.scroll_top = top
                scr.scroll_bottom = bot
            else:
                scr.scroll_top = 0
                scr.scroll_bottom = scr.rows - 1
            scr.row = 0
            scr.col = 0
            scr._wrap_pending = False
        elif cmd == "s":
            scr.saved_row, scr.saved_col = scr.row, scr.col
        elif cmd == "u":
            scr.row = min(scr.rows - 1, scr.saved_row)
            scr.col = min(scr.cols - 1, scr.saved_col)
            scr._wrap_pending = False


def render_clean_text(raw: bytes) -> str:
    """Convert raw PTY output bytes into clean readable text for normal CLI output.

    Strips ANSI/VT escape sequences, normalizes CRLF to LF, folds bare CR progress
    overwrites within the current line, and handles backspace characters.
    """
    if not raw:
        return ""
    decoded = raw.decode("utf-8", errors="replace")
    lines: list[str] = []
    cur: list[str] = []
    pos = 0

    def _on_char(ch: str) -> None:
        nonlocal pos
        if ch == "\r":
            pos = 0
        elif ch == "\n":
            lines.append("".join(cur))
            cur.clear()
            pos = 0
        elif ch == "\b":
            if pos > 0:
                pos -= 1
        elif ch == "\t":
            if pos < len(cur):
                cur[pos] = "\t"
            else:
                cur.append("\t")
            pos += 1
        elif ch >= " " and ch != "\x7f":
            if pos < len(cur):
                cur[pos] = ch
            else:
                cur.append(ch)
            pos += 1

    def _on_csi(_params: str, _cmd: str) -> None:
        return

    def _on_esc(_ch: str) -> None:
        return

    parser = _VTStateMachine(_on_char, _on_csi, _on_esc)
    parser.feed(decoded)
    if cur:
        lines.append("".join(cur))
    elif decoded.endswith("\n"):
        lines.append("")
    return "\n".join(lines)


def collapse_repeated_lines(text: str, *, min_repeats: int = 3) -> str:
    """Collapse runs of identical consecutive non-empty lines into a single line plus a repeat marker."""
    if not text or min_repeats < 2:
        return text
    has_trailing_nl = text.endswith("\n")
    lines = text.splitlines()
    if len(lines) < min_repeats:
        return text

    out: list[str] = []
    i = 0
    n = len(lines)
    while i < n:
        line = lines[i]
        j = i + 1
        if line:
            while j < n and lines[j] == line:
                j += 1
        run_len = j - i
        if line and run_len >= min_repeats:
            out.append(line)
            out.append(f"[... repeated {run_len - 1} more times ...]")
        else:
            out.extend(lines[i:j])
        i = j

    result = "\n".join(out)
    if has_trailing_nl:
        result += "\n"
    return result


def truncate_head_tail(
    text: str,
    max_chars: int,
    *,
    head_ratio: float = 0.20,
    log_file: str | None = None,
) -> tuple[str, bool]:
    """Truncate text keeping head_ratio at the start and (1 - head_ratio) at the end, snapped to line boundaries.

    Returns (truncated_text, was_truncated). Always guarantees len(truncated_text) <= max_chars.
    """
    if max_chars <= 0:
        return ("", bool(text))
    if len(text) <= max_chars:
        return (text, False)

    def _make_marker(omitted_chars: int, omitted_lines: int) -> str:
        if log_file:
            return (
                f"\n[... truncated {omitted_chars} chars ({omitted_lines} lines); "
                f"full output in {log_file} — read it instead of re-running ...]\n"
            )
        return f"\n[... truncated {omitted_chars} chars ({omitted_lines} lines) ...]\n"

    est_marker = _make_marker(len(text), text.count("\n") + 1)
    budget = max_chars - len(est_marker)
    if budget < 40:
        short_marker = "\n[... truncated ...]\n"
        if max_chars <= len(short_marker) + 16:
            return (text[-max_chars:], True)
        tail_len = max_chars - len(short_marker)
        return (short_marker + text[-tail_len:], True)

    head_budget = max(0, int(budget * head_ratio))
    tail_budget = max(0, budget - head_budget)

    # Snap head end backward to a newline boundary within the last 25% of head_budget.
    head_end = head_budget
    if head_end > 0:
        nl = text.rfind("\n", int(head_end * 0.75), head_end)
        if nl > 0:
            head_end = nl

    # Snap tail start forward to a newline boundary within the first 25% of tail_budget.
    tail_start = len(text) - tail_budget
    if tail_budget > 0 and tail_start < len(text):
        nl = text.find("\n", tail_start, min(len(text), tail_start + int(tail_budget * 0.25) + 1))
        if nl != -1 and nl + 1 < len(text):
            tail_start = nl + 1

    if tail_start <= head_end:
        return (text[:max_chars], True)

    omitted_slice = text[head_end:tail_start]
    omitted_chars = len(omitted_slice)
    omitted_lines = omitted_slice.count("\n") + (1 if omitted_slice and not omitted_slice.endswith("\n") else 0)
    marker = _make_marker(omitted_chars, omitted_lines)

    head = text[:head_end]
    tail = text[tail_start:]
    combined = f"{head}{marker}{tail}"
    if len(combined) > max_chars:
        overflow = len(combined) - max_chars
        if len(head) >= overflow:
            head = head[:-overflow]
        else:
            rem = overflow - len(head)
            head = ""
            tail = tail[rem:]
        combined = f"{head}{marker}{tail}"
    return (combined[:max_chars], True)


def find_safe_utf8_end(buf: bytes, max_bytes: int) -> int:
    """Return an end index <= max_bytes that does not split a UTF-8 sequence or CSI/OSC tail."""
    if len(buf) <= max_bytes:
        return len(buf)
    end = max_bytes
    # Back up over UTF-8 continuation bytes (10xxxxxx) and incomplete lead byte.
    while end > 0 and (buf[end - 1] & 0xC0) == 0x80:
        end -= 1
    if end > 0 and (buf[end - 1] & 0x80) != 0:
        lead = buf[end - 1]
        expected = 2 if (lead & 0xE0) == 0xC0 else (3 if (lead & 0xF0) == 0xE0 else 4)
        if end - 1 + expected > max_bytes:
            end -= 1
    # Avoid slicing mid-escape sequence near the tail (look back up to 32 bytes for ESC).
    esc_pos = buf.rfind(b"\x1b", max(0, end - 32), end)
    if esc_pos != -1:
        tail = buf[esc_pos:end]
        if len(tail) == 1 or (tail.startswith(b"\x1b[") and not any(0x40 <= b <= 0x7E for b in tail[2:])):
            if esc_pos > 0:
                end = esc_pos
    return max(1, end) if max_bytes > 0 and len(buf) > 0 else end


def find_safe_stream_end(buf: bytes) -> int:
    """Return the largest prefix length of a live PTY byte slice that does not end
    mid-UTF-8 character or mid-ANSI/VT escape sequence (CSI, OSC, DCS/APC/PM/SOS, charset).
    """
    end = len(buf)
    if end == 0:
        return 0

    # 1. Back up over a trailing incomplete UTF-8 sequence (at most 3 trailing bytes).
    scan = end
    cont_count = 0
    while scan > 0 and cont_count < 3 and (buf[scan - 1] & 0xC0) == 0x80:
        scan -= 1
        cont_count += 1
    if scan > 0:
        lead = buf[scan - 1]
        expected = 0
        if 0xC2 <= lead <= 0xDF:
            expected = 2
        elif 0xE0 <= lead <= 0xEF:
            expected = 3
        elif 0xF0 <= lead <= 0xF4:
            expected = 4
        if expected and (scan - 1 + expected) > end:
            end = scan - 1

    # 2. Back up over a trailing incomplete ANSI/VT escape sequence (at most 2 passes
    # so an OSC/DCS ending in the first byte of ST `\x1b\\` backs up to the OSC/DCS start).
    for _ in range(2):
        if end == 0:
            break
        esc_pos = buf.rfind(b"\x1b", max(0, end - 256), end)
        if esc_pos == -1:
            break
        tail = buf[esc_pos:end]
        if len(tail) == 1:
            end = esc_pos
            continue
        second = tail[1]
        if second == ord("["):  # CSI: ESC [ ... final_byte(0x40..0x7E)
            if len(tail) < 64 and not any(0x40 <= b <= 0x7E for b in tail[2:]):
                end = esc_pos
                continue
        elif second == ord("]"):  # OSC: ESC ] ... (BEL or ESC \)
            if len(tail) < 256 and b"\x07" not in tail[2:] and b"\x1b\\" not in tail[2:]:
                end = esc_pos
                continue
        elif second in (ord("("), ord(")"), ord("*"), ord("+")):  # 3-byte charset designation
            if len(tail) == 2:
                end = esc_pos
                continue
        elif second in (ord("P"), ord("_"), ord("^"), ord("X")):  # DCS/APC/PM/SOS: ... ESC \
            if len(tail) < 256 and b"\x1b\\" not in tail[2:]:
                end = esc_pos
                continue
        break

    return end
