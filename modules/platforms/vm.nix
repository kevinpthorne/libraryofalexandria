{
  modulesPath,
  pkgs,
  config,
  lib,
  inputs,
  ...
}:
{
  imports = [
    ../platform.nix
    "${modulesPath}/virtualisation/vmware-image.nix"
    ../submodules/imageable.nix
    ../submodules/arm64/coredns-fix.nix
    ../submodules/arm64/etcd-fix.nix
  ];

  config = {
    libraryofalexandria.node.platform = "vmware";
    vmware.baseImageSize = 32768;

    # Prevent vmtoolsd from burning CPU polling ephemeral container/CNI interfaces
    environment.etc."vmware-tools/tools.conf".text = ''
      [guestinfo]
      ${lib.optionalString (
        config.libraryofalexandria.node.interfaces != [ ]
      ) "primary-nics=${lib.concatStringsSep "," config.libraryofalexandria.node.interfaces}"}
      exclude-nics=cilium*,lxc*,veth*,docker*,br*,flannel*,cali*,antrea-*,ovs-system,virbr*,cni*,vxlan_sys_*,genev_sys_*,gre_sys_*,stt_sys_*
    '';

    # Fix Virtualbox not finding disk
    boot.initrd.availableKernelModules = [
      "ata_piix"
      "uhci_hcd"
      "virtio_pci"
      "virtio_scsi"
      "virtio_blk"
      "sd_mod"
      "sr_mod"
    ];

    # vmImage.baseName = config.networking.hostName;
    system.builder =
      let
        baseImage = config.system.build.image;
        fileName = "${config.networking.hostName}-${config.nixpkgs.hostPlatform.system}.vmdk";
      in
      {
        # from imageable
        package = pkgs.runCommand fileName { } ''
          # pkgs.runCommand executes exactly this script, with no hidden phases.
          mkdir -p $out/${config.system.builder.outputDir}

          # Create the symlink directly
          ln -s ${baseImage} $out/${config.system.builder.outputDir}/${fileName}
        '';
        outputDir = "vmdk";
      };
  };
}
