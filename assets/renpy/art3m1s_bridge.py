"""Run a Ren'Py game under the SDK Python: bridge.py SDK_PATH GAME_DIR."""

import ctypes
import functools
import importlib.util
import io
import json
import math
import os
import pathlib
import re
import struct
import sys
import threading
import time
from collections import deque


HEADER = struct.Struct('<4sII')
INPUT_COMMANDS = ('move', 'button', 'cancel-touch', 'wheel', 'key', 'text')
OUTSIDE_STAGE = (-1.0, -1.0)
TEXT_TOKENS = re.compile(r'\{\{|\[\[|\{[^{}]*\}|\[[^\[\]]*\]|[\[{]')
TEXT_TAGS = re.compile(r'\{\{|\{[^{}]*\}')
CJK_TEXT = re.compile(r'[\u3000-\u303f\u3400-\u4dbf\u4e00-\u9fff\uf900-\ufaff\uff01-\uff60]+')
CJK_FONT_ASSET = '__art3m1s_host_cjk.ttc'


def interpolation_parser(substitutions):
    return getattr(substitutions, 'parse', None) or substitutions.formatter.parse


def same_interpolations(substitutions, source, translation):
    parse = interpolation_parser(substitutions)

    try:
        source_fields = [field[1:] for field in parse(source) if field[1] is not None]
        translated_fields = [field[1:] for field in parse(translation) if field[1] is not None]
    except Exception:
        # Ren'Py raises a plain Exception for an unclosed interpolation.
        return False
    return source_fields == translated_fields


def install_cjk_font(renpy):
    if sys.platform != 'darwin':
        return None
    path = pathlib.Path('/System/Library/Fonts/STHeiti Light.ttc')
    try:
        with path.open('rb') as font:
            if font.read(4) != b'ttcf':
                return None
    except OSError:
        return None

    load = renpy.loader.load

    def load_with_cjk_font(name, *args, **kwargs):
        if name == CJK_FONT_ASSET:
            return path.open('rb')
        return load(name, *args, **kwargs)

    renpy.loader.load = load_with_cjk_font
    return CJK_FONT_ASSET


def font_for_cjk_literals(parse, text, font):
    # Mask interpolation fields at their original offsets, including quoted keys.
    masked = []
    offset = 0
    try:
        for literal, expression, conversion, spec in parse(text):
            raw_literal = literal.replace('[', '[[')
            if not text.startswith(raw_literal, offset):
                return text
            masked.append(raw_literal)
            offset += len(raw_literal)
            if expression is not None:
                length = len(expression) + 2
                for part in (conversion, spec):
                    if part is not None:
                        length += len(part) + 1
                end = offset + length
                if not text.startswith('[' + expression, offset) or text[end - 1:end] != ']':
                    return text
                masked.append(' ' * length)
                offset = end
    except Exception:
        return text
    if offset != len(text):
        return text

    literal_text = TEXT_TAGS.sub(lambda match: ' ' * len(match[0]), ''.join(masked))
    if '{' in literal_text:
        return text

    result = []
    offset = 0
    for match in CJK_TEXT.finditer(literal_text):
        start, end = match.span()
        result.append(text[offset:start])
        result.append(f'{{font={font}}}{text[start:end]}{{/font}}')
        offset = end
    result.append(text[offset:])
    return ''.join(result)


def hide_window_function(pygame):
    # The SDK can link SDL into its Python library or ship it separately.
    executable_dir = pathlib.Path(sys.executable).parent
    sdk_root = pathlib.Path(sys.path[0])
    candidates = [None, getattr(pygame.display, '__file__', None)]
    for directory in (executable_dir, sdk_root / 'lib'):
        for pattern in ('*renpython*', '*SDL3*', '*SDL2*'):
            candidates.extend(str(path) for path in directory.glob(pattern) if path.is_file())
    for name in dict.fromkeys(candidates):
        try:
            hide = ctypes.CDLL(name).SDL_HideWindow
        except (AttributeError, OSError):
            continue
        hide.argtypes = [ctypes.c_void_p]
        hide.restype = ctypes.c_bool if pygame.get_sdl_version()[0] >= 3 else None
        return hide
    raise RuntimeError('The Ren’Py SDK does not expose SDL_HideWindow.')


def rgba_pixels(surface, pygame):
    width, height = surface.get_size()
    if not (0 < width <= 4096 and 0 < height <= 4096):
        raise RuntimeError(f'Ren’Py frame dimensions are unsupported: {width}x{height}.')
    if hasattr(pygame.image, 'tostring'):
        return width, height, pygame.image.tostring(surface, 'RGBA')

    # GL2 screenshots use the RGBA sample masks and may have a border in the pitch.
    if sys.byteorder == 'little':
        rgba_masks = (0xFF, 0xFF00, 0xFF0000, 0xFF000000)
    else:
        rgba_masks = (0xFF000000, 0xFF0000, 0xFF00, 0xFF)
    if surface.get_masks() != rgba_masks:
        raise RuntimeError('The Ren’Py renderer did not return an RGBA screenshot.')
    stride = surface.get_pitch()
    line = width * 4
    if stride < line:
        raise RuntimeError('The Ren’Py renderer returned an invalid screenshot pitch.')
    if pygame.get_sdl_version()[0] == 2:
        # Ren’Py's SDL2 Surface exposes the pixel address instead of a buffer.
        address = surface._pixels_address
        if not address:
            raise RuntimeError('The Ren’Py renderer returned an empty screenshot.')
        pixels = memoryview(ctypes.string_at(address, stride * height))
    else:
        pixels = memoryview(surface.get_buffer()).cast('B')
    if stride == line:
        return width, height, pixels.tobytes()
    return width, height, b''.join(pixels[y * stride:y * stride + line] for y in range(height))


class GameClock:
    """Subtract host pauses from the clocks used by the display core."""

    def __init__(self, source):
        self.source = source
        self.pause_started = None
        self.pause_duration = 0.0

    def __getattr__(self, name):
        return getattr(self.source, name)

    def set_suspended(self, suspended):
        if suspended:
            self.pause_started = (self.source.perf_counter(), self.source.time())
        else:
            self.pause_duration += self.source.perf_counter() - self.pause_started[0]
            self.pause_started = None

    def perf_counter(self):
        now = self.pause_started[0] if self.pause_started else self.source.perf_counter()
        return now - self.pause_duration

    def time(self):
        now = self.pause_started[1] if self.pause_started else self.source.time()
        return now - self.pause_duration


class Bridge:
    def __init__(self, renpy, pygame, output, translate=False):
        self.renpy = renpy
        self.pygame = pygame
        self.output = output
        self.position = (0.0, 0.0)
        self.pointer_bounds = (0, 0, 0, 0)
        self.buttons = set()
        self.scancodes = set()
        self.frame_requested = False
        self.draw_revision = 0
        self.last_capture_revision = -1
        self.suspended = False
        self.pending_mouse_leave = None
        self.events = deque()
        self.commands = deque()
        self.discard_pending_input = False
        self.commands_ready = threading.Condition()
        self.wake_event = None
        self.ready = threading.Event()
        self.translate = translate
        self.cjk_font = None
        self.translation_condition = threading.Condition()
        self.translation_id = 0
        self.translation_pending = set()
        self.translation_replies = {}
        self.translation_interrupted = False

    def install(self):
        renpy = self.renpy
        pygame = self.pygame
        hide = hide_window_function(pygame)
        original_set_mode = pygame.display.set_mode
        original_mouse_pos = pygame.mouse.get_pos
        core = renpy.display.core
        self.clock = GameClock(core.time)
        core.time = self.clock
        interface_type = core.Interface
        original_draw = interface_type.draw_screen
        original_wait = interface_type.event_wait
        original_poll = interface_type.event_poll
        reset_event = getattr(pygame, 'RENDERDEVICERESET', None)
        paused_events = (core.PERIODIC, core.REDRAW) + tuple(
            value for name in (
                'KEYDOWN', 'KEYUP', 'TEXTINPUT', 'TEXTEDITING', 'KEYMAPCHANGED',
                'MOUSEMOTION', 'MOUSEBUTTONDOWN', 'MOUSEBUTTONUP', 'MOUSEWHEEL',
                'JOYAXISMOTION', 'JOYBALLMOTION', 'JOYHATMOTION', 'JOYBUTTONDOWN', 'JOYBUTTONUP',
                'CONTROLLERAXISMOTION', 'CONTROLLERBUTTONDOWN', 'CONTROLLERBUTTONUP',
                'FINGERMOTION', 'FINGERDOWN', 'FINGERUP', 'MULTIGESTURE',
                'RENDERDEVICERESET',
            ) if (value := getattr(pygame, name, None)) is not None
        )
        non_focusable = 0
        if sys.platform == 'darwin':
            # pygame exposes the flag as signed, but set_mode expects uint32.
            non_focusable = getattr(pygame, 'WINDOW_NOT_FOCUSABLE', 0) & 0xffffffff

        def set_mode(resolution=(0, 0), flags=0, *args, **kwargs):
            # SDL can show the window before set_mode returns and we can hide it.
            flags = (flags & ~pygame.WINDOW_FULLSCREEN_DESKTOP) | non_focusable
            result = original_set_mode(resolution, flags, *args, **kwargs)
            window = pygame.display.get_window()
            if window is not None and not window.get_window_flags() & pygame.WINDOW_HIDDEN:
                if hide(window.get_sdl_window_pointer()) is False:
                    raise RuntimeError('Ren’Py could not hide its SDL window.')
            return result

        def mouse_pos():
            return self.pixel_position() if self.ready.is_set() else original_mouse_pos()

        def draw(interface, *args, **kwargs):
            result = original_draw(interface, *args, **kwargs)
            self.draw_revision += 1
            draw = renpy.display.draw
            width, height = renpy.config.screen_width, renpy.config.screen_height
            if hasattr(draw, 'untranslate_point'):
                origin = draw.untranslate_point(0, 0)
                end = draw.untranslate_point(width - 1, height - 1)
                self.pointer_bounds = (*origin, *end)
            else:
                width, height = pygame.display.get_window().get_size()
                self.pointer_bounds = (0, 0, width - 1, height - 1)
            if not self.ready.is_set():
                self.wake_event = pygame.event.register('Art3m1sInput')
                self.ready.set()
            self.capture(interface)
            return result

        def read_engine_event(interface, read):
            while True:
                if not self.suspended:
                    self.capture(interface)
                with self.commands_ready:
                    if self.discard_pending_input:
                        self.events.clear()
                        self.discard_pending_input = False
                    if not self.suspended and self.pending_mouse_leave is not None:
                        self.events.appendleft(self.pending_mouse_leave)
                        self.pending_mouse_leave = None
                    if not self.suspended and self.events:
                        event = self.events.popleft()
                        # Track input Ren'Py has seen so pausing can cancel it.
                        if event.type == pygame.KEYDOWN:
                            self.scancodes.add(event.scancode)
                        elif event.type == pygame.KEYUP:
                            self.scancodes.discard(event.scancode)
                        elif (event.type in (pygame.MOUSEBUTTONDOWN, pygame.MOUSEBUTTONUP)
                              and event.button in (1, 2, 3)):
                            if event.type == pygame.MOUSEBUTTONDOWN:
                                self.buttons.add(event.button)
                            else:
                                self.buttons.discard(event.button)
                        interface.last_event = event
                        return event
                    if self.suspended and not self.commands:
                        self.commands_ready.wait(timeout=0.1)
                if self.suspended:
                    # Leave game events queued for the resumed event loop.
                    kinds = paused_events
                    if self.wake_event is not None:
                        kinds = (*kinds, self.wake_event)
                    events = pygame.event.get(kinds)
                    # Ren’Py may have moved one event out of SDL's queue already.
                    pushed = getattr(interface, 'pushed_event', None)
                    if pushed is not None and pushed.type in kinds:
                        interface.pushed_event = None
                        events.append(pushed)
                    if any(event.type == reset_event for event in events):
                        interface.gl_context_objects_lost = True
                        interface.display_reset = True
                # A stop queued while SDL drains can still discard a pending resume.
                with self.commands_ready:
                    command = self.commands.popleft() if self.commands else None
                if command is not None:
                    try:
                        self.handle(interface, command)
                    except (TypeError, ValueError, OverflowError):
                        pass
                    continue

                if not self.suspended:
                    event = read(interface)
                    with self.commands_ready:
                        if event.type == self.wake_event:
                            continue
                        if not self.discard_pending_input:
                            return event
                        if event.type != pygame.NOEVENT:
                            # Suspend arrived during SDL polling. Keep the event at
                            # the head of the queue for the paused loop to handle.
                            interface.pushed_event = event

        def wait(interface):
            return read_engine_event(interface, original_wait)

        def poll(interface):
            return read_engine_event(interface, original_poll)

        pygame.display.set_mode = set_mode
        pygame.display.get_active = lambda: self.ready.is_set()
        pygame.mouse.get_pos = mouse_pos
        renpy.display.can_fullscreen = False
        interface_type.draw_screen = draw
        interface_type.event_wait = wait
        interface_type.event_poll = poll
        for event in (
            'WINDOWHIDDEN', 'WINDOWMINIMIZED', 'WINDOWFOCUSLOST',
            'WINDOWMOUSEENTER', 'WINDOWMOUSELEAVE',
        ):
            value = getattr(pygame, event, None)
            if value is not None:
                pygame.event.set_blocked(value)

        self.install_translation()

        threading.Thread(target=self.read_input, daemon=True, name='art3m1s-input').start()

    def install_translation(self):
        renpy = self.renpy
        self.cjk_font = install_cjk_font(renpy)
        character = renpy.character.ADVCharacter
        original_prefix_suffix = character.prefix_suffix
        original_menu = renpy.exports.display_menu

        def prefix_suffix(speaker, thing, prefix, text, suffix):
            # Translate before interpolation and parsing the dialogue's control tags.
            if self.translate and thing == 'what' and not getattr(renpy.warp, 'warping', False):
                text = self.translate_texts([text])[0]
            return original_prefix_suffix(speaker, thing, prefix, text, suffix)

        @functools.wraps(original_menu)
        def display_menu(items, *args, **kwargs):
            if not self.translate or kwargs.get('predict_only'):
                return original_menu(items, *args, **kwargs)
            items = list(items)
            labels = self.translate_texts(label for label, _ in items)
            translated = [(label, item[1]) for label, item in zip(labels, items)]
            return original_menu(translated, *args, **kwargs)

        character.prefix_suffix = prefix_suffix
        setattr(sys.modules[original_menu.__module__], original_menu.__name__, display_menu)
        renpy.exports.display_menu = display_menu
        renpy.display_menu = display_menu
        if renpy.store.menu is original_menu:
            renpy.store.menu = display_menu
        if renpy.defaultstore.menu is original_menu:
            renpy.defaultstore.menu = display_menu

    def translate_texts(self, texts):
        originals = list(texts)
        ids = {}
        requests = []
        with self.translation_condition:
            if not self.translate or self.translation_interrupted:
                return originals
            for text in dict.fromkeys(text for text in originals if isinstance(text, str)):
                if not TEXT_TOKENS.sub('', text).strip():
                    continue
                payload = text.encode('utf-8', errors='replace')
                if len(payload) > 65536:
                    continue
                self.translation_id = self.translation_id % 0xffffffff + 1
                ident = self.translation_id
                ids[text] = ident
                self.translation_pending.add(ident)
                requests.append((ident, payload))

        try:
            for ident, payload in requests:
                self.output.write(HEADER.pack(b'RNT1', ident, len(payload)))
                self.output.write(payload)
            self.output.flush()
        except BrokenPipeError:
            self.renpy.exports.quit()

        # The bridge can wait for the Host without holding up pause or quit.
        deadline = time.monotonic() + 4.0
        with self.translation_condition:
            while self.translation_pending.difference(self.translation_replies):
                remaining = deadline - time.monotonic()
                if self.translation_interrupted or remaining <= 0:
                    break
                self.translation_condition.wait(remaining)
            replies = self.translation_replies
            self.translation_replies = {}
            self.translation_pending.clear()

        def replace(text):
            if not isinstance(text, str):
                return text
            result = replies.get(ids.get(text))
            # Keep interpolation and text commands valid when replacing a line.
            if not result or TEXT_TOKENS.findall(result) != TEXT_TOKENS.findall(text):
                return text
            if '[' in text and not same_interpolations(self.renpy.substitutions, text, result):
                return text
            if self.cjk_font and result != text and CJK_TEXT.search(result):
                parse = interpolation_parser(self.renpy.substitutions)
                return font_for_cjk_literals(parse, result, self.cjk_font)
            return result

        return [replace(text) for text in originals]

    def capture(self, interface):
        if getattr(interface, 'display_reset', False):
            # The previous draw belongs to the renderer that is being replaced.
            self.last_capture_revision = self.draw_revision
            return
        if (not self.frame_requested or interface.surftree is None
                or self.last_capture_revision == self.draw_revision):
            return
        self.last_capture_revision = self.draw_revision
        self.frame_requested = False
        surface = self.renpy.display.draw.screenshot(interface.surftree)
        width, height, pixels = rgba_pixels(surface, self.pygame)
        try:
            self.output.write(HEADER.pack(b'RNP1', width, height))
            self.output.write(pixels)
            self.output.flush()
        except BrokenPipeError:
            self.renpy.exports.quit()

    def read_input(self):
        # Use unbuffered input so a pending read cannot hold Python's stdin lock at exit.
        with io.FileIO(sys.stdin.fileno(), 'rb', closefd=False) as stream:
            for line in stream:
                try:
                    command = json.loads(line)
                    if not isinstance(command, dict):
                        continue
                    kind = command.get('type')
                    if kind == 'translation-mode':
                        enabled = command.get('enabled')
                        if isinstance(enabled, bool):
                            with self.translation_condition:
                                self.translate = enabled
                                # A menu may have collected replies from the previous service.
                                self.translation_pending.clear()
                                self.translation_replies.clear()
                                self.translation_condition.notify()
                        continue
                    if kind == 'translation':
                        ident = command.get('id')
                        text = command.get('text')
                        with self.translation_condition:
                            if (not self.translation_interrupted
                                    and isinstance(ident, int) and ident in self.translation_pending):
                                self.translation_replies[ident] = text if isinstance(text, str) else None
                                self.translation_condition.notify()
                        continue
                    self.queue_command(command)
                    if kind == 'quit':
                        return
                except (ValueError, TypeError, OverflowError):
                    continue
        self.queue_command({'type': 'quit'})

    def queue_command(self, command):
        kind = command.get('type')
        stops_playback = kind == 'quit' or (kind == 'suspend' and command.get('suspended') is True)
        with self.commands_ready:
            if stops_playback:
                # A resume still in the queue has been superseded by this stop.
                self.commands = deque(
                    pending for pending in self.commands
                    if pending.get('type') not in INPUT_COMMANDS
                    and not (pending.get('type') == 'suspend' and pending.get('suspended') is False)
                )
                self.discard_pending_input = True
            wake = not self.commands
            self.commands.append(command)
            if kind == 'quit' or kind == 'suspend':
                with self.translation_condition:
                    self.translation_interrupted = stops_playback
                    self.translation_condition.notify()
            self.commands_ready.notify()
        if wake and self.ready.is_set():
            self.pygame.event.post(self.pygame.event.Event(self.wake_event))

    def queue_event(self, event_type, **fields):
        self.events.append(self.pygame.event.Event(event_type, **fields))

    def set_suspended(self, interface, suspended):
        if suspended == self.suspended:
            return
        renpy = self.renpy
        pygame = self.pygame
        core = renpy.display.core
        audio = renpy.audio.audio
        self.suspended = suspended
        self.clock.set_suspended(suspended)
        if suspended:
            # Video pause accounting uses the last native clock sample.
            with audio.lock:
                audio.advance_time()
                audio.pause_all()
            timers = (core.PERIODIC, core.REDRAW, core.TIMEEVENT)
            for event in timers:
                pygame.time.set_timer(event, 0)
            # Leave queued timeouts in order. Ren’Py coalesces them when it resumes dispatch.
            pygame.event.get((core.PERIODIC, core.REDRAW))
            self.release_inputs(interface)
        else:
            pygame.time.set_timer(core.PERIODIC, core.PERIODIC_INTERVAL)
            if interface.timeout_time is not None:
                remaining = min(interface.timeout_time - core.get_time(), 3600)
                pygame.time.set_timer(core.TIMEEVENT, max(1, int(remaining * 1000 + 1)))
            with audio.lock:
                audio.advance_time()
                audio.unpause_all()
                # The SDK also resumes the decoders of script-paused channels.
                for channel in audio.all_channels:
                    if channel.paused:
                        channel.pause()
            # A queued frame request must wait for the redraw below.
            self.last_capture_revision = self.draw_revision
            interface.force_redraw = True
            self.queue_event(core.REDRAW)

    def release_inputs(self, interface):
        renpy = self.renpy
        pygame = self.pygame
        # Cancel held input without sending mouse-up actions to a game screen.
        if self.buttons:
            focus = renpy.display.focus
            if self.position == OUTSIDE_STAGE and focus.get_grab() is not None:
                # A leave preserves the displayable's focus while it has a grab.
                leave = getattr(pygame, 'WINDOWMOUSELEAVE', None)
                if leave is not None:
                    self.pending_mouse_leave = pygame.event.Event(leave)
            focus.set_grab(None)
            self.buttons.clear()
        for scancode in tuple(self.scancodes):
            self.scancodes.remove(scancode)
            event = self.key_event(scancode, False)
            renpy.display.behavior.skipping(event)
        pygame.key.set_mods(pygame.key.get_mods() & (pygame.KMOD_NUM | pygame.KMOD_CAPS))
        interface.mod = 0

    def pixel_position(self, position=None):
        if position is None:
            position = self.position
        left, top, right, bottom = self.pointer_bounds
        x, y = position
        return round(left + x * (right - left)), round(top + y * (bottom - top))

    def move(self, command):
        old_pos = self.pixel_position()
        position = tuple(float(command.get(axis, 0)) for axis in ('x', 'y'))
        if not all(math.isfinite(value) for value in position):
            raise ValueError('Non-finite pointer position')
        self.position = (position if position == OUTSIDE_STAGE else
                         tuple(max(0, min(1, value)) for value in position))
        new_pos = self.pixel_position()
        return new_pos, tuple(new - old for new, old in zip(new_pos, old_pos))

    def handle(self, interface, command):
        pygame = self.pygame
        kind = command.get('type')
        if kind == 'quit':
            self.renpy.exports.quit()
        elif kind == 'suspend':
            suspended = command.get('suspended')
            if isinstance(suspended, bool):
                self.set_suspended(interface, suspended)
                try:
                    self.output.write(HEADER.pack(b'RNS1' if suspended else b'RNR1', 0, 0))
                    self.output.flush()
                except BrokenPipeError:
                    self.renpy.exports.quit()
        elif kind == 'frame':
            self.frame_requested = True
        elif self.suspended:
            return
        elif kind == 'cancel-touch':
            if 1 in self.buttons:
                self.buttons.remove(1)
                self.renpy.display.focus.set_grab(None)
        elif kind == 'move':
            pos, rel = self.move(command)
            inside = self.position != OUTSIDE_STAGE
            event = getattr(pygame, 'WINDOWMOUSEENTER' if inside else 'WINDOWMOUSELEAVE', None)
            if event is not None:
                if inside != getattr(interface, 'mouse_focused', True):
                    self.queue_event(event)
                if not inside and not self.buttons:
                    return
            buttons = tuple(index in self.buttons for index in (1, 2, 3))
            self.queue_event(pygame.MOUSEMOTION, pos=pos, rel=rel, buttons=buttons, touch=False, which=0)
        elif kind == 'button':
            button = int(command.get('button', 1))
            if button not in (1, 2, 3):
                return
            pos, _ = self.move(command)
            down = bool(command.get('down'))
            if not down and button not in self.buttons:
                return
            self.click(button, pos, down)
        elif kind == 'wheel':
            x, y = (int(command.get(axis, 0)) for axis in ('x', 'y'))
            if pygame.event.get_mousewheel_buttons():
                button = 4 if y > 0 else 5
                pos = self.pixel_position()
                for _ in range(min(abs(y), 32)):
                    self.click(button, pos, True)
                    self.click(button, pos, False)
            elif x or y:
                self.queue_event(pygame.MOUSEWHEEL, x=x, y=y, pos=self.pixel_position(),
                          touch=False, which=0, flipped=False)
        elif kind == 'key':
            scancode = int(command.get('scancode', 0))
            down = bool(command.get('down'))
            if 0 < scancode < 512 and (down or scancode in self.scancodes):
                self.events.append(self.key_event(scancode, down))
        elif kind == 'text':
            text = command.get('text')
            if isinstance(text, str) and text:
                self.queue_event(pygame.TEXTINPUT, text=text)

    def click(self, button, pos, down):
        pygame = self.pygame
        self.queue_event(pygame.MOUSEBUTTONDOWN if down else pygame.MOUSEBUTTONUP,
                  button=button, pos=pos, touch=False, which=0, clicks=1)

    def key_event(self, scancode, down):
        pygame = self.pygame
        repeat = down and scancode in self.scancodes
        # USB keyboard scancodes 224 through 231 are the left/right modifiers.
        modifier_bits = (pygame.KMOD_LCTRL, pygame.KMOD_LSHIFT, pygame.KMOD_LALT,
                         pygame.KMOD_LGUI, pygame.KMOD_RCTRL, pygame.KMOD_RSHIFT,
                         pygame.KMOD_RALT, pygame.KMOD_RGUI)
        modifiers = sum(bit for n, bit in enumerate(modifier_bits, 224)
                        if n != scancode and n in self.scancodes)
        if down and 224 <= scancode <= 231:
            modifiers |= modifier_bits[scancode - 224]
        if 4 <= scancode <= 29:
            keycode = ord('a') + scancode - 4
        elif 30 <= scancode <= 56:
            keycode = ord('1234567890\r\x1b\b\t -=[]\\#;\'`,./'[scancode - 30])
        elif scancode == 76:
            keycode = 127
        else:
            keycode = scancode | (1 << 30)
        return pygame.event.Event(pygame.KEYDOWN if down else pygame.KEYUP, key=keycode,
                                  scancode=scancode, mod=modifiers, unicode='', repeat=repeat)


def main():
    if len(sys.argv) not in (3, 4) or (len(sys.argv) == 4 and sys.argv[3] != '--translate'):
        raise SystemExit('usage: art3m1s_bridge.py SDK_PATH GAME_DIR [--translate]')
    translate = len(sys.argv) == 4
    sdk_path, game = (pathlib.Path(value).resolve() for value in sys.argv[1:3])
    launcher = sdk_path / 'renpy.py' if sdk_path.is_dir() else sdk_path
    sdk = launcher.parent
    # Preserve a separate binary stream before Ren'Py or its native libraries log.
    output = os.fdopen(os.dup(sys.stdout.fileno()), 'wb')
    os.dup2(sys.stderr.fileno(), sys.stdout.fileno())
    sys.stdout = sys.stderr
    # Suppress the presplash without changing game animations or video.
    suppress_presplash = 'RENPY_LESS_UPDATES' not in os.environ
    os.environ.setdefault('RENPY_LESS_UPDATES', '1')
    os.environ['SDL_MAC_BACKGROUND_APP'] = '1'
    sys.path.insert(0, str(sdk))
    sys.argv[:] = [str(launcher), str(game), 'run']

    import renpy

    original_import_all = renpy.import_all

    def import_all():
        if suppress_presplash:
            os.environ.pop('RENPY_LESS_UPDATES', None)
        original_import_all()
        import pygame

        Bridge(renpy, pygame, output, translate).install()

    renpy.import_all = import_all
    spec = importlib.util.spec_from_file_location('_art3m1s_renpy_launcher', launcher)
    module = importlib.util.module_from_spec(spec)
    sys.modules[spec.name] = module
    spec.loader.exec_module(module)
    module.main()


if __name__ == '__main__':
    main()
