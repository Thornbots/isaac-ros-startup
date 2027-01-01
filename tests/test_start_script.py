import os
from pathlib import Path
import pwd
import subprocess
import sys
import tempfile
import unittest

SOURCE = Path(sys.argv.pop(1)).resolve()
MODEL_SIZE = Path(sys.argv.pop(1)).resolve()
SCRIPT = (SOURCE / 'thornbots-start.sh').read_text()


def between(start, end):
    first = SCRIPT.index(start)
    return SCRIPT[first:SCRIPT.index(end, first)]


class StartScript(unittest.TestCase):
    def setUp(self):
        temporary = tempfile.TemporaryDirectory()
        self.addCleanup(temporary.cleanup)
        self.root = Path(temporary.name)
        (self.root / 'bin').mkdir()

    def fake(self, name, body):
        path = self.root / 'bin' / name
        path.write_text('#!/bin/bash\n' + body)
        path.chmod(0o755)

    def bash(self, block, **env):
        path = f'{self.root}/bin:' + os.environ['PATH']
        return subprocess.run(
            ['bash', '-euo', 'pipefail', '-c', 'boot() { echo "[boot] $*"; }\n' + block],
            env={'PATH': path, 'T': str(self.root), 'ENV_FILE': 'launch.env', **env},
            capture_output=True, text=True, timeout=30, check=False)

    def search(self, files):
        for name, text in files.items():
            path = self.root / 'home' / name
            path.parent.mkdir(parents=True)
            path.write_text(text)
        block = between('# ── Workspace', '# ── ROS domain').replace('/home', f'{self.root}/home')
        return self.bash(block + '\necho "found=$ISAAC_ROS_WS_HOST"')

    def test_search_passes_dotfiles_without_an_assignment(self):
        workspace = self.root / 'ws'
        workspace.mkdir()
        result = self.search({'a/.bashrc': '', 'b/.bashrc': f'export ISAAC_ROS_WS="{workspace}"\n'})
        self.assertIn(f'found={workspace}\n', result.stdout, result.stderr)

    def test_search_without_any_match_says_so(self):
        result = self.search({'a/.bashrc': '', 'b/.profile': 'export OTHER=1\n'})
        self.assertEqual(result.returncode, 1)
        self.assertIn('no workspace found', result.stderr)

    def test_empty_engine_needs_an_onnx(self):
        block = between('# ── Model', '# ── Log')
        env = {'ISAAC_ROS_WS_HOST': str(self.root), 'ENGINE_REL_PATH': 'plan', 'ONNX_REL_PATH': 'onnx',
               'LIB_DIR': str(MODEL_SIZE.parent)}
        (self.root / 'plan').touch()
        self.assertEqual(self.bash(block, **env).returncode, 1)
        (self.root / 'onnx').write_text('onnx')
        result = self.bash(block, **env)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn('No engine yet', result.stdout)
        self.assertIn("can't read an input size", result.stderr)

    def test_model_size_must_match(self):
        def field(number, data):
            return bytes([number << 3 | 2, len(data)]) + data

        def size(value):
            return field(1, b'\x08' + bytes([value & 0x7f | 0x80, value >> 7]))
        shape = field(1, b'\x08\x01') + field(1, b'\x08\x03') + size(544) + size(960)
        graph = field(11, field(1, b'images') + field(2, field(1, b'\x08\x01' + field(2, shape))))
        (self.root / 'onnx').write_bytes(b'\x08\x08' + field(7, graph))
        block = (between('# ── Model', '# ── Log')
                 + '\nbash -c \'echo "size $NETWORK_IMAGE_WIDTH $NETWORK_IMAGE_HEIGHT"\'')
        env = {'ISAAC_ROS_WS_HOST': str(self.root), 'ENGINE_REL_PATH': 'plan', 'ONNX_REL_PATH': 'onnx',
               'LIB_DIR': str(MODEL_SIZE.parent)}
        good = self.bash(block, **env, NETWORK_IMAGE_WIDTH='960', NETWORK_IMAGE_HEIGHT='544')
        self.assertEqual((good.returncode, good.stderr), (0, ''))
        self.assertIn('size 960 544', good.stdout)
        # A launch.env from before the two settings.
        old = self.bash(block, **env, NETWORK_IMAGE_SIZE='960')
        self.assertEqual(old.returncode, 1)
        self.assertIn('takes 960x544, but launch.env sets 960x960; set NETWORK_IMAGE_WIDTH=960 and '
                      'NETWORK_IMAGE_HEIGHT=544', old.stderr)

    def test_clocks(self):
        block = between('# ── Clocks', '# ── Workspace')
        self.fake('nvpmodel', 'echo "NV Power Mode: MAXN_SUPER"; echo 2\n')
        self.fake('jetson_clocks', 'touch "$T/locked"\n')
        result = self.bash(block, LOCK_CLOCKS='false')
        self.assertIn('not locked', result.stdout)
        self.assertFalse((self.root / 'locked').exists())
        result = self.bash(block)
        self.assertIn('clocks locked\n[boot] power mode MAXN_SUPER', result.stdout)
        self.assertTrue((self.root / 'locked').exists())
        self.fake('jetson_clocks', 'echo broken; exit 1\n')
        self.fake('nvpmodel', 'exit 1\n')
        result = self.bash(block)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn('jetson_clocks failed: broken', result.stderr)

    def test_duplicate_iou_threshold_reaches_the_yolo_launch(self):
        self.assertIn(' -e DUPLICATE_IOU_THRESHOLD ', between('docker run --rm', 'rc=$?'))
        launch = (SOURCE / 'thornbots-launch.sh').read_text()
        first = launch.index('setsid env --default-signal=INT "${yolo_env[@]}" ros2 launch realsense_yolov8')
        block = ('setsid() { printf "%s\\n" "$@"; }\nmodel_args=() yolo_env=()\n'
                 + launch[first:launch.index('yolo_pid=$!', first)] + '\nwait\n')
        for env, expected in (({}, '0.6'), ({'DUPLICATE_IOU_THRESHOLD': ''}, '0.6'),
                              ({'DUPLICATE_IOU_THRESHOLD': '0'}, '0')):
            with self.subTest(env=env):
                result = self.bash(block, **env)
                self.assertIn(f'duplicate_iou_threshold:={expected}', result.stdout.splitlines(),
                              result.stderr)
                self.assertIn('nms_threshold:=0.45', result.stdout.splitlines())

    def overlay(self, value, marker=None):
        self.fake('docker', 'echo sha256:image\n')
        workspace = self.root / 'ws'
        (workspace / 'install').mkdir(parents=True, exist_ok=True)
        (workspace / 'install/local_setup.bash').touch()
        (workspace / '.robot-overlay-image').unlink(missing_ok=True)
        if marker:
            (workspace / '.robot-overlay-image').write_text(marker)
        env = {} if value is None else {'USE_WS_OVERLAY': value}
        start = '# ── Overlay switch' if '# ── Overlay switch' in SCRIPT else '# ── Image'
        return self.bash(between(start, '# ── Model') + '\necho "overlay=${USE_WS_OVERLAY:-true}"',
                         ISAAC_ROS_WS_HOST=str(workspace), THORNBOTS_IMAGE='pinned', **env)

    def test_overlay_values(self):
        for value in (None, '', 'true', 'True', 'TRUE', '1'):
            with self.subTest(value=value):
                self.assertIn('overlay=true\n', self.overlay(value, 'sha256:image').stdout)
                for marker in (None, 'sha256:other'):
                    result = self.overlay(value, marker)
                    self.assertEqual(result.returncode, 1)
                    self.assertIn('overlay missing or built against', result.stderr)
        for value in ('false', 'False', '0'):
            with self.subTest(value=value):
                self.assertIn('overlay=false\n', self.overlay(value).stdout)
        for value in ('treu', 'yes', ' '):
            with self.subTest(value=value):
                result = self.overlay(value, 'sha256:image')
                self.assertEqual(result.returncode, 1)
                self.assertIn('USE_WS_OVERLAY', result.stderr)

    def snapshots(self, path, owner, flag='True'):
        block = between('mkdir -p "$LOG_DIR"', 'RUN=$((').replace(
            '/var/lib/thornbots', f'{self.root}/lib')
        return self.bash(block + "\nbash -c 'echo snapshot=$ENABLE_SNAPSHOT'",
                         LOG_DIR=f'{self.root}/log', SNAPSHOT_OUTPUT_HOST=str(path),
                         HOST_USER_UID=str(owner.pw_uid), HOST_USER_GID=str(owner.pw_gid),
                         ENABLE_SNAPSHOT=flag)

    def test_snapshot_flag_spellings(self):
        owner = pwd.getpwuid(os.geteuid())
        self.fake('setpriv', 'exit 1\n')
        for flag, on, typo in (
                ('true', True, False), ('True', True, False), ('TRUE', True, False),
                ('1', True, False), ('', False, False), ('false', False, False),
                ('False', False, False), ('0', False, False), ('yes', False, True)):
            with self.subTest(flag=flag):
                result = self.snapshots(self.root / 'captures', owner, flag)
                self.assertEqual(result.returncode, 0, result.stderr)
                self.assertIn(f'snapshot={on}\n', result.stdout)
                self.assertEqual("can't write snapshots" in result.stderr, on, result.stderr)
                self.assertEqual("ENABLE_SNAPSHOT='yes'" in result.stderr, typo, result.stderr)

    @unittest.skipUnless(os.geteuid() == 0, 'needs root to hand out ownership')
    def test_snapshot_directory_belongs_to_the_runtime_user(self):
        self.root.chmod(0o755)
        owner = pwd.getpwnam('nobody')
        fresh = self.root / 'data/captures'
        result = self.snapshots(fresh, owner)
        self.assertEqual((result.returncode, result.stderr), (0, ''))
        self.assertEqual((fresh.stat().st_uid, fresh.stat().st_gid), (owner.pw_uid, owner.pw_gid))
        subprocess.run(['setpriv', '--reuid', str(owner.pw_uid), '--regid', str(owner.pw_gid),
                        '--clear-groups', 'touch', str(fresh / 'image.png')], check=True)

        existing = self.root / 'existing'
        existing.mkdir(mode=0o755)
        result = self.snapshots(existing, owner)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(existing.stat().st_uid, 0)
        self.assertIn("can't write snapshots", result.stderr)

    def test_failed_chown_does_not_stop_the_start(self):
        self.fake('chown', 'exit 1\n')
        result = self.snapshots(self.root / 'fresh', pwd.getpwuid(os.geteuid()))
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn('WARNING: could not give', result.stderr)

    def launch(self, camera=1, **env):
        """$T/step is the fake clock's offset."""
        self.fake('date', 'echo "$(( $(/usr/bin/date +%s) + $(cat "$T/step") )).0"\n')
        self.fake('docker', '''
if [[ "$1" == stop ]]; then
    echo stop >> "$T/calls"
    [[ -e "$T/registered" ]] || exit 1
    touch "$T/stopped"; exit 0
fi
[[ -n "${STEP_AT_LAUNCH:-}" ]] && echo 100 > "$T/step"
sleep "${REGISTER_S:-0}"; touch "$T/registered"
[[ -n "${STEP_IN_RUN:-}" ]] && echo 500 > "$T/step"
for (( i = 0; i < ${RUN_S:-3} * 10; i++ )); do
    [[ -e "$T/stopped" ]] && exit 143
    sleep 0.1
done
exit 0
''')
        helper = self.root / 'camera-power-cycle.sh'
        helper.write_text(f'''#!/bin/bash
if [[ "$1" == --check ]]; then exit {camera}; fi
echo cycle >> "$T/calls"
[[ -n "${{STEP_IN_RECOVERY:-}}" ]] && {{ sleep 1; echo 50 > "$T/step"; sleep 2.5; }}
exit 0
''')
        helper.chmod(0o755)
        (self.root / 'step').write_text('0')
        (self.root / 'calls').write_text('')
        for name in ('registered', 'stopped'):
            (self.root / name).unlink(missing_ok=True)
        start = SCRIPT.index('boot "CDI spec generated"')
        block = SCRIPT[start:SCRIPT.index('} 2>&1 |', start)].replace('/run/', f'{self.root}/')
        names = ('HOST_USER_UID', 'HOST_USER_GID', 'ROS_DOMAIN_ID', 'USE_WS_OVERLAY',
                 'ENGINE_REL_PATH', 'ONNX_REL_PATH', 'RUN_NAME', 'ISAAC_ROS_WS_HOST', 'LOG_DIR',
                 'SNAPSHOT_OUTPUT_HOST', 'THORNBOTS_IMAGE')
        result = self.bash('mmm_mount=(); wifi_mount=()\n' + block, LIB_DIR=str(self.root),
                           CAMERA_POWER_HUBS='2-1', **dict.fromkeys(names, 'x'), **env)
        return result, (self.root / 'calls').read_text().split()

    def test_recovery_runs_only_without_a_camera(self):
        self.assertEqual(self.launch(camera=0, RUN_S='0')[1], [])
        self.assertEqual(self.launch(camera=1, RUN_S='0')[1], ['cycle'])

    def test_step_before_the_container_neither_restarts_nor_disarms(self):
        result, calls = self.launch(STEP_IN_RECOVERY='1')
        self.assertEqual((result.returncode, calls), (0, ['cycle']), result.stdout)
        result, calls = self.launch(STEP_IN_RECOVERY='1', STEP_IN_RUN='1', RUN_S='8')
        self.assertEqual((result.returncode, calls), (75, ['cycle', 'stop']), result.stdout)

    def test_step_while_the_container_registers_is_retried(self):
        result, calls = self.launch(STEP_AT_LAUNCH='1', REGISTER_S='2.5', RUN_S='8')
        self.assertEqual(result.returncode, 75, result.stdout)
        self.assertGreaterEqual(calls.count('stop'), 2)
        self.assertTrue((self.root / 'stopped').exists())

    def test_no_step_keeps_the_exit_code(self):
        result, calls = self.launch()
        self.assertEqual((result.returncode, calls), (0, ['cycle']), result.stdout)


if __name__ == '__main__':
    unittest.main()
