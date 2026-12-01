{ pkgs }:
# Use the guest from the ordinary vfio-user migration experiment.
import ../qemu-vfio-user-migration/guest.nix { inherit pkgs; }
