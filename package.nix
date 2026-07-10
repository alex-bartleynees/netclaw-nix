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
  version = "0.24.4";

  platforms = {
    x86_64-linux = {
      rid = "linux-x64";
      cliSha256    = "a6893ee85b33008477f9887cb2e60b815d17085f2b285a5bb4180c1487a02d70";
      daemonSha256 = "29820d6e3ad43e27ca91f67e39a1181398551ec29764b0c13384bfd2d08fa20e";
    };
    aarch64-linux = {
      rid = "linux-arm64";
      cliSha256    = "df63bd825e300c932a49fe9b3122abb979df98ba565db4b7e9d808e4ce870b5e";
      daemonSha256 = "012752fd55681e32ca3076640deff1712e466dc0eaeaa2fc07ea9ad91741c4d7";
    };
    aarch64-darwin = {
      rid = "osx-arm64";
      cliSha256    = "33c766ecb6095b95efc28a050f67bfa9be0e69b836d7aa0bce899d0adb28d88b";
      daemonSha256 = "a02eca6bfc0f4440a14758df2af3d000cad1ac72d49d58fb8b11061d2fbc8c17";
    };
  };

  plat = platforms.${stdenv.hostPlatform.system}
    or (throw "netclaw: no upstream release published for ${stdenv.hostPlatform.system}");

  mkAsset = { component, sha256 }: fetchurl {
    url = "https://github.com/netclaw-dev/netclaw/releases/download/${version}/${component}-${version}-${plat.rid}.tar.gz";
    inherit sha256;
  };

  cliSrc    = mkAsset { component = "netclaw";  sha256 = plat.cliSha256; };
  daemonSrc = mkAsset { component = "netclawd"; sha256 = plat.daemonSha256; };

  # icu/openssl/zlib/libunwind/krb5 are dlopen()'d at runtime by .NET's
  # globalization/crypto layers rather than declared as ELF NEEDED entries,
  # so autoPatchelfHook's dependency scan never finds them and can't add them
  # to RPATH on its own — they have to be put on LD_LIBRARY_PATH explicitly.
  runtimeLibs = [ icu openssl zlib libunwind krb5 ];

in
stdenv.mkDerivation {
  pname = "netclaw";
  inherit version;

  dontUnpack = true;
  dontConfigure = true;
  dontBuild = true;

  # netclaw/netclawd are self-contained, single-file .NET publishes: the app
  # payload is appended after the ELF's last section as a raw trailer, located
  # at runtime via a byte offset baked in at publish time. `strip`/`objcopy`
  # only understand ELF sections, so stdenv's default strip fixup silently
  # truncates/corrupts that trailer, producing "Failure processing application
  # bundle ... Arithmetic overflow while reading bundle" at runtime. The
  # upstream binaries also ship pre-stripped, so there's nothing to gain from
  # stripping them again.
  dontStrip = true;

  nativeBuildInputs = lib.optionals stdenv.isLinux [ autoPatchelfHook makeWrapper ];
  buildInputs = lib.optionals stdenv.isLinux ([ stdenv.cc.cc.lib ] ++ runtimeLibs);

  installPhase = ''
    runHook preInstall

    mkdir -p $out/lib/netclaw $out/lib/netclawd $out/bin

    extractFlat() {
      local archive="$1" dest="$2"
      local scratch; scratch=$(mktemp -d)
      tar -xzf "$archive" -C "$scratch"
      local entries; entries=$(find "$scratch" -mindepth 1 -maxdepth 1)
      local count; count=$(printf '%s\n' "$entries" | wc -l)
      if [ "$count" = 1 ] && [ -d "$entries" ]; then
        cp -r "$entries"/. "$dest"/
      else
        cp -r "$scratch"/. "$dest"/
      fi
      rm -rf "$scratch"
    }

    extractFlat ${cliSrc} $out/lib/netclaw
    extractFlat ${daemonSrc} $out/lib/netclawd

    chmod +x $out/lib/netclaw/netclaw $out/lib/netclawd/netclawd

    ${lib.optionalString stdenv.isDarwin ''
      ln -s $out/lib/netclaw/netclaw $out/bin/netclaw
      ln -s $out/lib/netclawd/netclawd $out/bin/netclawd
    ''}

    runHook postInstall
  '';

  postFixup = lib.optionalString stdenv.isLinux ''
    for prog in netclaw netclawd; do
      makeWrapper $out/lib/$prog/$prog $out/bin/$prog \
        --prefix LD_LIBRARY_PATH : ${lib.makeLibraryPath runtimeLibs}
    done
  '';

  meta = with lib; {
    description = "Self-hosted, self-contained AI operations agent (CLI + daemon), built on Akka.NET";
    homepage = "https://netclaw.dev";
    downloadPage = "https://github.com/netclaw-dev/netclaw/releases";
    platforms = builtins.attrNames platforms;
    mainProgram = "netclaw";
  };
}
