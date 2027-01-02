import hashlib
import os
from pathlib import Path
import signal
import subprocess
import sys
import tempfile
import time
import unittest

SOURCE = Path(sys.argv.pop(1)).resolve()
PLAN = b'finished plan' * 100

# The fake YOLO launch behaves like TensorRTNode under launch_ros.
ROS2 = r'''#!/bin/bash
[[ "$1 $2" == "pkg prefix" ]] && { echo "${PREFIX:-/fake}"; exit; }
[[ "$1" == launch ]] || exec sleep 60
if [[ "$2" == thornbots_pkg ]]; then exec sleep 60; fi
for a in "$@"; do
    case "$a" in engine_file_path:=*) plan=${a#*:=} ;; model_file_path:=*) onnx=${a#*:=} ;; esac
done
echo "plan=$plan onnx=${onnx:-}" >> "$T/launches"
mkdir -p "$ROS_LOG_DIR/yolo"
log() { echo "$1" >> "$ROS_LOG_DIR/yolo/launch.log"; }
fail() { log "[ERROR] [launch_ros.actions.load_composable_nodes]: Failed to load node 'tensor_rt' of type"; exec sleep 60; }
[[ -n "${BAD_ARGUMENT:-}" ]] && exit 1
[[ -n "${HANG:-}" ]] && exec sleep 60
if [[ -n "${CRASH:-}" ]]; then
    log '[ERROR] [component_container_mt-1]: process has died [pid 1, exit code -11'; exit 1
fi
if [[ -e "$plan" ]]; then
    [[ -z "${GPU_FAULT:-}" ]] && cmp -s "$plan" "$T/good" || fail
else
    [[ -n "$onnx" && -z "${GPU_FAULT:-}" ]] || fail
    echo "[TensorRTNode] Serialized engine size: $(stat -c %s "$T/good")" >> "$ROS_LOG_DIR/node.log"
    if [[ -n "${POWER_CUT:-}" ]]; then head -c 50 "$T/good" > "$plan"; exec sleep 60; fi
    if [[ -n "${DISK_FULL:-}" ]]; then head -c 50 "$T/good" > "$plan"; else cp "$T/good" "$plan"; fi
fi
log "[INFO] [launch_ros.actions.load_composable_nodes]: Loaded node '/tensor_rt' in container"
exec sleep 60
'''


class EnginePlan(unittest.TestCase):
    def setUp(self):
        temporary = tempfile.TemporaryDirectory()
        self.addCleanup(temporary.cleanup)
        self.root = Path(temporary.name)
        (self.root / 'bin').mkdir()
        (self.root / 'good').write_bytes(PLAN)
        (self.root / 'boot_id').write_text('first boot\n')
        self.plan = self.root / 'model.plan'
        self.marker = self.root / 'model.plan.sha256'
        self.building = self.root / 'model.plan.building'
        self.rejected = self.root / 'model.plan.rejected'
        self.onnx = self.root / 'model.onnx'
        self.onnx.write_text('onnx')
        for name, body in (('ros2', ROS2), ('cuda-probe', '#!/bin/bash\necho ok\n')):
            path = self.root / 'bin' / name
            path.write_text(body)
            path.chmod(0o755)
        script = (SOURCE / 'thornbots-launch.sh').read_text()
        for old, new in (('/opt/thornbots-startup/cuda-probe', f'{self.root}/bin/cuda-probe'),
                         ('/opt/thornbots-startup/engine-plan.sh', f'{SOURCE}/engine-plan.sh'),
                         ('source /opt/ros/jazzy/setup.bash', ':'),
                         ('source /workspaces/ros2_ws/install/setup.bash', ':')):
            script = script.replace(old, new)
        self.script = self.root / 'launch.sh'
        self.script.write_text(script)
        self.runs = 0

    def start(self, until=None, **env):
        self.runs += 1
        process = subprocess.Popen(
            ['bash', str(self.script)], stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True,
            env={'PATH': f'{self.root}/bin:' + os.environ['PATH'], 'T': str(self.root),
                 'USE_WS_OVERLAY': 'false', 'ENABLE_BAG': 'false', 'THORNBOTS_FOXGLOVE': 'false',
                 'ENGINE_PATH': str(self.plan), 'ONNX_PATH': str(self.onnx),
                 'THORNBOTS_RUN_DIR': f'{self.root}/run{self.runs}',
                 'ENGINE_BOOT_ID_FILE': f'{self.root}/boot_id', **env})
        deadline = time.monotonic() + 20
        while until and not until() and process.poll() is None and time.monotonic() < deadline:
            time.sleep(0.05)
        if until:
            process.send_signal(signal.SIGTERM)
        self.output = process.communicate(timeout=30)[0]
        return process.returncode

    def launches(self):
        path = self.root / 'launches'
        return path.read_text().splitlines() if path.exists() else []

    def assert_complete(self):
        self.assertEqual(self.plan.read_bytes(), PLAN, self.output)
        self.assertEqual(self.marker.read_text().strip(), hashlib.sha256(PLAN).hexdigest())
        self.assertFalse(self.building.exists())

    def test_build_is_kept_only_once_loaded_and_then_reused(self):
        self.assertEqual(self.start(self.marker.exists), 0, self.output)
        self.assert_complete()
        self.assertEqual(self.start(lambda: len(self.launches()) == 2), 0, self.output)
        self.assertEqual(self.launches(), [f'plan={self.building} onnx={self.onnx}',
                                           f'plan={self.plan} onnx='])

    def test_log_pairs_the_model_with_its_settings_and_panel_size(self):
        config = self.root / 'share/roi_depth_query/config'
        config.mkdir(parents=True)
        (config / 'armor_geometry.yaml').write_text(
            '/**:\n  ros__parameters:\n    plate.light_bar_spacing_m: 0.131  # width\n'
            '    plate.light_bar_length_m: 0.055\n')
        self.plan.write_bytes(PLAN)
        self.start(self.marker.exists, PREFIX=str(self.root), CONFIDENCE_THRESHOLD='0.3',
                   NETWORK_IMAGE_WIDTH='960', NETWORK_IMAGE_HEIGHT='544')
        self.assertIn(f'[thornbots] vision: model={self.plan} input=960x544 confidence=0.3 '
                      'panel_m: spacing=0.131 length=0.055\n', self.output)
        self.start(lambda: len(self.launches()) == 2, YOLO_LAUNCH_ARGS='confidence_threshold:=0.2')
        self.assertIn('confidence=0.35 panel_m: unknown (YOLO_LAUNCH_ARGS may override: '
                      'confidence_threshold:=0.2)', self.output)

    def test_interrupted_build_is_never_reused(self):
        self.start(lambda: self.building.exists() and self.building.stat().st_size, POWER_CUT='1')
        self.assertFalse(self.plan.exists())
        self.assertEqual(self.start(self.marker.exists), 0, self.output)
        self.assert_complete()

    def test_short_write_is_not_kept(self):
        # Nothing on disk changes when a plan is refused, so let the 1 s poll pass.
        self.start(lambda: self.building.exists() and time.sleep(3) is None, DISK_FULL='1')
        self.assertIn('engine plan not saved', self.output)
        self.assertFalse(self.plan.exists() or self.marker.exists())

    def test_empty_plan_is_rebuilt(self):
        self.plan.touch()
        self.assertEqual(self.start(self.marker.exists), 0, self.output)
        self.assert_complete()

    def test_truncated_plan_is_moved_aside_then_rebuilt(self):
        for env in ({}, {'CRASH': '1'}):
            with self.subTest(env=env):
                self.marker.unlink(missing_ok=True)
                self.plan.write_bytes(PLAN[:50])
                self.assertEqual(self.start(**env), 1, self.output)
                self.assertFalse(self.plan.exists())
                self.assertEqual(self.rejected.read_bytes(), PLAN[:50])
                self.assertEqual(self.start(self.marker.exists), 0, self.output)
                self.assert_complete()

    def test_existing_good_plan_is_marked_without_a_rebuild(self):
        self.plan.write_bytes(PLAN)
        self.assertEqual(self.start(self.marker.exists), 0, self.output)
        self.assert_complete()
        self.assertEqual(self.launches(), [f'plan={self.plan} onnx='])

    def test_plan_that_changed_after_it_loaded_is_rebuilt(self):
        self.marker.write_text(hashlib.sha256(PLAN).hexdigest())
        self.plan.write_bytes(bytes(len(PLAN)))
        self.assertEqual(self.start(lambda: self.plan.exists() and self.marker.exists()
                                    and self.rejected.exists()), 0, self.output)
        self.assert_complete()

    def test_one_failure_does_not_cost_a_plan_that_loaded_before(self):
        self.plan.write_bytes(PLAN)
        self.marker.write_text(hashlib.sha256(PLAN).hexdigest())
        self.assertEqual(self.start(GPU_FAULT='1'), 1, self.output)
        self.assertEqual(self.plan.read_bytes(), PLAN)
        self.assertEqual(self.start(self.marker.exists), 0, self.output)
        self.assert_complete()
        self.start(GPU_FAULT='1')
        self.start(GPU_FAULT='1')
        self.assertTrue(self.rejected.exists())

    def test_unrelated_launch_failure_keeps_an_unverified_plan(self):
        self.plan.write_bytes(PLAN)
        self.assertEqual(self.start(BAD_ARGUMENT='1'), 1, self.output)
        self.assertEqual(self.plan.read_bytes(), PLAN)

    def test_unusable_plan_without_an_onnx_fails(self):
        self.onnx.unlink()
        self.plan.touch()
        self.assertEqual(self.start(), 1)
        self.assertIn('no ONNX', self.output)
        self.assertEqual(self.launches(), [])
        self.plan.write_bytes(PLAN[:50])
        self.assertEqual(self.start(), 1)
        self.assertIn('no ONNX', self.output)
        self.assertTrue(self.plan.exists())

    def hang(self, seconds, **env):
        until = time.monotonic() + seconds
        return self.start(lambda: time.monotonic() > until, HANG='1', **env)

    def test_hung_load_restarts_once_a_boot_and_keeps_the_plan(self):
        self.plan.write_bytes(PLAN)
        self.marker.write_text(hashlib.sha256(PLAN).hexdigest())
        self.assertEqual(self.hang(15, ENGINE_LOAD_TIMEOUT_S='2'), 2, self.output)
        self.assert_complete()
        self.assertEqual(self.hang(5, ENGINE_LOAD_TIMEOUT_S='2'), 0, self.output)
        self.assertIn('running without detections', self.output)
        self.assert_complete()
        self.assertFalse(self.rejected.exists())
        (self.root / 'boot_id').write_text('second boot\n')
        self.assertEqual(self.hang(15, ENGINE_LOAD_TIMEOUT_S='2'), 2, self.output)

    def test_hung_load_keeps_an_unverified_plan(self):
        self.plan.write_bytes(PLAN)
        self.assertEqual(self.hang(15, ENGINE_LOAD_TIMEOUT_S='2'), 2, self.output)
        self.assertEqual(self.plan.read_bytes(), PLAN)
        self.assertFalse(self.rejected.exists())

    def test_build_has_no_limit_unless_configured(self):
        self.assertEqual(self.hang(5, ENGINE_LOAD_TIMEOUT_S='1'), 0, self.output)
        self.assertEqual(self.hang(15, ENGINE_BUILD_TIMEOUT_S='2'), 2, self.output)


if __name__ == '__main__':
    unittest.main()
