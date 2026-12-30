{ config, lib, ... }:
let
  nixosModules = config.flake.modules.nixos;
  clusterInputs = config.homelab.kubernetes;

  # Keep these stable ULA addresses distinct from Tailscale's fd7a:115c:a1e0::/48.
  coreNetworkPrefix = "fd5f:97ba:c64d";
  controlPlane = "nut-gc1";
  nodes = {
    nut-gc1.nodeIp = "${coreNetworkPrefix}::1";
    nut-gc2.nodeIp = "${coreNetworkPrefix}::2";
    penguin = {
      nodeIp = "${coreNetworkPrefix}::3";
      nvidia = true;
    };
  };

  kubernetesCluster =
    { config, ... }:
    let
      coreNodes = config.nut.kubernetes.coreNetwork.nodes;
    in
    {
      nut.kubernetes = {
        instanceName = "nut-cluster";
        nodeIP = coreNodes.${config.networking.hostName}.nodeIp;
        apiServer = {
          adminEndpoint = "https://[${clusterInputs.adminAddress}]:6443";
          certSans = [ clusterInputs.adminAddress ];
          oidc = {
            enable = true;
            issuerURL = "https://idm.yadunut.dev/oauth2/openid/headlamp";
            clientID = "headlamp";
            usernameClaim = "preferred_username";
            usernamePrefix = "oidc:";
            groupsClaim = "groups";
            groupsPrefix = "oidc:";
            signingAlgorithms = [ "ES256" ];
          };
        };

        controlPlane = {
          name = controlPlane;
          ip = coreNodes.${controlPlane}.nodeIp;
        };

        coreNetwork = {
          cidr = "${coreNetworkPrefix}::/48";
          nodes = lib.mapAttrs (name: node: {
            inherit (node) nodeIp;
            publicIp = clusterInputs.publicAddresses.${name};
          }) nodes;
          links = {
            nut-gc1-nut-gc2 = {
              port = 51831;
              a.node = "nut-gc1";
              b.node = "nut-gc2";
            };
            nut-gc1-penguin = {
              port = 443;
              a.node = "nut-gc1";
              a.endpointIp = "167.253.159.47";
              b.node = "penguin";
            };
            nut-gc2-penguin = {
              port = 8443;
              a.node = "nut-gc2";
              a.endpointIp = "103.149.46.7";
              b.node = "penguin";
            };
          };
        };

        nodes = lib.mapAttrs (_name: node: { ip = node.nodeIp; }) coreNodes;
      };
    };
in
{
  # All three machines run kubelet. Only the designated control plane hosts etcd.
  configurations.nixos = lib.mapAttrs (name: node: {
    module = {
      imports =
        with nixosModules;
        [
          kubernetesCluster
          kubernetes-common
        ]
        ++ lib.optional (name == controlPlane) kubernetes-control-plane
        ++ [ kubernetes-compute ];
      nut.kubernetes = lib.optionalAttrs (node.nvidia or false) {
        nvidia.enable = true;
      };
    };
  }) nodes;
}
