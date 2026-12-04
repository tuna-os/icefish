# Boot the PUBLISHED image, not a test build of it.
#
# install-boot.nix builds its own image from the flavor modules plus the
# NixOS test instrumentation (backdoor shell, qemu-vm.nix). That image is not
# the one CI pushes, and the instrumentation can hide defects: qemu-vm.nix
# adds virtio drivers to the initrd, so a published image without them passed
# install-boot and then stopped in emergency mode in a plain VM.
#
# This test loads `image` (the exact derivation CI pushes) into podman and
# installs it with the image's own bootc, `podman run ... IMAGE bootc install
# to-disk`, as tunaOS installer-medium/build-to-disk.sh does. Then it boots
# the disk in plain QEMU (OVMF, q35, virtio disk, no backdoor), drives the
# first-account prompt, logs in as that account on the serial console, and
# reads the greeter from the screen. Emergency mode must not appear.
{
  flavor,
  image,
  # Regex the screen must show once the image is up (greeter or login).
  expectText,
}:
{ pkgs, lib, ... }:
let
  ovmf = pkgs.OVMF.fd;
in
{
  name = "icefish-${flavor}-published-boot";
  enableOCR = true;

  nodes.installer =
    { pkgs, ... }:
    {
      virtualisation = {
        emptyDiskImages = [ 24576 ];
        # Room for the image in podman's storage.
        diskSize = 32768;
        memorySize = 4096;
        cores = 4;
        podman.enable = true;
      };
      environment.systemPackages = [ pkgs.skopeo ];
    };

  testScript = ''
    import shutil, os

    installer.start()
    installer.wait_for_unit("multi-user.target")
    # The bootc of the image, run the way tunaOS installer-medium's
    # build-to-disk.sh and the usual bootc recipe run it: `bootc` by name,
    # no PATH or HOME given. The image's OCI config has to carry both.
    installer.succeed(
      "skopeo copy --quiet oci:${image}:latest containers-storage:ghcr.io/tuna-os/icefish:${flavor} >&2",
      timeout=1800,
    )
    installer.succeed(
      "podman run --rm --privileged --pid=host -v /dev:/dev"
      " --security-opt label=type:unconfined_t"
      " ghcr.io/tuna-os/icefish:${flavor}"
      " bootc install to-disk --composefs-backend --filesystem ext4 --bootloader systemd"
      " --generic-image --wipe /dev/vdb >&2",
      timeout=1800,
    )
    installer.shutdown()

    disk = installer.state_dir / "empty0.qcow2"
    vars = installer.state_dir / "OVMF_VARS.fd"
    shutil.copy("${ovmf}/FV/OVMF_VARS.fd", vars)
    os.chmod(vars, 0o644)

    import subprocess, time, re

    # Intermittent host-side stall (issue #6): on GitHub-hosted nested KVM the
    # guest sometimes stops after "Starting Switch Root..." (or later) and
    # prints nothing more, while the same image boots on the next attempt. Each
    # attempt boots a throwaway qcow2 overlay of the installed disk, so a
    # stalled boot leaves the install untouched. A stalled attempt dumps what
    # it can (screen text, sysrq task states through the monitor) and is
    # retried; every attempt is logged so the stall rate stays visible. A
    # genuine defect (emergency mode) fails every attempt and still fails.
    attempts = 3
    target = None
    booted = None

    def boot(n):
      overlay = installer.state_dir / f"boot{n}.qcow2"
      subprocess.run(
        ["${pkgs.qemu_kvm}/bin/qemu-img", "create", "-q", "-f", "qcow2",
         "-b", str(disk), "-F", "qcow2", str(overlay)],
        check=True,
      )
      vars_n = installer.state_dir / f"OVMF_VARS{n}.fd"
      shutil.copy(vars, vars_n)
      os.chmod(vars_n, 0o644)
      m = create_machine(
        "${pkgs.qemu_kvm}/bin/qemu-system-x86_64"
        " -machine q35,accel=kvm:tcg -cpu max -m 4096 -smp 4"
        " -drive if=pflash,format=raw,readonly=on,file=${ovmf}/FV/OVMF_CODE.fd"
        f" -drive if=pflash,format=raw,file={vars_n}"
        f" -drive file={overlay},format=qcow2,if=virtio"
        " -vga none -device virtio-gpu-pci"
        " -nic user,model=virtio-net-pci",
        name=f"published{n}",
      )
      m.start(allow_reboot=False)
      return m

    # The driver does not stop a create_machine VM at cleanup: without the
    # crash() below the builder waits on it forever, pass or fail.
    try:
      with subtest("Published ${flavor} image boots, not to emergency mode"):
        # systemd's status lines and the serial getty's banner reach the
        # serial console. Both mean the initrd found and switched to the
        # root; emergency mode (the missing-virtio failure) prints neither.
        # The login prompt itself has no newline, and the driver reads the
        # console by line, so match the banner line above it.
        for n in range(1, attempts + 1):
          target = boot(n)
          try:
            target.wait_for_console_text(r"Welcome to Icefish .* - ttyS0", timeout=300)
            print(f"=== boot attempt {n}/{attempts}: reached the login banner")
            break
          except Exception:
            print(f"=== boot attempt {n}/{attempts}: no login banner in 300 s")
            try:
              print("=== screen text\n" + target.get_screen_text())
              # Task states of a stalled guest (sysrq t, w) via the monitor.
              for key in ("alt-sysrq-t", "alt-sysrq-w"):
                target.send_monitor_command(f"sendkey {key}")
                time.sleep(3)
            except Exception as e:
              print(f"=== could not collect diagnostics: {e}")
            target.crash()
            if n == attempts:
              raise

      with subtest("First boot asks for an account on screen and creates it"):
        try:
          target.wait_for_text(r"(?i)user ?name", timeout=300)
        except Exception:
          print("=== screen text when the prompt did not appear\n" + target.get_screen_text())
          raise
        target.screenshot("published-${flavor}-firstboot")
        target.send_chars("tester\n")
        time.sleep(2)
        target.send_chars("Icefish-pw-1\n")
        time.sleep(2)
        target.send_chars("Icefish-pw-1\n")

      with subtest("The new account logs in and is an administrator"):
        # Log in on the serial getty with the account just made.
        target.send_console("\n")
        time.sleep(3)
        target.send_console("tester\n")
        time.sleep(3)
        target.send_console("Icefish-pw-1\n")
        time.sleep(5)
        # The marker is computed in the guest, so the echoed command line
        # cannot match: it prints only if the shell runs as tester in wheel.
        target.send_console(
          "[ \"$(id -un)\" = tester ] && id -nG | tr ' ' '\\n' | grep -qx wheel"
          " && echo ICEFISH-ADMIN-$((40 + 2))\n")
        target.wait_for_console_text(r"ICEFISH-ADMIN-42", timeout=120)

      if "${flavor}" != "base":
        with subtest("Published ${flavor} image shows its greeter"):
          # OCR of a greeter is noisy: one read missed the clock that the
          # next read finds (runs 46825650871, 46831222265). Read until the
          # expected text appears; then check that read for failure text.
          # First let the first-boot prompt's tty1 give way to the greeter:
          # its "Username:" would match the expected text too.
          time.sleep(45)
          # One OCR read per try, not wait_for_text: its multi-variant OCR
          # hung for 56 minutes on niri's near-blank software-GL screen (PR #5
          # run 46883952058) and left tesseract running.
          deadline = time.time() + 180
          while True:
            text = target.get_screen_text()
            if re.search(r"${expectText}", text) or time.time() > deadline:
              break
            time.sleep(10)
          target.screenshot("published-${flavor}")
          print("=== screen text\n" + text)
          t.assertRegex(text, r"${expectText}")
          for bad in ("emergency mode", "Timed out waiting", "Cannot open access to console", "Username: "):
            t.assertNotIn(bad, text)
    finally:
      if target is not None:
        target.crash()
  '';
}
