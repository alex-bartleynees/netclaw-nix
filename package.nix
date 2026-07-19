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
  version = "0.25.0";

  platforms = {
    x86_64-linux = {
      rid = "linux-x64";
      cliSha256    = "29d778bbb4a859f7370a20b53c543338a83b83f47da4a22b47fd8dc21b9b5b06";
      daemonSha256 = "dc8f4ea2300b87b1e7c339488e25a35a9d34ec709b64969e87d31a314742a375";
    };
    aarch64-linux = {
      rid = "linux-arm64";
      cliSha256    = "2bbe7cf7476e1a9bcfc625f8437acee7eb59304deaa5676794779f4d9b8ed5e4";
      daemonSha256 = "2f27b9a9bbe300562f829bf7795bdeada8d602c79ecfc697bb6bf2181603f776";
    };
    aarch64-darwin = {
      rid = "osx-arm64";
      cliSha256    = "ecc0808bb0c41b7c41a2f9b18fd3347179196b081af15d6a2669f50bd53e5bea";
      daemonSha256 = "99464e70b4b07cbcd6b0ac43c46fd32b2a54c389ac5e5b6c7fd402c619d01e3b";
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
