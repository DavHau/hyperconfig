# The phone app's unit tests that need no phone (check phone-adb-app-units): the
# port search, adb's messages and key format, the pairing's cryptography, the
# pauses between attempts. Plain JVM (kotlinc): the app's own build
# (./package.nix) compiles no tests, and its lock has no JUnit.
{ pkgs, spake2 }:
let
  main = ./app/src/main/java/com/davhau/phoneadb;
  jar =
    path: hash:
    pkgs.fetchurl {
      url = "https://repo.maven.apache.org/maven2/${path}.jar";
      inherit hash;
    };
  classpath = pkgs.lib.concatStringsSep ":" [
    (jar "junit/junit/4.13.2/junit-4.13.2" "sha256-jklbY0Rp1k+4rPo0laBly6zIoP/1XOHjEAe+TBbcV9M=")
    (jar "org/hamcrest/hamcrest-core/1.3/hamcrest-core-1.3" "sha256-Zv3vkelzk0jfeglqo4SlaF9Oh1WEzOiThqekclHE2Ok=")
    "${pkgs.kotlin}/lib/kotlin-stdlib.jar"
    "${pkgs.kotlin}/lib/kotlin-test.jar"
    "${pkgs.kotlin}/lib/kotlin-test-junit.jar"
  ];
in
pkgs.runCommand "phone-adb-app-units"
  {
    nativeBuildInputs = [
      pkgs.kotlin
      pkgs.jdk21_headless
    ];
  }
  ''
    # What the tested files name of Android; nothing here runs it.
    mkdir -p stub/android/net/ssl stub/android/security/keystore classes
    cat > stub/android/net/ssl/SSLSockets.java <<'END'
    package android.net.ssl;
    public class SSLSockets { public static byte[] exportKeyingMaterial(javax.net.ssl.SSLSocket s, String l, byte[] c, int n) { throw new Error(); } }
    END
    cat > stub/android/security/keystore/KeyProperties.java <<'END'
    package android.security.keystore;
    public class KeyProperties {
      public static final int PURPOSE_SIGN = 4, PURPOSE_DECRYPT = 2;
      public static final String KEY_ALGORITHM_RSA = "RSA", KEY_ALGORITHM_EC = "EC", DIGEST_NONE = "NONE", DIGEST_SHA256 = "SHA-256",
        DIGEST_SHA384 = "SHA-384", DIGEST_SHA512 = "SHA-512", SIGNATURE_PADDING_RSA_PKCS1 = "PKCS1", SIGNATURE_PADDING_RSA_PSS = "PSS",
        ENCRYPTION_PADDING_NONE = "NoPadding";
    }
    END
    cat > stub/android/security/keystore/KeyGenParameterSpec.java <<'END'
    package android.security.keystore;
    public class KeyGenParameterSpec implements java.security.spec.AlgorithmParameterSpec {
      public static class Builder {
        public Builder(String a, int p) {}
        public Builder setAlgorithmParameterSpec(java.security.spec.AlgorithmParameterSpec s) { return this; }
        public Builder setDigests(String... d) { return this; }
        public Builder setSignaturePaddings(String... d) { return this; }
        public Builder setEncryptionPaddings(String... d) { return this; }
        public Builder setCertificateSubject(javax.security.auth.x500.X500Principal p) { return this; }
        public Builder setCertificateSerialNumber(java.math.BigInteger n) { return this; }
        public Builder setCertificateNotBefore(java.util.Date d) { return this; }
        public Builder setCertificateNotAfter(java.util.Date d) { return this; }
        public KeyGenParameterSpec build() { return null; }
      }
    }
    END
    javac -nowarn -d classes $(find stub ${spake2} -name '*.java')
    kotlinc -nowarn -cp classes:${classpath} -d t.jar ${main}/{Adb,AdbPort,Keys,Retry}.kt ${./test}/*.kt
    java -cp t.jar:classes:${classpath} org.junit.runner.JUnitCore com.davhau.phoneadb.{Adb,AdbPort,Retry}Test | tee log
    grep -q '^OK (16 tests)' log
    # the library's own prints (./package.nix)
    ! grep -E 'PVKEY|DH\(|===>' log
    touch $out
  ''
