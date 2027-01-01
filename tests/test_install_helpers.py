"""install.sh gets the Rust toolchain itself, and a failure leaves the installed helpers alone."""
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile

source = Path(sys.argv[1])
HELPERS = ('cuda-probe', 'log-stamp', 'model-size', 'mmm-poweroff', 'match-wifi-off')

with tempfile.TemporaryDirectory(prefix='install-helpers-') as tmp:
    root = Path(tmp)
    fixture = root / 'source'
    shutil.copytree(source, fixture, ignore=shutil.ignore_patterns('.git', 'build', 'target'))
    installer = fixture / 'install.sh'
    installer.write_text(installer.read_text().replace('/etc/', f'{root}/etc/').replace(
        '/usr/local/', f'{root}/usr/local/'))
    for name in ('etc/systemd/system', 'usr/local/bin', 'bin', 'apt', 'workspace', 'temp'):
        (root / name).mkdir(parents=True)
    # Only these commands exist, so the machine's own cargo is out of reach.
    for name in ('bash', 'basename', 'chmod', 'cut', 'dirname', 'id', 'install', 'mkdir', 'mktemp',
                 'mv', 'readlink', 'realpath', 'rm', 'sed', 'stat', 'sync', 'touch', 'cp'):
        (root / 'bin' / name).symlink_to(shutil.which(name))

    def fake(name, body):
        target = root / 'bin' / name
        target.unlink(missing_ok=True)
        target.write_text('#!/bin/bash\n' + body)
        target.chmod(0o755)

    log = root / 'commands'
    fake('id', 'echo 0\n')
    fake('getent', f'echo "test:x:1:1::{root}/home:/bin/bash"\n')
    fake('systemctl', f'echo "systemctl $*" >> "{log}"\n')
    cargo = f'''#!/bin/bash
[[ -e "{root}/cargo-fails" ]] && exit 101
while [[ $1 != --target-dir ]]; do shift; done
mkdir -p "$2/release"
for name in {' '.join(HELPERS)}; do echo new > "$2/release/$name"; done
'''
    (root / 'apt/cargo').write_text(cargo)
    (root / 'apt/cargo').chmod(0o755)
    fake('apt-get', f'''echo "apt-get $*" >> "{log}"
[[ -e "{root}/online" ]] || exit 100
[[ "$*" != *" install "* ]] || cp "{root}/apt/cargo" "{root}/bin/cargo"
''')

    lib = root / 'usr/local/lib/thornbots'
    lib.mkdir(parents=True)
    for name in HELPERS:
        (lib / name).write_text('old')

    def install():
        log.write_text('')
        env = {'PATH': str(root / 'bin'), 'TMPDIR': str(root / 'temp'), 'HOME': os.environ['HOME']}
        result = subprocess.run(['bash', str(installer), '--ws', str(root / 'workspace')],
                                env=env, capture_output=True, text=True)
        assert not list((root / 'temp').iterdir()) and not list(lib.glob('.install*')), 'leftovers'
        return result

    def untouched():
        return (sorted(p.name for p in lib.iterdir()) == sorted(HELPERS)
                and all((lib / name).read_text() == 'old' for name in HELPERS)
                and 'systemctl' not in log.read_text() and not (root / 'etc/thornbots').exists())

    offline = install()
    assert offline.returncode == 1 and 'connect the robot to the internet' in offline.stderr
    assert 'install' in log.read_text() and 'update' in log.read_text()
    assert untouched()

    (root / 'online').touch()
    (root / 'cargo-fails').touch()
    broken = install()
    assert broken.returncode == 1 and 'did not build' in broken.stderr, broken.stderr
    assert untouched()

    (root / 'cargo-fails').unlink()
    done = install()
    assert done.returncode == 0, done.stderr
    assert 'apt-get' not in log.read_text(), 'cargo was already installed'
    for name in HELPERS:
        assert (lib / name).read_text() == 'new\n' and os.access(lib / name, os.X_OK)
    assert (lib / 'thornbots-launch.sh').exists() and (lib / 'mcap-storage.yaml').exists()
print('toolchain install, offline and failed-build cases passed')
