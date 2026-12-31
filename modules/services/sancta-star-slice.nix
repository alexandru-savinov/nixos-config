{ ... }:

{
  # A user-level slice for star jobs and ad-hoc shells on star data. The jobs
  # run as the session user, so they enter it without root:
  #   systemd-run --user --scope --slice=star.slice -- <command>
  # The slice caps memory with no swap, so a runaway job is killed inside the
  # slice (a cgroup-local OOM) instead of starving the session or the host. A
  # killed worker resumes from its checkpoints. The CPU weight only ranks these
  # jobs below the same user's other units, not below system services. There is
  # no IO weight: user@.service does not delegate the io controller.
  #
  # Only a new user unit: switching to this generation restarts no system unit
  # and does not touch running scopes. The slice exists for a user manager after
  # its next daemon-reload or re-exec.
  systemd.user.slices.star = {
    description = "Star jobs (capped memory, no swap, low CPU weight)";
    sliceConfig = {
      MemoryHigh = "3G";
      MemoryMax = "4G";
      MemorySwapMax = "0";
      CPUWeight = 20;
    };
  };
}
