{ inputs, ... }: {
  imports = [
    inputs.treefmt-nix.flakeModule
    inputs.pre-commit-hooks.flakeModule
    ./checks.nix
    ./formatters.nix
    ./hosts.nix
  ];
}
