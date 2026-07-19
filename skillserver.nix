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
  version = "0.4.0";

  platforms = {
    x86_64-linux = {
      rid = "linux-x64";
      sha256 = "c9a661d9a1afd93718009c77a8d763f7ed332cf2273cebf826e330b9f6e69e98";
    };
    aarch64-linux = {
      rid = "linux-arm64";
      sha256 = "6a626bc5b5e22d190d2304e00557e6b7734d563a980ea532c995ec4f878103fa";
    };
    aarch64-darwin = {
      rid = "osx-arm64";
      sha256 = "188746a539b701346970fe8682c7416dcd0daa3154ca2b62591b4b717285f5cf";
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
