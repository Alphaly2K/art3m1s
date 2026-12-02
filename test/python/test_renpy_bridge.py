import io
import threading
import time
import unittest
from concurrent.futures import Future
from importlib.util import module_from_spec, spec_from_file_location
from pathlib import Path
from types import SimpleNamespace
from unittest.mock import Mock, patch


BRIDGE = Path(__file__).resolve().parents[2] / 'assets/renpy/art3m1s_bridge.py'
KEYDOWN, KEYUP, MOUSEBUTTONDOWN, MOUSEBUTTONUP = range(100, 104)


def load_bridge():
    spec = spec_from_file_location('art3m1s_bridge', BRIDGE)
    module = module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


def install_event_hooks(module, bridge):
    with (
        patch.object(module, 'hide_window_function'),
        patch.object(bridge, 'install_translation'),
        patch.object(threading.Thread, 'start'),
    ):
        bridge.install()


class RenpyBridgeTest(unittest.TestCase):
    def test_translation_received_after_pause_keeps_original(self):
        module = load_bridge()
        output = io.BytesIO()
        bridge = module.Bridge(None, None, output, translate=True)
        commands = io.BytesIO(
            b'{"type":"translation","id":1,"text":"Before pause"}\n'
            b'{"type":"suspend","suspended":true}\n'
            b'{"type":"translation","id":2,"text":"After pause"}\n'
            b'{"type":"quit"}\n'
        )
        with patch.object(module.io, 'FileIO', return_value=commands), patch.object(
            module.sys, 'stdin', Mock()
        ), patch.object(output, 'flush', side_effect=bridge.read_input):
            self.assertEqual(
                bridge.translate_texts(['First source', 'Second source']),
                ['Before pause', 'Second source'],
            )

    def test_cjk_fallback_wraps_only_literals_in_accepted_translations(self):
        module = load_bridge()
        output = io.BytesIO()
        expression = "names['汉']"
        field = '[' + expression + ']'

        def parse(text):
            if field in text:
                first, last = text.split(field, 1)
                yield first, expression, None, None
                yield last, None, None, None
            else:
                yield text, None, None, None

        renpy = SimpleNamespace(substitutions=SimpleNamespace(parse=parse))
        bridge = module.Bridge(renpy, None, output, translate=True)
        bridge.cjk_font = 'fixture.ttf'
        source = 'Original {b}text{/b} ' + field + ' {a=链接}link{/a}.'
        accepted = 'A {b}中文{/b} ' + field + ' {a=链接}测试{/a}.'
        expected = ('A {b}{font=fixture.ttf}中文{/font}{/b} ' + field
                    + ' {a=链接}{font=fixture.ttf}测试{/font}{/a}.')
        controls = '还是 {w=0.1} 原文。'
        unchanged = '保留原字体。'

        def reply():
            with bridge.translation_condition:
                bridge.translation_replies.update({1: accepted, 2: '漏掉指令。', 3: unchanged})

        with patch.object(output, 'flush', side_effect=reply):
            self.assertEqual(bridge.translate_texts([source, controls, unchanged]),
                             [expected, controls, unchanged])

    def test_pause_cancels_held_keys_and_mouse_grab(self):
        module = load_bridge()
        redraw, text_input, leave, motion = range(1, 5)

        def event(kind, **fields):
            return SimpleNamespace(type=kind, **fields)

        class Interface:
            timeout_time = None
            mouse_focused = True
            draw_screen = Mock()
            event_wait = Mock(side_effect=AssertionError('Unexpected SDL wait'))
            event_poll = Mock(side_effect=AssertionError('Unexpected SDL poll'))

        pygame = SimpleNamespace(
            KEYDOWN=KEYDOWN,
            KEYUP=KEYUP,
            MOUSEBUTTONDOWN=MOUSEBUTTONDOWN,
            MOUSEBUTTONUP=MOUSEBUTTONUP,
            WINDOWMOUSELEAVE=leave,
            MOUSEMOTION=motion,
            display=SimpleNamespace(set_mode=Mock()),
            mouse=SimpleNamespace(get_pos=Mock()),
            event=SimpleNamespace(Event=event, get=lambda kinds=None: [], set_blocked=Mock()),
            time=SimpleNamespace(set_timer=Mock()),
            key=SimpleNamespace(get_mods=lambda: 0, set_mods=Mock()),
            KMOD_NUM=1,
            KMOD_CAPS=2,
            KMOD_LCTRL=4,
            KMOD_LSHIFT=8,
            KMOD_LALT=16,
            KMOD_LGUI=32,
            KMOD_RCTRL=64,
            KMOD_RSHIFT=128,
            KMOD_RALT=256,
            KMOD_RGUI=512,
            TEXTINPUT=text_input,
        )
        core = SimpleNamespace(
            Interface=Interface, time=time, PERIODIC=5, REDRAW=redraw,
            TIMEEVENT=6, PERIODIC_INTERVAL=50,
        )
        audio = Mock(lock=threading.RLock(), all_channels=[])
        skipping = Mock()
        set_grab = Mock()
        renpy = SimpleNamespace(
            display=SimpleNamespace(
                core=core, behavior=SimpleNamespace(skipping=skipping),
                focus=SimpleNamespace(get_grab=lambda: object(), set_grab=set_grab),
            ),
            audio=SimpleNamespace(audio=audio),
        )
        output = io.BytesIO()
        bridge = module.Bridge(renpy, pygame, output)
        install_event_hooks(module, bridge)
        interface = Interface()
        ctrl = 224
        bridge.queue_command({'type': 'key', 'scancode': ctrl, 'down': True})
        pressed = interface.event_poll()
        self.assertEqual((pressed.type, pressed.mod), (KEYDOWN, pygame.KMOD_LCTRL))
        bridge.queue_command({'type': 'button', 'button': 1, 'down': True})
        self.assertEqual(interface.event_poll().type, MOUSEBUTTONDOWN)
        bridge.queue_command({'type': 'move', 'x': -1, 'y': -1})
        self.assertEqual(interface.event_poll().type, leave)
        # A leave during a grab marks the mouse outside but keeps the displayable focused.
        interface.mouse_focused = False
        self.assertEqual(interface.event_poll().type, motion)
        bridge.handle(interface, {'type': 'key', 'scancode': ctrl, 'down': False})
        bridge.handle(interface, {'type': 'button', 'button': 1, 'down': False, 'x': -1, 'y': -1})
        bridge.queue_command({'type': 'text', 'text': 'Before pause'})
        bridge.queue_command({'type': 'suspend', 'suspended': True})

        def resume_after_pause():
            if output.getvalue() == module.HEADER.pack(b'RNS1', 0, 0):
                bridge.queue_command({'type': 'suspend', 'suspended': False})
                bridge.queue_command({'type': 'text', 'text': 'After resume'})

        with patch.object(output, 'flush', side_effect=resume_after_pause):
            self.assertEqual(interface.event_poll().type, leave)
            self.assertEqual(interface.event_poll().type, redraw)
            self.assertEqual(interface.event_poll(), event(text_input, text='After resume'))
        set_grab.assert_called_once_with(None)
        skipping.assert_called_once_with(event(
            KEYUP, key=ctrl | (1 << 30), scancode=ctrl, mod=0, unicode='', repeat=False
        ))
        self.assertEqual(output.getvalue(), module.HEADER.pack(b'RNS1', 0, 0)
                         + module.HEADER.pack(b'RNR1', 0, 0))

    def test_touch_cancel_releases_left_without_a_click(self):
        module = load_bridge()
        focus = SimpleNamespace(set_grab=Mock())
        renpy = SimpleNamespace(display=SimpleNamespace(focus=focus))
        bridge = module.Bridge(renpy, None, io.BytesIO())
        bridge.buttons.update((1, 3))

        bridge.handle(None, {'type': 'cancel-touch'})

        self.assertEqual(bridge.buttons, {3})
        self.assertFalse(bridge.events)
        focus.set_grab.assert_called_once_with(None)

    def test_resume_keeps_a_queued_timeout_in_order(self):
        module = load_bridge()
        periodic, redraw, timeout, custom = range(1, 5)
        due = SimpleNamespace(type=timeout, deadline=1)
        notice = SimpleNamespace(type=custom)
        sdl_events = [SimpleNamespace(type=periodic), due, notice]

        def get_events(kinds):
            found = [event for event in sdl_events if event.type in kinds]
            sdl_events[:] = [event for event in sdl_events if event.type not in kinds]
            return found

        interface = SimpleNamespace(timeout_time=None)
        core = SimpleNamespace(
            PERIODIC=periodic, REDRAW=redraw, TIMEEVENT=timeout, PERIODIC_INTERVAL=50,
        )
        pygame = SimpleNamespace(
            event=SimpleNamespace(
                Event=lambda kind: SimpleNamespace(type=kind), get=get_events,
                clear=get_events, post=sdl_events.append,
            ),
            time=SimpleNamespace(set_timer=Mock()),
            key=SimpleNamespace(get_mods=lambda: 0, set_mods=Mock()),
            KMOD_NUM=1,
            KMOD_CAPS=2,
        )
        audio = Mock(lock=threading.RLock(), all_channels=[])
        renpy = SimpleNamespace(
            display=SimpleNamespace(core=core), audio=SimpleNamespace(audio=audio)
        )
        bridge = module.Bridge(renpy, pygame, io.BytesIO())
        bridge.clock = module.GameClock(time)

        bridge.set_suspended(interface, True)
        self.assertEqual(sdl_events, [due, notice])
        self.assertEqual(list(bridge.events), [])
        bridge.set_suspended(interface, False)

        self.assertEqual(list(bridge.events), [SimpleNamespace(type=redraw)])
        self.assertEqual(sdl_events, [due, notice])

    def test_resume_defers_capture_until_the_reset_display_is_redrawn(self):
        module = load_bridge()
        periodic, redraw, timeout, reset, notification, no_event = range(1, 7)
        sdl_events = []

        def get_events(kinds=None):
            selected = [event for event in sdl_events if kinds is None or event.type in kinds]
            sdl_events[:] = [event for event in sdl_events if event not in selected]
            return selected

        class Interface:
            timeout_time = None
            display_reset = False
            gl_context_objects_lost = False
            pushed_event = None
            after_poll = None
            surftree = object()
            draw_screen = Mock()
            event_wait = Mock(side_effect=AssertionError('Unexpected SDL wait'))

            def event_poll(self):
                if self.pushed_event is not None:
                    event, self.pushed_event = self.pushed_event, None
                else:
                    event = sdl_events.pop(0) if sdl_events else SimpleNamespace(type=no_event)
                if self.after_poll is not None:
                    callback, self.after_poll = self.after_poll, None
                    callback()
                return event

        interface = Interface()
        surface = Mock()

        def screenshot(surftree):
            if interface.display_reset:
                raise AssertionError('Screenshot attempted before renderer reset')
            return surface

        draw = SimpleNamespace(screenshot=Mock(side_effect=screenshot))
        pygame = SimpleNamespace(
            KEYDOWN=KEYDOWN,
            KEYUP=KEYUP,
            MOUSEBUTTONDOWN=MOUSEBUTTONDOWN,
            MOUSEBUTTONUP=MOUSEBUTTONUP,
            display=SimpleNamespace(set_mode=Mock()),
            mouse=SimpleNamespace(get_pos=Mock()),
            event=SimpleNamespace(
                Event=lambda kind: SimpleNamespace(type=kind),
                get=get_events,
            ),
            time=SimpleNamespace(set_timer=Mock()),
            key=SimpleNamespace(get_mods=lambda: 0, set_mods=Mock()),
            KMOD_NUM=1,
            KMOD_CAPS=2,
            RENDERDEVICERESET=reset,
            NOEVENT=no_event,
        )
        core = SimpleNamespace(
            Interface=Interface, time=time, PERIODIC=periodic, REDRAW=redraw,
            TIMEEVENT=timeout, PERIODIC_INTERVAL=50,
        )
        audio = Mock(lock=threading.RLock(), all_channels=[])
        renpy = SimpleNamespace(
            display=SimpleNamespace(core=core, draw=draw), audio=SimpleNamespace(audio=audio)
        )
        output = io.BytesIO()
        bridge = module.Bridge(renpy, pygame, output)
        install_event_hooks(module, bridge)
        interface.pushed_event = SimpleNamespace(type=KEYDOWN)
        bridge.handle(interface, {'type': 'suspend', 'suspended': True})
        bridge.handle(interface, {'type': 'frame'})
        notices = [SimpleNamespace(type=notification, value=n) for n in (1, 2)]
        sdl_events.extend([notices[0], SimpleNamespace(type=KEYDOWN),
                           SimpleNamespace(type=reset), notices[1]])
        bridge.queue_command({'type': 'suspend', 'suspended': False})

        self.assertEqual(interface.event_poll().type, redraw)
        self.assertTrue(interface.display_reset)
        self.assertTrue(interface.gl_context_objects_lost)
        draw.screenshot.assert_not_called()
        self.assertEqual([interface.event_poll(), interface.event_poll()], notices)
        self.assertEqual(interface.event_poll().type, no_event)

        def pause_during_poll():
            bridge.queue_command({'type': 'suspend', 'suspended': True})
            bridge.queue_command({'type': 'suspend', 'suspended': False})

        for returned_event in (reset, KEYUP):
            with self.subTest(returned_event=returned_event):
                interface.display_reset = False
                interface.gl_context_objects_lost = False
                interface.pushed_event = SimpleNamespace(type=returned_event)
                if returned_event == KEYUP:
                    sdl_events.append(SimpleNamespace(type=reset))
                interface.after_poll = pause_during_poll
                self.assertEqual(interface.event_poll().type, redraw)
                self.assertTrue(interface.display_reset)
                self.assertTrue(interface.gl_context_objects_lost)
                self.assertEqual(interface.event_poll().type, no_event)

        due_timeout = SimpleNamespace(type=timeout)
        interface.pushed_event = due_timeout
        sdl_events.append(notices[1])
        interface.after_poll = pause_during_poll
        self.assertEqual(interface.event_poll().type, redraw)
        self.assertIs(interface.event_poll(), due_timeout)
        self.assertIs(interface.event_poll(), notices[1])
        self.assertEqual(interface.event_poll().type, no_event)

        interface.display_reset = False
        interface.gl_context_objects_lost = False
        rgba = b'\x11\x22\x33\xff'
        with patch.object(module, 'rgba_pixels', return_value=(1, 1, rgba)):
            bridge.capture(interface)
            draw.screenshot.assert_not_called()
            bridge.draw_revision += 1
            bridge.capture(interface)
        draw.screenshot.assert_called_once_with(interface.surftree)
        pause_resume = module.HEADER.pack(b'RNS1', 0, 0) + module.HEADER.pack(b'RNR1', 0, 0)
        self.assertEqual(output.getvalue(), pause_resume * 4
                         + module.HEADER.pack(b'RNP1', 1, 1) + rgba)

    def test_resume_superseded_by_a_queued_pause_does_not_restart_audio(self):
        module = load_bridge()
        periodic, redraw, timeout = range(1, 4)

        class Interface:
            timeout_time = None
            draw_screen = Mock()
            event_wait = Mock(side_effect=AssertionError('Unexpected SDL wait'))
            event_poll = Mock(side_effect=AssertionError('Unexpected SDL poll'))

        pygame = SimpleNamespace(
            KEYDOWN=KEYDOWN,
            KEYUP=KEYUP,
            MOUSEBUTTONDOWN=MOUSEBUTTONDOWN,
            MOUSEBUTTONUP=MOUSEBUTTONUP,
            display=SimpleNamespace(set_mode=Mock()),
            mouse=SimpleNamespace(get_pos=Mock()),
            event=SimpleNamespace(Event=lambda kind: SimpleNamespace(type=kind), get=lambda kinds=None: []),
            time=SimpleNamespace(set_timer=Mock()),
            key=SimpleNamespace(get_mods=lambda: 0, set_mods=Mock()),
            KMOD_NUM=1,
            KMOD_CAPS=2,
        )
        core = SimpleNamespace(
            Interface=Interface, time=time, PERIODIC=periodic, REDRAW=redraw,
            TIMEEVENT=timeout, PERIODIC_INTERVAL=50,
        )
        audio = Mock(lock=threading.RLock(), all_channels=[])
        renpy = SimpleNamespace(
            display=SimpleNamespace(core=core), audio=SimpleNamespace(audio=audio)
        )
        output = io.BytesIO()
        bridge = module.Bridge(renpy, pygame, output)
        install_event_hooks(module, bridge)
        interface = Interface()
        pause = {'type': 'suspend', 'suspended': True}
        resume = {'type': 'suspend', 'suspended': False}
        bridge.handle(interface, pause)
        bridge.queue_command(resume)
        paused = module.HEADER.pack(b'RNS1', 0, 0)
        resumed = module.HEADER.pack(b'RNR1', 0, 0)
        paused_during_drain = False

        def drain_events(kinds=None):
            nonlocal paused_during_drain
            if not paused_during_drain:
                paused_during_drain = True
                bridge.queue_command(pause)
            return []

        def resume_after_second_pause():
            if output.getvalue().endswith(paused):
                audio.unpause_all.assert_not_called()
                bridge.queue_command(resume)

        with (patch.object(pygame.event, 'get', side_effect=drain_events),
              patch.object(output, 'flush', side_effect=resume_after_second_pause)):
            self.assertEqual(interface.event_poll().type, redraw)

        self.assertEqual(output.getvalue(), paused + paused + resumed)
        audio.unpause_all.assert_called_once()

    def test_resume_after_losing_sdl_wake(self):
        module = load_bridge()
        no_event, periodic, redraw, time_event, wake = range(5)
        paused_event_loop = threading.Event()
        cleanup = threading.Event()
        post = Mock(return_value=None)

        def event(kind, **fields):
            return SimpleNamespace(type=kind, **fields)

        def poll_sdl(kinds=None):
            if kinds == (periodic, redraw, time_event):
                return []
            if cleanup.is_set():
                raise RuntimeError('Paused event loop did not resume')
            paused_event_loop.set()
            return []

        class Interface:
            timeout_time = None
            draw_screen = Mock()

            def event_wait(self):
                paused_event_loop.set()
                cleanup.wait(timeout=3)
                raise AssertionError('SDL did not deliver a wake event')

            def event_poll(self):
                return event(no_event)

        pygame = SimpleNamespace(
            KEYDOWN=KEYDOWN,
            KEYUP=KEYUP,
            MOUSEBUTTONDOWN=MOUSEBUTTONDOWN,
            MOUSEBUTTONUP=MOUSEBUTTONUP,
            NOEVENT=no_event,
            display=SimpleNamespace(set_mode=Mock()),
            mouse=SimpleNamespace(get_pos=Mock()),
            event=SimpleNamespace(Event=event, post=post, get=poll_sdl),
            key=SimpleNamespace(get_mods=lambda: 0, set_mods=Mock()),
            time=SimpleNamespace(set_timer=Mock()),
            KMOD_NUM=1,
            KMOD_CAPS=2,
        )
        audio = Mock(lock=threading.RLock(), all_channels=[])
        core = SimpleNamespace(
            Interface=Interface,
            time=time,
            PERIODIC=periodic,
            REDRAW=redraw,
            TIMEEVENT=time_event,
            PERIODIC_INTERVAL=50,
        )
        renpy = SimpleNamespace(
            display=SimpleNamespace(core=core), audio=SimpleNamespace(audio=audio)
        )
        output = io.BytesIO()
        bridge = module.Bridge(renpy, pygame, output)
        install_event_hooks(module, bridge)
        bridge.wake_event = wake
        bridge.ready.set()
        interface = Interface()
        bridge.handle(interface, {'type': 'suspend', 'suspended': True})
        self.assertEqual(output.getvalue()[:4], b'RNS1')
        audio.pause_all.assert_called_once()

        result = Future()

        def run_event_loop():
            try:
                result.set_result(interface.event_wait())
            except Exception as error:
                result.set_exception(error)

        engine = threading.Thread(target=run_event_loop, daemon=True)
        engine.start()
        try:
            self.assertTrue(paused_event_loop.wait(2), 'Game did not enter its paused event loop')
            bridge.queue_command({'type': 'suspend', 'suspended': False})
            self.assertEqual(result.result(timeout=2).type, redraw)
        finally:
            cleanup.set()
            engine.join(timeout=1)

        post.assert_called_once_with(event(wake))
        audio.unpause_all.assert_called_once()
