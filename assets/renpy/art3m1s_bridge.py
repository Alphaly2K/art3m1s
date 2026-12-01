"""Run a Ren'Py game under the SDK Python: bridge.py SDK_PATH GAME_DIR."""

import ctypes
import importlib.util
import io
import json
import math
import os
import pathlib
import struct
import sys
import threading
from collections import deque


HEADER = struct.Struct('<4sII')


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
    def __init__(self, renpy, pygame, output):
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
        self.events = deque()
        self.commands = deque()
        self.commands_lock = threading.Lock()
        self.wake_event = None
        self.ready = threading.Event()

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

        def set_mode(resolution=(0, 0), flags=0, *args, **kwargs):
            flags &= ~pygame.WINDOW_FULLSCREEN_DESKTOP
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
                    if self.events:
                        interface.last_event = self.events.popleft()
                        return interface.last_event
                with self.commands_lock:
                    command = self.commands.popleft() if self.commands else None
                if command is not None:
                    try:
                        self.handle(interface, command)
                    except (TypeError, ValueError, OverflowError):
                        pass
                    continue

                event = (original_wait if self.suspended else read)(interface)
                if event.type == self.wake_event:
                    continue
                if not self.suspended:
                    return event
                if event.type == getattr(pygame, 'RENDERDEVICERESET', None):
                    interface.gl_context_objects_lost = True
                    interface.display_reset = True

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
            'WINDOWHIDDEN', 'WINDOWMINIMIZED', 'WINDOWFOCUSLOST', 'WINDOWMOUSELEAVE',
        ):
            value = getattr(pygame, event, None)
            if value is not None:
                pygame.event.set_blocked(value)

        threading.Thread(target=self.read_input, daemon=True, name='art3m1s-input').start()

    def capture(self, interface):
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
                    if isinstance(command, dict):
                        self.ready.wait()
                        self.queue_command(command)
                        if command.get('type') == 'quit':
                            return
                except (ValueError, TypeError, OverflowError):
                    continue
        self.ready.wait()
        self.queue_command({'type': 'quit'})

    def queue_command(self, command):
        # Ren'Py can drain SDL's queue on a display change. Use SDL only to wake it.
        with self.commands_lock:
            wake = not self.commands
            self.commands.append(command)
        if wake:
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
            audio.pause_all()
            for event in (core.PERIODIC, core.REDRAW, core.TIMEEVENT):
                pygame.time.set_timer(event, 0)
            pygame.event.clear((core.PERIODIC, core.REDRAW, core.TIMEEVENT))
            self.release_inputs(interface)
        else:
            pygame.time.set_timer(core.PERIODIC, core.PERIODIC_INTERVAL)
            if interface.timeout_time is not None:
                remaining = min(interface.timeout_time - core.get_time(), 3600)
                pygame.time.set_timer(core.TIMEEVENT, max(1, int(remaining * 1000 + 1)))
            audio.unpause_all()
            interface.force_redraw = True
            self.queue_event(core.REDRAW)

    def release_inputs(self, interface):
        renpy = self.renpy
        pygame = self.pygame
        # Cancel held input without sending mouse-up actions to a game screen.
        if self.buttons:
            renpy.display.focus.set_grab(None)
            self.buttons.clear()
        for scancode in tuple(self.scancodes):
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
        self.position = tuple(max(0, min(1, value)) for value in position)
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
                if suspended:
                    try:
                        self.output.write(HEADER.pack(b'RNS1', 0, 0))
                        self.output.flush()
                    except BrokenPipeError:
                        self.renpy.exports.quit()
        elif kind == 'frame':
            self.frame_requested = True
        elif self.suspended:
            return
        elif kind == 'move':
            pos, rel = self.move(command)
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
            (self.buttons.add if down else self.buttons.discard)(button)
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
        (self.scancodes.add if down else self.scancodes.discard)(scancode)
        # USB keyboard scancodes 224 through 231 are the left/right modifiers.
        modifier_bits = (pygame.KMOD_LCTRL, pygame.KMOD_LSHIFT, pygame.KMOD_LALT,
                         pygame.KMOD_LGUI, pygame.KMOD_RCTRL, pygame.KMOD_RSHIFT,
                         pygame.KMOD_RALT, pygame.KMOD_RGUI)
        modifiers = sum(bit for n, bit in enumerate(modifier_bits, 224) if n in self.scancodes)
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
    if len(sys.argv) != 3:
        raise SystemExit('usage: art3m1s_bridge.py SDK_PATH GAME_DIR')
    sdk_path, game = (pathlib.Path(value).resolve() for value in sys.argv[1:])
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

        Bridge(renpy, pygame, output).install()

    renpy.import_all = import_all
    spec = importlib.util.spec_from_file_location('_art3m1s_renpy_launcher', launcher)
    module = importlib.util.module_from_spec(spec)
    sys.modules[spec.name] = module
    spec.loader.exec_module(module)
    module.main()


if __name__ == '__main__':
    main()
