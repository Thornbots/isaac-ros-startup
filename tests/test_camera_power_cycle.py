import os
from pathlib import Path
import subprocess
import sys
import tempfile

script = Path(sys.argv[1]) / 'camera-power-cycle.sh'


def hub(root, name, ports=4):
    for n in range(1, ports + 1):
        port = root / name / f'{name}:1.0' / f'{name}-port{n}'
        port.mkdir(parents=True)
        (port / 'disable').write_text('0\n')


def run(root, *hubs):
    env = dict(os.environ, THORNBOTS_USB_SYSFS=str(root),
               CAMERA_POWER_OFF_S='0', CAMERA_POWER_WAIT_S='1')
    return subprocess.run(['bash', str(script), *hubs], env=env,
                          capture_output=True, text=True)


with tempfile.TemporaryDirectory(prefix='camera-power-') as tmp:
    root = Path(tmp)
    hub(root, '2-1')
    hub(root, '1-2')
    disables = sorted(root.glob('*/*/*-port*/disable'))

    cam = root / '2-1.2'
    cam.mkdir()
    (cam / 'idVendor').write_text('8086\n')
    (cam / 'idProduct').write_text('0b3a\n')
    for d in disables:
        d.write_text('x\n')
    assert run(root, '2-1', '1-2').returncode == 0
    assert run(root, '--check').returncode == 0
    (cam / 'idProduct').write_text('ffff\n')
    (cam / 'product').write_text('Intel(R) RealSense(TM) Depth Camera 999\n')
    assert run(root, '--check').returncode == 0
    assert all(d.read_text() == 'x\n' for d in disables)

    (cam / 'idProduct').write_text('0026\n')
    (cam / 'product').write_text('AX201 Bluetooth\n')
    assert run(root, '--check').returncode == 1
    assert run(root).returncode == 1
    assert all(d.read_text() == 'x\n' for d in disables)

    result = run(root, '2-1', '1-2')
    assert result.returncode == 1, result
    assert len(disables) == 8
    assert all(d.read_text() == '0\n' for d in disables)

    result = run(root, '9-9')
    assert result.returncode == 1 and 'no switchable ports' in result.stderr, result
print('ok')
