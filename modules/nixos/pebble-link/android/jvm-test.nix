# The phone app's unit tests that need no Android (check pebble-link-app-units): whose app an update is, which
# port is adb's, and the watch's sleep fields. Plain JVM (kotlinc): the app's own build (./package.nix) compiles no
# tests, and its lock has no JUnit.
{ pkgs }:
let
  inherit (pkgs) lib;
  main = ./link/src/main/kotlin/com/davhau/pebblelink;
  test = ./link/src/test/kotlin/com/davhau/pebblelink;
  central = "https://repo.maven.apache.org/maven2";
  jar =
    path: hash:
    pkgs.fetchurl {
      url = "${central}/${path}.jar";
      inherit hash;
    };
  # the version and hash the app is built with
  locked = (lib.importJSON ./deps.json).${central};
  serialization =
    name:
    jar
      "org/jetbrains/kotlinx/kotlinx-serialization-${name}-jvm/1.11.0/kotlinx-serialization-${name}-jvm-1.11.0"
      locked."org/jetbrains/kotlinx#kotlinx-serialization-${name}-jvm/1.11.0".jar;
  classpath = lib.concatStringsSep ":" [
    (serialization "core")
    (serialization "json")
    (jar "junit/junit/4.13.2/junit-4.13.2" "sha256-jklbY0Rp1k+4rPo0laBly6zIoP/1XOHjEAe+TBbcV9M=")
    (jar "org/hamcrest/hamcrest-core/1.3/hamcrest-core-1.3" "sha256-Zv3vkelzk0jfeglqo4SlaF9Oh1WEzOiThqekclHE2Ok=")
    "${pkgs.kotlin}/lib/kotlin-stdlib.jar"
    "${pkgs.kotlin}/lib/kotlin-test.jar"
    "${pkgs.kotlin}/lib/kotlin-test-junit.jar"
  ];
in
pkgs.runCommand "pebble-link-app-units"
  {
    nativeBuildInputs = [
      pkgs.kotlin
      pkgs.jdk21_headless
    ];
  }
  ''
    # The rest of SelfUpdate.kt is Android's.
    {
      echo 'package com.davhau.pebblelink'
      grep -hE '^import (java|kotlinx\.serialization)\.' ${main}/SelfUpdate.kt
      sed -n '/^internal object AppHost {$/,/^}$/p' ${main}/SelfUpdate.kt
    } > AppHost.kt
    kotlinc -nowarn -cp ${classpath} -d t.jar AppHost.kt ${main}/{AdbPort,SleepLog}.kt ${test}/{AppHost,AdbPort,SleepLog}Test.kt
    java -cp t.jar:${classpath} org.junit.runner.JUnitCore com.davhau.pebblelink.{AppHost,AdbPort,SleepLog}Test | tee log
    grep -q '^OK (11 tests)' log
    touch $out
  ''
