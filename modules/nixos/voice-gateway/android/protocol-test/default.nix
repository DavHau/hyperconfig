# The phone app's signing payloads and push decryption against the gateway
# (ProtocolTest.kt + check.py): plain JVM (kotlinc), no Android SDK.
{ pkgs }:
pkgs.runCommand "voice-unlock-protocol-test"
  {
    nativeBuildInputs = [
      pkgs.kotlin
      pkgs.jdk21_headless
      (pkgs.python3.withPackages (ps: [ ps.cryptography ]))
    ];
  }
  ''
    set -euo pipefail
    cp ${../app/src/main/java/com/davhau/voiceunlock/Protocol.kt} Protocol.kt
    cp ${./ProtocolTest.kt} ProtocolTest.kt
    kotlinc Protocol.kt ProtocolTest.kt -nowarn -include-runtime -d t.jar
    java -cp t.jar ProtocolTestKt gen > gen.json
    mkdir py && cp ${../../unlock.py} py/unlock.py
    PYTHONPATH=$PWD/py python3 ${./check.py} gen.json push.bin '{"code":"407219"}'
    got=$(java -cp t.jar ProtocolTestKt decrypt gen.json push.bin)
    [ "$got" = '{"code":"407219"}' ] || { echo "push decrypt: got $got"; exit 1; }
    echo "app side: push decrypted"
    touch $out
  ''
