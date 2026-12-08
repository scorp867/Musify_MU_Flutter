#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
OUT_DIR="$(mktemp -d)"
trap 'rm -rf "$OUT_DIR"' EXIT

find "$ROOT_DIR/test/kotlin/stubs" -name "*.java" > "$OUT_DIR/java_sources.txt"
javac -d "$OUT_DIR" @"$OUT_DIR/java_sources.txt"

KOTLIN_STDLIB=$(find "$HOME/.gradle/caches/modules-2/files-2.1/org.jetbrains.kotlin/kotlin-stdlib/2.2.20" -name "kotlin-stdlib-2.2.20.jar" | head -n 1)
KOTLIN_REFLECT=$(find "$HOME/.gradle/caches/modules-2/files-2.1/org.jetbrains.kotlin/kotlin-reflect/" -name "kotlin-reflect-2.*.jar" ! -name "*sources*" | head -n 1)
KOTLIN_SCRIPT=$(find "$HOME/.gradle/caches/modules-2/files-2.1/org.jetbrains.kotlin/kotlin-script-runtime/2.2.20" -name "kotlin-script-runtime-2.2.20.jar" | head -n 1)
KOTLIN_EMBED=$(find "$HOME/.gradle/caches/modules-2/files-2.1/org.jetbrains.kotlin/kotlin-compiler-embeddable/2.2.20" -name "kotlin-compiler-embeddable-2.2.20.jar" | head -n 1)
CORO=$(find "$HOME/.gradle/caches/modules-2/files-2.1/org.jetbrains.kotlinx/kotlinx-coroutines-core-jvm/1.9.0" -name "kotlinx-coroutines-core-jvm-*.jar" ! -name "*sources*" | head -n 1)
ANNOT=$(find "$HOME/.gradle/caches/modules-2/files-2.1/org.jetbrains/annotations/" -name "annotations-*.jar" ! -name "*sources*" | head -n 1)

java --enable-native-access=ALL-UNNAMED \
  -cp "$KOTLIN_EMBED:$KOTLIN_STDLIB:$KOTLIN_REFLECT:$KOTLIN_SCRIPT:$CORO:$ANNOT" \
  org.jetbrains.kotlin.cli.jvm.K2JVMCompiler \
  -no-stdlib -no-reflect \
  -cp "$OUT_DIR:$KOTLIN_STDLIB:$ANNOT" \
  -d "$OUT_DIR" \
  "$ROOT_DIR/android/app/src/main/kotlin/um/musify/mu/musify_mu/media/MediaModels.kt" \
  "$ROOT_DIR/android/app/src/main/kotlin/um/musify/mu/musify_mu/media/AudioFocusCoordinator.kt" \
  "$ROOT_DIR/android/app/src/main/kotlin/um/musify/mu/musify_mu/media/MediaSessionArbiter.kt" \
  "$ROOT_DIR/android/app/src/main/kotlin/um/musify/mu/musify_mu/media/MediaArtworkLoader.kt" \
  "$ROOT_DIR/android/app/src/main/kotlin/um/musify/mu/musify_mu/media/MediaNotificationFactory.kt" \
  "$ROOT_DIR/android/app/src/main/kotlin/um/musify/mu/musify_mu/media/LocalMediaSessionManager.kt" \
  "$ROOT_DIR/android/app/src/main/kotlin/um/musify/mu/musify_mu/media/MediaPlaybackController.kt" \
  "$ROOT_DIR/android/app/src/main/kotlin/um/musify/mu/musify_mu/media/MediaPlaybackService.kt" \
  "$ROOT_DIR/android/app/src/main/kotlin/um/musify/mu/musify_mu/media/MediaSessionPlatformBridge.kt" \
  "$ROOT_DIR/test/kotlin/um/musify/mu/musify_mu/media/AndroidMediaSessionJvmTest.kt"

java -cp "$OUT_DIR:$KOTLIN_STDLIB:$ANNOT" \
  um.musify.mu.musify_mu.media.AndroidMediaSessionJvmTestKt
