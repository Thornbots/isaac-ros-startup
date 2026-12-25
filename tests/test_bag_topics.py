"""Run thornbots-launch.sh's recorder block with a fake ros2 and check its arguments."""
import os
from pathlib import Path
import subprocess
import sys
import tempfile

script = (Path(sys.argv[1]) / 'thornbots-launch.sh').read_text()
block = script[script.index('bag_topics=('):script.index('# docker stop sends SIGTERM')]

with tempfile.TemporaryDirectory() as tmp:
    ros2 = Path(tmp) / 'ros2'
    ros2.write_text('#!/bin/bash\nprintf "%s\\n" "$@" > "$RUN_DIR/args"\n')
    ros2.chmod(0o755)

    def topics(**env):
        args = Path(tmp) / 'args'
        args.unlink(missing_ok=True)
        subprocess.run(['bash', '-uo', 'pipefail', '-c', 'boot() { :; }\n' + block + 'wait\n'],
                       env=dict(os.environ, PATH=f'{tmp}:' + os.environ['PATH'], RUN_DIR=tmp, **env),
                       check=True)
        if not args.exists():
            return None
        words = args.read_text().split()
        return words[words.index('--topics') + 1:]

    detector = {'/cv/armor_keypoints', '/detections_output'}
    recorded = topics(ENABLE_BAG='true', YOLO_DECODER='yolo26', video_pid='')
    assert detector <= set(recorded), recorded
    assert len(recorded) == len(set(recorded)), recorded
    assert all(t.startswith('/') for t in recorded), recorded
    assert '/color/image_raw/compressed' not in recorded, recorded
    assert '/color/image_raw/compressed' in topics(ENABLE_BAG='true', video_pid='1')
    assert topics(ENABLE_BAG='false', video_pid='') is None
print('ok')
