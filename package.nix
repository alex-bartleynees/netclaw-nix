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
  version = "0.25.1";

  platforms = {
    x86_64-linux = {
      rid = "linux-x64";
      cliSha256    = "5a12238c24e2ddad704501cc0077cf240d4bd3b4d4c32f6d088010846c99b247";
      daemonSha256 = "740aab49bebf0fea3c6af0708523c4b57165a5aa898cb8193b520b6bbda36aed";
    };
    aarch64-linux = {
      rid = "linux-arm64";
      cliSha256    = "46aa7142653b22185e91485b68e9a8a1ee0cb47fcf2025db4173dbfa059a620b";
      daemonSha256 = "6e4cbb4eb339c62f3a3a824cb6fdcc5eb07542896e3541dfa692e94b3c778af0";
    };
    aarch64-darwin = {
      rid = "osx-arm64";
      cliSha256    = "6eeecb791a7ed75e21db0a8e93fa77343489acf67a57bf5cf1363f23cba03401";
      daemonSha256 = "287f743d66bab9ea6f0280dc84187eb5512410941692aad5b0b9d17af2dc58db";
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
