{ lib
, stdenv
, fetchurl
, autoPatchelfHook
, makeWrapper
, icu
, openssl
, zlib
, libunwind
, krb5
}:

let
  version = "0.3.1";

  platforms = {
    x86_64-linux = {
      rid = "linux-x64";
      sha256 = "28ef16f228dea84219b9ebcbf57f239840f5ba2086f535c320dbe6eaafd553e1";
    };
    aarch64-linux = {
      rid = "linux-arm64";
      sha256 = "b6cfacb5f4e04c134da12f4a3adfb77cc0b6b258c97e5bde4d2af443f7380071";
    };
    aarch64-darwin = {
      rid = "osx-arm64";
      sha256 = "17486f7915d16dd6608da818abae8cba81939667cdd434f7ccc3232c95d46d5a";
    };
  };

  plat = platforms.${stdenv.hostPlatform.system}
    or (throw "skillserver: no upstream release published for ${stdenv.hostPlatform.system}");

  src = fetchurl {
    url = "https://github.com/netclaw-dev/skill-server/releases/download/${version}/skillserver-${version}-${plat.rid}.tar.gz";
    inherit (plat) sha256;
  };

  # Same dlopen()-not-DT_NEEDED situation as netclaw/netclawd - see package.nix.
  runtimeLibs = [ icu openssl zlib libunwind krb5 ];

in
stdenv.mkDerivation {
  pname = "skillserver";
  inherit version;

  dontUnpack = true;
  dontConfigure = true;
  dontBuild = true;

  # Single-file .NET publish trailer - see package.nix for why stripping corrupts it.
  dontStrip = true;

  nativeBuildInputs = lib.optionals stdenv.isLinux [ autoPatchelfHook makeWrapper ];
  buildInputs = lib.optionals stdenv.isLinux ([ stdenv.cc.cc.lib ] ++ runtimeLibs);

  installPhase = ''
    runHook preInstall

    mkdir -p $out/lib/skillserver $out/bin

    tar -xzf ${src} -C $out/lib/skillserver
    chmod +x $out/lib/skillserver/skillserver

    ${lib.optionalString stdenv.isDarwin ''
      ln -s $out/lib/skillserver/skillserver $out/bin/skillserver
    ''}

    runHook postInstall
  '';

  postFixup = lib.optionalString stdenv.isLinux ''
    makeWrapper $out/lib/skillserver/skillserver $out/bin/skillserver \
      --prefix LD_LIBRARY_PATH : ${lib.makeLibraryPath runtimeLibs}
  '';

  meta = with lib; {
    description = "Self-hosted, content-addressed skill registry server for netclaw";
    homepage = "https://netclaw.dev";
    downloadPage = "https://github.com/netclaw-dev/skill-server/releases";
    platforms = builtins.attrNames platforms;
    mainProgram = "skillserver";
  };
}
