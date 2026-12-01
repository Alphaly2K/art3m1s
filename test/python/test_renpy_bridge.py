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


def load_bridge():
    spec = spec_from_file_location('art3m1s_bridge', BRIDGE)
    module = module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


class RenpyBridgeTest(unittest.TestCase):
    def test_translation_received_after_pause_keeps_original(self):
        module = load_bridge()
        output = io.BytesIO()
        bridge = module.Bridge(None, None, output)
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

    def test_resume_after_losing_sdl_wake(self):
        module = load_bridge()
        no_event, periodic, redraw, time_event, wake = range(5)
        paused_event_loop = threading.Event()
        cleanup = threading.Event()
        post = Mock(return_value=False)

        def event(kind, **fields):
            return SimpleNamespace(type=kind, **fields)

        def poll_sdl():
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
            NOEVENT=no_event,
            display=SimpleNamespace(set_mode=Mock()),
            mouse=SimpleNamespace(get_pos=Mock()),
            event=SimpleNamespace(Event=event, post=post, get=poll_sdl, clear=Mock()),
            key=SimpleNamespace(get_mods=lambda: 0, set_mods=Mock()),
            time=SimpleNamespace(set_timer=Mock()),
            KMOD_NUM=1,
            KMOD_CAPS=2,
        )
        audio = Mock()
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
        with patch.object(module, 'hide_window_function'), patch.object(threading.Thread, 'start'):
            bridge.install()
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
