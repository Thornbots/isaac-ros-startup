from pathlib import Path
import subprocess
import tempfile
import unittest

SCRIPT = (Path(__file__).resolve().parents[1] / 'thornbots-launch.sh').read_text()
DDS = SCRIPT[SCRIPT.index('case "${THORNBOTS_REMOTE_DDS'):SCRIPT.index('boot "remote DDS')]
LOCAL = SCRIPT[SCRIPT.index('if [[ "$THORNBOTS_REMOTE_DDS" == false ]]'):SCRIPT.index('boot "DDS profile')]
FOXGLOVE = SCRIPT[SCRIPT.index('foxglove="${'):SCRIPT.index('if [[ "${foxglove,,}"')]


def run(snippet, *assignments):
    env = ['env', '-i', 'PATH=/usr/bin:/bin', *assignments]
    out = subprocess.run(
        [*env, 'bash', '-c', snippet + '\nprintf "%s|%s|%s" "${THORNBOTS_REMOTE_DDS-}" '
         '"${FASTRTPS_DEFAULT_PROFILES_FILE-unset}" "${ROS_AUTOMATIC_DISCOVERY_RANGE-unset}"'],
        capture_output=True, text=True, check=True)
    return out.stdout


def stack_env(prefix, *assignments):
    return run(f'{DDS}\nthornbots_pkg_prefix={prefix}\n{LOCAL}', *assignments)


class StartupSwitchTest(unittest.TestCase):
    def test_remote_dds_is_off_by_default_and_ignores_the_baked_profile(self):
        stale = 'FASTRTPS_DEFAULT_PROFILES_FILE=/etc/fastdds/profile.xml'
        self.assertEqual(run(DDS, stale), 'false|unset|LOCALHOST')
        self.assertEqual(run(DDS, stale, 'THORNBOTS_REMOTE_DDS=false'), 'false|unset|LOCALHOST')
        self.assertEqual(run(DDS, stale, 'THORNBOTS_REMOTE_DDS=bogus'), 'false|unset|LOCALHOST')

    def test_remote_dds_on_restores_the_peer_profile(self):
        for value in ('true', '1', 'TRUE'):
            self.assertEqual(
                run(DDS, 'ROS_AUTOMATIC_DISCOVERY_RANGE=LOCALHOST', f'THORNBOTS_REMOTE_DDS={value}'),
                'true|/etc/fastdds/profile.xml|unset')

    def test_remote_dds_off_uses_the_package_loopback_profile_without_the_range(self):
        with tempfile.TemporaryDirectory() as prefix:
            profile = Path(prefix, 'share/thornbots_pkg/config/fastdds_local.xml')
            profile.parent.mkdir(parents=True)
            profile.write_text('<dds/>')
            for extra in ((), ('THORNBOTS_REMOTE_DDS=false',), ('THORNBOTS_REMOTE_DDS=bogus',),
                          ('ROS_AUTOMATIC_DISCOVERY_RANGE=LOCALHOST',),
                          ('FASTRTPS_DEFAULT_PROFILES_FILE=/etc/fastdds/profile.xml',)):
                self.assertEqual(stack_env(prefix, *extra), f'false|{profile}|unset', extra)

    def test_only_the_camera_launch_gets_the_camera_profile(self):
        probe = (DDS + '\nthornbots_pkg_prefix="$PKG"\n' + LOCAL
                 + '\nexec printf "%s|%s" "$FASTRTPS_DEFAULT_PROFILES_FILE" "${yolo_env[*]}"')
        with tempfile.TemporaryDirectory() as prefix:
            local = Path(prefix, 'share/thornbots_pkg/config/fastdds_local.xml')
            camera = local.with_name('fastdds_local_camera.xml')
            local.parent.mkdir(parents=True)
            local.write_text('<dds/>')
            self.assertEqual(run(probe, f'PKG={prefix}'), f'{local}|')
            camera.write_text('<dds/>')
            self.assertEqual(run(probe, f'PKG={prefix}'),
                             f'{local}|FASTRTPS_DEFAULT_PROFILES_FILE={camera}')
            self.assertEqual(run(probe, f'PKG={prefix}', 'THORNBOTS_REMOTE_DDS=true'),
                             '/etc/fastdds/profile.xml|')
        self.assertIn('setsid env --default-signal=INT "${yolo_env[@]}" ros2 launch '
                      'realsense_yolov8_nitros_bridge', SCRIPT)

    def test_remote_dds_off_without_the_profile_keeps_the_localhost_range(self):
        with tempfile.TemporaryDirectory() as prefix:
            stale = 'FASTRTPS_DEFAULT_PROFILES_FILE=/etc/fastdds/profile.xml'
            self.assertEqual(stack_env(prefix, stale), 'false|unset|LOCALHOST')
            Path(prefix, 'share/thornbots_pkg/config/fastdds_local.xml').mkdir(parents=True)
            self.assertEqual(stack_env(prefix, stale), 'false|unset|LOCALHOST')
        self.assertEqual(stack_env(''), 'false|unset|LOCALHOST')

    def test_remote_dds_on_is_unchanged_by_the_package_profile(self):
        with tempfile.TemporaryDirectory() as prefix:
            profile = Path(prefix, 'share/thornbots_pkg/config/fastdds_local.xml')
            profile.parent.mkdir(parents=True)
            profile.write_text('<dds/>')
            for value in ('true', '1', 'TRUE', 'True'):
                self.assertEqual(
                    stack_env(prefix, 'ROS_AUTOMATIC_DISCOVERY_RANGE=LOCALHOST',
                              f'THORNBOTS_REMOTE_DDS={value}'),
                    'true|/etc/fastdds/profile.xml|unset')

    def test_a_profile_is_never_combined_with_the_localhost_range(self):
        with tempfile.TemporaryDirectory() as prefix:
            with_file = Path(prefix, 'with')
            profile = with_file / 'share/thornbots_pkg/config/fastdds_local.xml'
            profile.parent.mkdir(parents=True)
            profile.write_text('<dds/>')
            for pkg in (with_file, Path(prefix, 'without')):
                for value in ('', 'false', 'true', '1', 'no'):
                    _, profile_set, range_set = stack_env(
                        pkg, 'ROS_AUTOMATIC_DISCOVERY_RANGE=LOCALHOST',
                        'FASTRTPS_DEFAULT_PROFILES_FILE=/etc/fastdds/profile.xml',
                        f'THORNBOTS_REMOTE_DDS={value}').split('|')
                    self.assertFalse(profile_set != 'unset' and range_set == 'LOCALHOST', (pkg, value))

    def test_auto_launch_keeps_the_environment_it_always_had(self):
        # With remote_dds:=true in AUTO_LAUNCH_ARGS the default profile must be the image's.
        probe = (DDS + '\nthornbots_pkg_prefix="$PKG"\n' + LOCAL
                 + '\nexec env "${auto_env[@]}" bash -c \'printf "%s|%s|%s" "$THORNBOTS_REMOTE_DDS" '
                 '"${FASTRTPS_DEFAULT_PROFILES_FILE-unset}" "${ROS_AUTOMATIC_DISCOVERY_RANGE-unset}"\'')
        with tempfile.TemporaryDirectory() as prefix:
            profile = Path(prefix, 'share/thornbots_pkg/config/fastdds_local.xml')
            profile.parent.mkdir(parents=True)
            profile.write_text('<dds/>')
            for pkg in (prefix, '/nonexistent'):
                self.assertEqual(run(probe, f'PKG={pkg}'), 'false|unset|LOCALHOST')
                self.assertEqual(run(probe, f'PKG={pkg}', 'THORNBOTS_REMOTE_DDS=true'),
                                 'true|/etc/fastdds/profile.xml|unset')
        self.assertIn('setsid env --default-signal=INT "${auto_env[@]}" ros2 launch thornbots_pkg '
                      'auto.launch.py', SCRIPT)

    def test_profile_is_chosen_before_any_ros_process_starts(self):
        first_process = min(SCRIPT.index(cmd) for cmd in ('ros2 launch', 'ros2 run', 'ros2 bag'))
        self.assertLess(SCRIPT.index(LOCAL), first_process)
        self.assertLess(SCRIPT.index('thornbots_pkg_prefix=$(ros2 pkg prefix thornbots_pkg)'),
                        SCRIPT.index(LOCAL))

    def test_foxglove_is_on_by_default_and_old_env_is_honoured(self):
        probe = FOXGLOVE + '\nprintf "%s" "$foxglove"; printf "|"'
        self.assertTrue(run(probe).startswith('true|'))
        self.assertTrue(run(probe, 'ENABLE_FOXGLOVE=false').startswith('false|'))
        self.assertTrue(run(probe, 'ENABLE_FOXGLOVE=false', 'THORNBOTS_FOXGLOVE=true').startswith('true|'))
        self.assertTrue(run(probe, 'THORNBOTS_FOXGLOVE=false').startswith('false|'))


if __name__ == '__main__':
    unittest.main()
