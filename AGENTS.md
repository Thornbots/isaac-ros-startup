# isaac-ros-startup

Follow [workspace rules](../AGENTS.md).

- Read [Constraints](README.md#constraints) before changing a script or unit. Most of
  them fail only on a robot, with no error.
- Testing the service starts a container, so
  [lifecycle permissions](../AGENTS.md#containers-and-runs) apply. The CTest suite does not.
- Host helpers are C++17. Keep CUDA loaded at runtime, so installing needs no SDK.
- Before testing the clock-step watcher by hand, stop `systemd-timesyncd`; it undoes the step.
- If `ros2` in an attached shell shows too little, read the bag instead.
