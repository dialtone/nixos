{inputs, outputs, config, lib, pkgs, ...}:

let
  cfg = config.homelab;
in 
{

  imports = [
    ./aspm-tuning.nix
    ./samba.nix
    ./multimedia.nix
    ./home-assistant.nix
    #./dashy.nix
    #./dashboard.nix
    ./traefik.nix
    ./pebblepot.nix
    #./hermes.nix
    ./kiro-crew.nix
    ./chrome.nix
  ];
  environment = {
    systemPackages = with pkgs; [
	inputs.agenix.packages.x86_64-linux.default
    	#agenix.packages.x86_64-linux.default
    ];
  };

}
