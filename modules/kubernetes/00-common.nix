{
  flake.modules.nixos.kubernetes-common =
    {
      config,
      lib,
      ...
    }:
    let
      cfg = config.nut.kubernetes;
      oidc = cfg.apiServer.oidc;
      machineOptions =
        { lib, ... }:
        {
          options.ip = lib.mkOption {
            type = lib.types.str;
            description = "Kubernetes node address used for peer traffic.";
          };
        };
    in
    {
      options.nut.kubernetes = {
        instanceName = lib.mkOption {
          type = lib.types.str;
          default = "kubernetes";
          description = "Kubernetes cluster instance name (used for service identification).";
        };
        nodeIP = lib.mkOption {
          type = lib.types.str;
          description = "IPv6 address of this node for Kubernetes peer traffic.";
        };
        clusterCIDR = lib.mkOption {
          type = lib.types.str;
          description = "CIDR range for pod IPs.";
          default = "fd00:10:96::/48";
        };
        serviceCIDR = lib.mkOption {
          type = lib.types.str;
          description = "CIDR range for service IPs.";
          default = "fd00:10:97::/108";
        };
        domain = lib.mkOption {
          type = lib.types.str;
          description = "Domain suffix to use for hostname aliases";
          default = "k8s.internal";
        };
        controlPlane = {
          name = lib.mkOption {
            type = lib.types.nullOr lib.types.str;
            default = null;
            description = "Kubernetes control-plane node hostname.";
          };
          ip = lib.mkOption {
            type = lib.types.nullOr lib.types.str;
            default = null;
            description = "Kubernetes control-plane node address.";
          };
        };
        apiServer = {
          adminEndpoint = lib.mkOption {
            type = lib.types.str;
            default = "https://127.0.0.1:6443";
            description = "Kubernetes API endpoint written into the shared admin kubeconfig.";
          };
          certSans = lib.mkOption {
            type = lib.types.listOf lib.types.str;
            default = [ ];
            description = "Additional SANs for the Kubernetes API server certificate.";
          };
          oidc = {
            enable = lib.mkEnableOption "OIDC authentication for the Kubernetes API server";
            issuerURL = lib.mkOption {
              type = lib.types.str;
              default = "";
              description = "OIDC issuer URL trusted by the Kubernetes API server.";
            };
            clientID = lib.mkOption {
              type = lib.types.str;
              default = "";
              description = "OIDC client ID accepted by the Kubernetes API server.";
            };
            usernameClaim = lib.mkOption {
              type = lib.types.str;
              default = "sub";
              description = "OIDC claim used as the Kubernetes username.";
            };
            usernamePrefix = lib.mkOption {
              type = lib.types.str;
              default = "oidc:";
              description = "Prefix added to usernames authenticated through OIDC.";
            };
            groupsClaim = lib.mkOption {
              type = lib.types.str;
              default = "groups";
              description = "OIDC claim containing Kubernetes group memberships.";
            };
            groupsPrefix = lib.mkOption {
              type = lib.types.str;
              default = "oidc:";
              description = "Prefix added to groups authenticated through OIDC.";
            };
            signingAlgorithms = lib.mkOption {
              type = lib.types.listOf lib.types.str;
              default = [ "RS256" ];
              description = "JWT signing algorithms accepted from the OIDC issuer.";
            };
          };
        };
        nodes = lib.mkOption {
          type = lib.types.attrsOf (lib.types.submodule machineOptions);
          default = { };
          description = "All Kubernetes nodes keyed by hostname.";
        };
        etcd = {
          endpoints = lib.mkOption {
            type = lib.types.str;
            description = "Comma-separated list of etcd endpoints for kube-apiserver.";
            default = "";
          };
          initialCluster = lib.mkOption {
            type = lib.types.str;
            description = "Initial cluster configuration for etcd.";
            default = "";
          };
        };
      };
      config = {
        assertions = [
          {
            assertion = !oidc.enable || oidc.issuerURL != "";
            message = "nut.kubernetes.apiServer.oidc.issuerURL must be set when OIDC is enabled.";
          }
          {
            assertion = !oidc.enable || oidc.clientID != "";
            message = "nut.kubernetes.apiServer.oidc.clientID must be set when OIDC is enabled.";
          }
          {
            assertion = !oidc.enable || oidc.signingAlgorithms != [ ];
            message = "nut.kubernetes.apiServer.oidc.signingAlgorithms must not be empty when OIDC is enabled.";
          }
        ];

        # Let the API server reach peer kubelets by their core network names.
        networking.hosts = lib.mapAttrs' (name: node: lib.nameValuePair node.ip [ name ]) cfg.nodes;

        users.groups.kubernetes.gid = config.ids.gids.kubernetes;
        users.users.kubernetes = {
          uid = config.ids.uids.kubernetes;
          description = "Kubernetes user";
          group = "kubernetes";
          home = "/var/lib/kubernetes";
          createHome = true;
          homeMode = "755";
        };
        users.users.yadunut.extraGroups = [ "kubernetes" ];
        systemd.targets.kubernetes = {
          description = "Kubernetes";
          wantedBy = [ "multi-user.target" ];
        };

        systemd.tmpfiles.rules = [
          # Root ownership to allow subdirectories with different owners (pki, etcd)
          "d /var/lib/kubernetes 0755 root root -"
        ];
      };
    };
}
