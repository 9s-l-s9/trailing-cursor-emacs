"""Run from the repo root. Only send input to a fresh headless Sway instance."""
import os
from pathlib import Path
import subprocess as sp
import tempfile
import time
from contextlib import ExitStack
from io import BytesIO

from PIL import Image, ImageChops


def wait_for(path):
    until = time.monotonic() + 6
    while not path.exists():
        if time.monotonic() > until:
            raise TimeoutError(path)
        time.sleep(0.005)


def stop(p):
    if p.poll() is None:
        p.terminate()
        p.wait(timeout=3)


def run(scale):
    with tempfile.TemporaryDirectory() as temp, ExitStack() as processes:
        root = Path(temp)
        display = root / 'socket'
        config = root / 'config'
        config.write_text(f"""xwayland disable
default_border none
output * mode {900*scale}x{500*scale} scale {scale}
exec echo "$WAYLAND_DISPLAY" > {display}
""")
        env = dict(os.environ, WLR_BACKENDS='headless', WLR_RENDERER='pixman',
                   TRAIL_TEST=temp, XDG_RUNTIME_DIR=temp, GDK_BACKEND='wayland')
        env.pop('WAYLAND_DISPLAY', None)
        env.pop('WAYLAND_SOCKET', None)
        env.pop('SWAYSOCK', None)
        sway = sp.Popen(['sway', '-c', config], env=env)
        processes.callback(stop, sway)
        wait_for(display)
        socket = display.read_text().strip()
        assert socket and (root / socket).is_socket() and Path(socket).name == socket
        env['WAYLAND_DISPLAY'] = socket
        # A virtual keyboard makes the test frame receive keyboard focus.
        keyboard = sp.Popen(['wtype', '-s', '20000'], env=env)
        processes.callback(stop, keyboard)
        emacs = sp.Popen(['emacs', '-Q', '-L', '.', '-l', 'harness/smoke.el'], env=env)
        processes.callback(stop, emacs)

        def capture():
            data = sp.check_output(['grim', '-t', 'ppm', '-'], env=env, timeout=2)
            return Image.open(BytesIO(data)).crop((0, 0, 450*scale, 200*scale))

        wait_for(root / 'start')
        baseline = capture()
        wait_for(root / 'jump')
        shots = []
        for delay in (0.035, 0.08, 0.23):
            time.sleep(delay)
            shots.append(capture())
        # Compare with the settled destination so partially transparent
        # pixels count too. The native cursor itself must remain opaque.
        assert shots[-1].tobytes().count(bytes.fromhex('ffbf55')) > 0
        changes = [ImageChops.difference(im, shots[-1]) for im in shots]
        counts = [sum(diff.convert('L').histogram()[1:]) for diff in changes]
        assert counts[0] > counts[1] > counts[2] == 0, counts
        # Measure the row from the two native cursor positions, independently
        # of Emacs's window coordinates. A horizontal trail must stay on it.
        row = ImageChops.difference(baseline, shots[-1]).getbbox()[1::2]
        for diff in changes[:-1]:
            assert diff.getbbox()[1::2] == row, (diff.getbbox(), row)
        wait_for(root / 'off')
        time.sleep(0.1)
        assert capture() == baseline, 'residual pixels after disabling trail-mode'
        assert emacs.wait(timeout=3) == 0
        print(f'{scale}x: {counts}, identical pixels after shutdown')
        if scale == 1:
            test = sp.Popen(['emacs', '-Q', '-L', '.', '-l', 'harness/lifecycle.el'], env=env)
            processes.callback(stop, test)
            while test.poll() is None and not (root/'idle').exists():
                time.sleep(.025)
                if keyboard.poll() is not None:
                    raise TimeoutError('lifecycle')
            if (root/'idle').exists():
                def ticks():
                    fields = Path(f'/proc/{test.pid}/stat').read_text().split()
                    return int(fields[13]) + int(fields[14])
                before = ticks()
                time.sleep(1)
                print('Idle CPU ticks in one second:', ticks()-before, '/', os.sysconf('SC_CLK_TCK'))
            if test.wait(timeout=3):
                raise AssertionError((root/'failure').read_text())
            print('Frame, window, layout, minibuffer and idle checks passed')
            keys = sp.Popen(['emacs', '-Q', '-L', '.', '-l', 'harness/keys.el'], env=env)
            processes.callback(stop, keys)
            wait_for(root/'ready')
            proc = Path(f'/proc/{keys.pid}')
            worker, = [task for task in (proc/'task').iterdir()
                       if (task/'comm').read_text().strip() == 'emacs-trail']

            def sleeps():
                return int((worker/'status').read_text().split('voluntary_ctxt_switches:')[1].split()[0])

            def buffers():
                return (proc/'maps').read_text().count('memfd:emacs-trail')

            def type_keys(*args):
                sp.run(['wtype', *args], env=env, check=True, timeout=4)

            assert buffers() == 0
            before = sleeps()
            type_keys('-d', '80', 'abcde', '-s', '150')
            assert sleeps() == before, 'typing woke the idle renderer'
            assert buffers() == 0
            type_keys('-k', 'Home', '-s', '150')
            assert 1 <= buffers() <= 3
            time.sleep(1.6)
            assert buffers() == 0, 'idle buffers retained'
            type_keys('-k', 'End', '-s', '150')
            assert 1 <= buffers() <= 3, 'no buffer after idle'
            print('Quiet typing, idle release and restart passed')
            assert keys.wait(timeout=4) == 0
            log = (root/'keys').read_text().splitlines()
            print(*log, sep='\n')
            assert len(log) == 7
            assert 'move-beginning-of-line 1 ' in log[-2]
            assert 'move-end-of-line 6 ' in log[-1]
            rects = [list(map(int, row.split('(')[2].rstrip(')').split())) for row in log]
            w = rects[0][2]
            assert [r[0] - rects[-2][0] for r in rects] == [w*i for i in (1,2,3,4,5,0,5)]


if __name__ == '__main__':
    for factor in (1, 2):
        run(factor)
