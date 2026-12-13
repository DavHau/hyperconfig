# Pinned third-party apps for hyper.headwindMdm.apps (./server.nix):
# package name -> official APK, its SHA-256 and the SHA-256 of its signing
# certificate. All checked at build time (fetch hash, apksigner, aapt2).
# Plain data, imported by machines/som/headwind-mdm.nix and ./test.nix.
#
# Bumping: take versionCode/hash/signer of the repo's suggested version
# from F-Droid's signed index (https://f-droid.org/repo/index-v1.jar,
# signed by 43238d51...ccab), keep certSha256 unless the publisher
# rotated its key (Android refuses such an update anyway; a v3.1 key
# rotation also fails the build-time check until handled). A rebuild
# under the same versionName reaches phones at their next regular sync,
# not by push.
{
  # F-Droid client: signed by F-Droid's own key, fingerprint published on
  # f-droid.org (docs "Release Channels and Signing Keys").
  "org.fdroid.fdroid" = {
    name = "F-Droid";
    version = "2.0.3";
    versionCode = 2000053;
    url = "https://f-droid.org/repo/org.fdroid.fdroid_2000053.apk";
    sha256 = "dac55a0d17b1edf7e7286b48cfbd70c7c52fbb32a00af062c68830a437c47959";
    certSha256 = "43238d512c1e5eb2d6569f4a3afbf5523418b82e0a3ed1552770abb9a9c9ccab";
  };
  # Aurora Store, F-Droid's build (signed with F-Droid's repo key for this
  # app; the GitLab releases carry the developer's key 4c626157..., so the
  # two never update each other).
  "com.aurora.store" = {
    name = "Aurora Store";
    version = "4.8.4";
    versionCode = 76;
    url = "https://f-droid.org/repo/com.aurora.store_76.apk";
    sha256 = "fd9c75d90d0f4a7c132b9b4a5a2cf1992a45e03b8d8ff988b7dcfbc0db2c4d11";
    certSha256 = "5c83c7672b929955dc0a1db89a5e6ae4389e2eae7ec939956041694e5815f532";
  };
}
