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
  version = "0.28.5";

  platforms = {
    x86_64-linux = {
      rid = "linux-x64";
      cliSha256    = "f9bce4dbd11bed697bf6f7964ff87debffbb21eb3cee238a34b0eaa7a49d0e94";
      daemonSha256 = "28b87ebf71e868e56c5ca08584e79510d27862fcf16d0b488cdb270ec530468c";
    };
    aarch64-linux = {
      rid = "linux-arm64";
      cliSha256    = "9d9bd2f45c0d357f4f3096113c66f86f676fa05be0b4a6a02236bf9d1804425c";
      daemonSha256 = "62e5f2785f6687fdc8418128fbc882a90eabadce941aca811787f2913913a1a6";
    };
    aarch64-darwin = {
      rid = "osx-arm64";
      cliSha256    = "0c1007c794e154aceeadbcc19b958739cce2b4832df1e11d857bb4620ee31959";
      daemonSha256 = "87a6129f17d2f493b8af0663b68894d0abe70021efc657fc94138e4db69c5490";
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
