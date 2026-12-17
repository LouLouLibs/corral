{
  description = "corral: OCaml microVM launcher + egress MITM proxy";

  inputs.nixpkgs.url = "github:NixOS/nixpkgs/nixos-unstable";

  # microvm.nix: declarative NixOS microVMs (cloud-hypervisor backend).
  # The guest config lives in this repo so the guest closure builds here
  # and $CORRAL_FLAKE can default to `self` — no host-config checkout
  # needed.
  inputs.microvm.url = "github:astro/microvm.nix";
  inputs.microvm.inputs.nixpkgs.follows = "nixpkgs";

  outputs = { self, nixpkgs, microvm }:
    let
      system = "x86_64-linux";
      pkgs = nixpkgs.legacyPackages.${system};

      ocamlPackages = pkgs.ocamlPackages;

      # The two executables this flake builds. Names here match what
      # gets installed into $out/bin/ (NOT the dune target names —
      # bin/main.ml's exe is "main.exe" but we install it as
      # "corral").
      # Nix package names — sublibs (mirage-crypto-rng.unix, ptime.clock.os)
      # resolve through findlib at link time and don't have separate
      # nixpkgs attrs, so we only list the parent packages here.
      ocamlDeps = with ocamlPackages; [
        yojson x509 mirage-crypto mirage-crypto-pk mirage-crypto-rng
        ptime http lwt cohttp cohttp-lwt cohttp-lwt-unix
        tls tls-lwt ca-certs domain-name
      ];
      corral = ocamlPackages.buildDunePackage {
        pname = "corral";
        # One source of truth: lib/dune reads the same file for --version.
        version = pkgs.lib.fileContents ./VERSION;
        src = ./.;
        # `corral --version-long`. The sandbox has no .git for the
        # dune rule to ask, so hand it the rev the flake was locked at.
        CORRAL_REV = self.shortRev or self.dirtyShortRev or "unknown";
        duneVersion = "3";
        # buildDunePackage defaults to out/dev/man/doc outputs (nixpkgs
        # 2026-12); the installPhase below writes only the executables
        # into $out, and Nix fails on outputs that were never created.
        outputs = [ "out" ];

        # makeWrapper: the installed launcher defaults CORRAL_FLAKE to
        # this flake's own store path, which carries the vendored guest
        # config (nixosConfigurations.corral). So a fresh install
        # boots with no env setup; `--set-default` keeps the dev override.
        nativeBuildInputs = [ pkgs.makeWrapper ];

        # Skip dune install — the executables don't declare a
        # public_name so we copy them by hand into $out/bin/.
        buildPhase = ''
          runHook preBuild
          dune build bin/main.exe bin/corral_egress_proxy.exe
          runHook postBuild
        '';

        installPhase = ''
          runHook preInstall
          mkdir -p $out/bin
          cp _build/default/bin/main.exe              $out/bin/corral
          cp _build/default/bin/corral_egress_proxy.exe   $out/bin/corral-egress-proxy

          # zsh completion. site-functions is where NixOS's
          # programs.zsh.enableCompletion picks it up from any package on
          # environment.systemPackages, so installing it here is all the
          # host has to do.
          install -Dm444 completions/_corral \
            $out/share/zsh/site-functions/_corral
          chmod +x $out/bin/corral $out/bin/corral-egress-proxy
          wrapProgram $out/bin/corral \
            --set-default CORRAL_FLAKE ${self}
          runHook postInstall
        '';

        doCheck = true;
        checkPhase = ''
          runHook preCheck
          dune runtest
          runHook postCheck
        '';

        # test/test_cli.ml spawns main.exe with a real policy file;
        # main.exe shells out to nickel (policy export) and git
        # (project-root + identity lookups). Without these on the
        # sandbox PATH, the CLI tests can't reach Validate.tools /
        # Boot.run. test_apptainer.ml runs the corral-pane client, a bash
        # script that needs jq.
        nativeCheckInputs = [ pkgs.git pkgs.nickel pkgs.jq ];

        propagatedBuildInputs = ocamlDeps;

        meta = with pkgs.lib; {
          description =
            "corral: OCaml microVM launcher + egress MITM proxy";
          license = licenses.mit;
          platforms = [ "x86_64-linux" ];
          mainProgram = "corral";
        };
      };
      # The guest closure. `mkGuest` is
      # the extension point: a site layers its own modules/overlays
      # on top of the base via `extraModules` instead of forking the guest.
      #
      # NOTE: the base guest (nix/guest/_guest.nix) still references some
      # site-supplied packages (pkgs.julia-sysimage, ...) guarded behind
      # `julia ∈ tools`; with the eval-only policy (tools = []) those paths
      # aren't forced, so the base still evaluates against stock nixpkgs.
      # Making the base fully distribution-clean is follow-up work.
      mkGuest = { extraModules ? [ ] }:
        nixpkgs.lib.nixosSystem {
          inherit system;
          specialArgs = {
            inherit microvm;
            # Break the old cross-flake cycle: the guest closure references
            # the SAME package this flake builds, not a separate input.
            corralPkg = self.packages.${system}.default;
          };
          modules = [ ./nix/guest/_guest.nix ] ++ extraModules;
        };

      # OCI image of a guest's tool set, for the Apptainer backend (#18).
      # Same tool resolution as mkGuest (site overlays via extraModules);
      # see nix/image.nix.
      #   inputs.corral.mkImage { policy = ./policy.json; extraModules = [ ... ]; }
      #   inputs.corral.mkImage { tools = [ "git" "jq" ]; }
      mkImage = import ./nix/image.nix {
        inherit (pkgs) lib;
        inherit mkGuest;
        corralPkg = self.packages.${system}.default;
      };
    in {
      packages.${system} = {
        default   = corral;
        corral = corral;
        # Egress posture indicator for the statusline. Shipped on the guest
        # PATH by the guest module; exported here so a host can drop it on
        # PATH too (it prints nothing off-VM), keeping one source of truth.
        corral-egress-status = import ./nix/guest/corral-egress-status.nix { inherit pkgs; };
        # `corral apptainer build` without a site flake (#33): the policy's
        # tools from stock nixpkgs, the policy from $CORRAL_IMAGE_POLICY_JSON
        # (so it needs --impure).
        policyImage = mkImage { };
        # Small image built by CI so the mkImage path is exercised on every PR.
        # Built from a policy, as `--print-policy` prints it (#22); the
        # agent's package is jq here only to keep the image small.
        ociImage-example = mkImage {
          name = "corral-example";
          policy = { tools = [ "git" ]; agent.package = "jq"; r.packages = [ ]; };
        };
      };

      # Raw guest module — a site imports this and supplies its own
      # microvm / corralPkg / extra modules when it wants finer control.
      nixosModules.guest = ./nix/guest/_guest.nix;

      # Host side: wrapped launcher + contract, tap pool + NAT, state dir.
      #   imports = [ inputs.corral.nixosModules.host ];
      #   services.corral = { enable = true; user = "alice"; };
      nixosModules.host = import ./nix/host.nix { inherit self; };
      nixosModules.default = self.nixosModules.host;

      # Evaluation-only check that the host module produces a valid system.
      # The toplevel's drv path is computed (forcing a full evaluation) but
      # its string context is dropped, so nothing gets built.
      checks.${system}.host-module-eval =
        let
          host = nixpkgs.lib.nixosSystem {
            inherit system;
            modules = [
              self.nixosModules.host
              {
                services.corral = { enable = true; user = "alice"; slots = 2; };
                users.users.alice = { isNormalUser = true; };
                networking.useNetworkd = true;
                boot.loader.grub.enable = false;
                fileSystems."/" = { device = "/dev/vda"; fsType = "ext4"; };
                system.stateVersion = "25.11";
              }
            ];
          };
        in
        pkgs.writeText "host-module-eval"
          (builtins.unsafeDiscardStringContext host.config.system.build.toplevel.drvPath);

      # Default base guest. `$CORRAL_FLAKE` unset → the launcher builds
      # `self#nixosConfigurations.corral.config.microvm.declaredRunner`.
      nixosConfigurations.corral = self.mkGuest { };

      # Exposed so a site can build an extended guest:
      #   inputs.corral.mkGuest { extraModules = [ ./my-site-guest.nix ]; }
      inherit mkGuest mkImage;

      devShells.${system}.default = pkgs.mkShell {
        buildInputs = (with ocamlPackages; [
          ocaml
          dune_3
          findlib
          lwt
          yojson
          # Proxy stack.
          #   3a (landed): pure Lwt + hand-parsed CONNECT.
          #   3b (in progress): MITM via ocaml-tls + x509 + per-host
          #     leaf cert generation. cohttp/cohttp-lwt-unix used for
          #     HTTP/1.1 parsing of the decrypted request.
          cohttp
          cohttp-lwt-unix
          tls
          tls-lwt
          # x509 / mirage-crypto / ca-certs are pulled in by tls but
          # we want them on the explicit dep list because Proxy_ca
          # uses them directly.
          x509
          mirage-crypto
          mirage-crypto-pk
          mirage-crypto-rng
          ca-certs
          utop
          ocaml-lsp
          ocamlformat
        ]) ++ [
          # Runtime deps the launcher shells out to. Matches the
          # installed launcher wrapper's --prefix PATH set so a
          # locally-built _build/default/bin/main.exe behaves the
          # same as the installed binary — needed for the e2e VM
          # test (test/test_e2e_vm.ml) to find virtiofsd + iproute2.
          pkgs.nickel
          pkgs.git
          pkgs.virtiofsd
          pkgs.iproute2
          # ssh-keygen mints the per-session attach keypair; ssh is what
          # `corral attach` execs. The host's launcher wrapper
          # must carry openssh for the same reason.
          pkgs.openssh
        ];
      };
    };
}
