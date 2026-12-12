# Shared defaults for isolated NixOS service VMs. Import real production modules
# in each scenario; never import hardware-configuration.nix, live disks,
# external endpoints, credentials or the auto-deployment service.
{ production }:
{
  qemu.forceAccel = true;
  globalTimeout = 900;

  defaults = {
    boot.kernelPackages = production.boot.kernelPackages;
    system.stateVersion = production.system.stateVersion;
    virtualisation = {
      cores = 2;
      memorySize = 4096;
      diskSize = 12288;
    };
  };
}
