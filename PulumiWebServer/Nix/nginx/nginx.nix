{
  lib,
  config,
  ...
}: let
  stagingServer = "https://acme-staging-v02.api.letsencrypt.org/directory";
  # The certificates which would be ordered from a server other than staging.
  productionCertificates = lib.attrNames (lib.filterAttrs (_: cert: cert.server != stagingServer) config.security.acme.certs);
in {
  options = {
    services.nginx-config = {
      domain = lib.mkOption {
        type = lib.types.str;
        example = "example.com";
        description = lib.mdDoc "Domain to configure";
      };
      webrootSubdomain = lib.mkOption {
        type = lib.types.str;
        default = "www";
        description = lib.mdDoc "Global redirect";
      };
      email = lib.mkOption {
        type = lib.types.str;
        example = "admin@example.com";
        description = lib.mdDoc "Email address to use when registering with Let's Encrypt";
      };
      staging = lib.mkOption {
        type = lib.types.bool;
        default = true;
        description = lib.mdDoc ''
          Whether to use the staging Let's Encrypt instance. A server which isn't live always does,
          since until DNS points at it every attempt fails, and repeated failures hit Let's
          Encrypt's rate limits.
        '';
      };
      website = lib.mkOption {
        type = lib.types.package;
        description = lib.mdDoc "The built static site to serve at the root of the domain";
      };
    };
  };

  config = {
    security.acme.acceptTerms = true;
    security.acme.defaults.email = config.services.nginx-config.email;
    # Every certificate, including those which the services' virtual hosts ask for.
    security.acme.defaults.server =
      if config.services.nginx-config.staging || config.services.deployment.stage != "live"
      then stagingServer
      else "https://acme-v02.api.letsencrypt.org/directory";
    # A certificate can name a server of its own, which the default doesn't override.
    assertions = lib.optional (config.services.deployment.stage != "live") {
      assertion = productionCertificates == [];
      message = "services.deployment.stage: a server which isn't live orders only staging certificates, but these name another server: ${toString productionCertificates}";
    };

    networking.firewall.allowedTCPPorts = [
      80 # required for the ACME challenge
      443
    ];

    users.users."nginx".extraGroups = [config.users.groups.keys.name];

    system.activationScripts = {
      create-website = ''
        mkdir -p /preserve/www
        ln -sfn ${config.services.nginx-config.website} /preserve/www/html
      '';
    };

    services.nginx = {
      enable = true;
      recommendedTlsSettings = true;
      recommendedOptimisation = true;
      recommendedGzipSettings = true;
      recommendedProxySettings = true;

      # For Prometheus exporter
      statusPage = true;

      virtualHosts."${config.services.nginx-config.domain}" = {
        globalRedirect = "${config.services.nginx-config.webrootSubdomain}.${config.services.nginx-config.domain}";
        addSSL = true;
        enableACME = true;
        root = "/preserve/www/html";
      };

      virtualHosts."${config.services.nginx-config.webrootSubdomain}.${config.services.nginx-config.domain}" = {
        addSSL = true;
        enableACME = true;
        root = "/preserve/www/html";
        extraConfig = ''
          location ~* \.(?:ico|css|js|gif|jpe?g|png|woff2)$ {
              expires 30d;
              add_header Pragma public;
              add_header Cache-Control "public";
          }
        '';
      };
    };
  };
}
