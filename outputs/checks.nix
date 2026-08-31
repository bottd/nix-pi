_: {
  perSystem = { pkgs, ... }: {
    checks.escpos-bridge = pkgs.runCommand "escpos-bridge-test"
      { nativeBuildInputs = [ pkgs.python3 ]; } ''
      export ESCPOS_BRIDGE_SOURCE=${../modules/escpos-bridge.py}
      python3 ${../modules/escpos-bridge-test.py}
      touch $out
    '';
  };
}
