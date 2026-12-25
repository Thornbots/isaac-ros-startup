"""Run thornbots-launch.sh's recorder blocks with a fake ros2 and check its arguments."""
import os
from pathlib import Path
import subprocess
import sys
import tempfile

script = (Path(sys.argv[1]) / 'thornbots-launch.sh').read_text()
flags = script.index('# ENABLE_BAG and ENABLE_VIDEO')
bag = script.index('# One MCAP bag per run')
# Flags and video republisher, then the recorder; Foxglove sits between them.
block = (script[flags:script.index('# Read-only Foxglove', flags)]
         + script[bag:script.index('# docker stop sends SIGTERM', bag)])
VIDEO = '/color/image_raw/compressed'

with tempfile.TemporaryDirectory() as tmp:
    ros2 = Path(tmp) / 'ros2'
    # The republisher runs through ros2 too; keep only the recorder's arguments.
    ros2.write_text('#!/bin/bash\n[[ "$1" == bag ]] || exit 0\n'
                    'printf "%s\\n" "$@" > "$RUN_DIR/args"\n')
    ros2.chmod(0o755)
    inherited = {k: v for k, v in os.environ.items() if k not in ('ENABLE_BAG', 'ENABLE_VIDEO')}

    def record(**env):
        """Return the recorded topics, or None without a recorder, and stderr."""
        args = Path(tmp) / 'args'
        args.unlink(missing_ok=True)
        done = subprocess.run(['bash', '-uo', 'pipefail', '-c', 'boot() { :; }\n' + block + 'wait\n'],
                              env=dict(inherited, PATH=f'{tmp}:' + os.environ['PATH'], RUN_DIR=tmp, **env),
                              check=True, capture_output=True, text=True)
        if not args.exists():
            return None, done.stderr
        words = args.read_text().split()
        return words[words.index('--topics') + 1:], done.stderr

    detector = {'/cv/armor_keypoints', '/detections_output'}
    recorded, _ = record()
    assert detector <= set(recorded), recorded
    assert len(recorded) == len(set(recorded)), recorded
    assert all(t.startswith('/') for t in recorded), recorded

    for name in ('ENABLE_BAG', 'ENABLE_VIDEO'):
        for value in ('', 'true', 'True', 'TRUE', '1'):
            topics, stderr = record(**{name: value})
            assert topics and VIDEO in topics and not stderr, (name, value, topics, stderr)
        # A typo is reported and still records.
        for value in ('treu', 'yes', ' '):
            topics, stderr = record(**{name: value})
            assert topics and VIDEO in topics, (name, value, topics)
            assert f"WARNING: {name}='{value}'" in stderr, stderr
    for value in ('false', 'False', 'FALSE', '0'):
        assert record(ENABLE_BAG=value) == (None, ''), value
        topics, stderr = record(ENABLE_VIDEO=value)
        assert topics and VIDEO not in topics and not stderr, (value, topics, stderr)
print('ok')
